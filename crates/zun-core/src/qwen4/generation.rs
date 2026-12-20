//! Raw continuations and text-only chat for the Qwen4 MLX CPU reference.
use super::ple::TextGraph;
use super::sparse::KvFormat;
use std::{io, path::Path};
use zun_model::{Qwen4Codec, Qwen4Effort, Sharded};

const END_TEXT: u32 = 248044;
const END_TURN: u32 = 248046;

#[derive(Debug, PartialEq, Eq)]
pub enum Stop {
    End(u32),
    Limit,
}

#[derive(Debug)]
pub struct Completion {
    pub prompt_tokens: usize,
    /// Includes the terminating token, if any.
    pub generated_tokens: usize,
    /// Hidden reasoning data tokens, excluding the closing marker.
    pub reasoning_tokens: usize,
    pub stop: Stop,
    /// Routed selections and distinct expert loads summed across layer chunks.
    pub expert_selections: usize,
    pub expert_loads: usize,
    /// Allocated KV page payload at the final forward pass.
    pub kv_bytes: usize,
    pub kv_format: KvFormat,
}

pub struct Request {
    model: Sharded,
    codec: Qwen4Codec,
    ids: Vec<u32>,
    budget: usize,
    kv_format: KvFormat,
    thinking: bool,
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

impl Request {
    /// Inspect headers and tokenize. Does not read tensor payloads or run a forward pass.
    pub fn prepare(root: &Path, folder: &str, text: &str, budget: usize) -> io::Result<Self> {
        Self::prepare_mode(root, folder, text, budget, None)
    }

    pub fn prepare_mode(
        root: &Path,
        folder: &str,
        text: &str,
        budget: usize,
        chat: Option<Qwen4Effort>,
    ) -> io::Result<Self> {
        if text.is_empty() || text.len() > 4096 || !(1..=64).contains(&budget) {
            return Err(invalid("expected 1–4096 prompt bytes and 1–64 output tokens"));
        }
        let model = Sharded::open(root, folder)?;
        let t = &model.config["text_config"];
        let eos = &model.config["eos_token_id"];
        if eos
            .as_array()
            .is_none_or(|v| v.len() != 2 || !v.contains(&END_TEXT.into()) || !v.contains(&END_TURN.into()))
            || t["eos_token_id"] != END_TEXT
            || t["layer_types"].as_array().is_none_or(|types| {
                types.len() != 40
                    || types.iter().enumerate().any(|(i, kind)| {
                        kind != if i % 4 == 3 {
                            "full_attention"
                        } else {
                            "linear_attention"
                        }
                    })
            })
        {
            return Err(invalid("unexpected Qwen4 EOS or layer schedule"));
        }
        super::ple::Vocabulary::open(&model)?;
        let codec = Qwen4Codec::open(root, folder)?;
        let ids = match chat {
            Some(effort) => codec.chat_prompt(None, &[], text, effort),
            None => codec.encode(text),
        };
        if ids.is_empty()
            || ids.len() + budget > 4096
            || t["max_position_embeddings"].as_u64().unwrap_or(0) < (ids.len() + budget) as u64
        {
            return Err(invalid("prompt and completion exceed context"));
        }
        Ok(Self {
            model,
            codec,
            ids,
            budget,
            kv_format: KvFormat::Fp32,
            thinking: chat.is_some_and(|effort| effort != Qwen4Effort::Off),
        })
    }

    pub fn prompt_tokens(&self) -> usize {
        self.ids.len()
    }

    /// The last prediction is returned without feeding it back into the model.
    pub fn max_kv_bytes(&self) -> u64 {
        self.kv_payload_bound(self.kv_format)
    }

    pub fn kv_payload_bound(&self, format: KvFormat) -> u64 {
        format.graph_bytes((self.ids.len() + self.budget - 1) as u32)
    }

    pub fn with_kv(mut self, format: KvFormat) -> Self {
        self.kv_format = format;
        self
    }

    /// Caller supplies a live guard and owns the independent watchdog.
    pub fn generate(
        self,
        mut check: impl FnMut() -> io::Result<()>,
        emit: impl FnMut(&str) -> io::Result<()>,
    ) -> io::Result<Completion> {
        check()?;
        let mut graph = TextGraph::open_with_kv(&self.model, self.ids.len() + self.budget, self.kv_format)?;
        let mut completion = run(
            &self.ids,
            self.budget,
            self.thinking,
            |ids| {
                let result = graph.push(ids, true, &mut check)?;
                check()?;
                Ok(result)
            },
            |id| self.codec.bytes(id),
            emit,
        )?;
        (completion.expert_selections, completion.expert_loads) = graph.expert_reads();
        completion.kv_bytes = graph.kv_bytes();
        completion.kv_format = self.kv_format;
        Ok(completion)
    }
}

fn run<'a>(
    ids: &[u32],
    budget: usize,
    mut thinking: bool,
    mut step: impl FnMut(&[u32]) -> io::Result<Option<u32>>,
    bytes: impl Fn(u32) -> Option<&'a [u8]>,
    mut emit: impl FnMut(&str) -> io::Result<()>,
) -> io::Result<Completion> {
    if ids.is_empty() {
        return Err(invalid("empty prompt"));
    }
    let mut next = [0];
    let mut pending = Vec::new();
    let mut result = Completion {
        prompt_tokens: ids.len(),
        generated_tokens: 0,
        reasoning_tokens: 0,
        stop: Stop::Limit,
        expert_selections: 0,
        expert_loads: 0,
        kv_bytes: 0,
        kv_format: KvFormat::Fp32,
    };
    for i in 0..budget {
        let id = step(if i == 0 { ids } else { &next })?.ok_or_else(|| invalid("missing output token"))?;
        result.generated_tokens += 1;
        if matches!(id, END_TEXT | END_TURN) {
            if thinking {
                return Err(invalid("EOS before end of reasoning"));
            }
            result.stop = Stop::End(id);
            break;
        }
        next[0] = id;
        if thinking {
            if id == 248069 {
                thinking = false;
            } else {
                bytes(id).ok_or_else(|| invalid("unexpected control in reasoning"))?;
                result.reasoning_tokens += 1;
            }
            continue;
        }
        pending.extend_from_slice(bytes(id).ok_or_else(|| invalid("unsupported control or padding token"))?);
        let valid = match std::str::from_utf8(&pending) {
            Ok(text) => text.len(),
            Err(e) if e.error_len().is_none() => e.valid_up_to(),
            Err(_) => return Err(invalid("invalid UTF-8 output")),
        };
        if valid > 0 {
            emit(std::str::from_utf8(&pending[..valid]).map_err(|_| invalid("invalid UTF-8 prefix"))?)?;
            pending.drain(..valid);
        }
    }
    if !pending.is_empty() {
        if result.stop != Stop::Limit {
            return Err(invalid("incomplete UTF-8 before EOS"));
        }
        emit("\u{fffd}")?;
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reasoning_is_counted_but_not_emitted() {
        for (sequence, expected) in [
            (&[1, 2, 248069, 3, END_TURN][..], "answer"),
            (&[248069, 3, END_TEXT][..], "answer"),
            (&[1, 2][..], ""),
        ] {
            let mut ids = sequence.iter().copied();
            let mut visible = String::new();
            let result = run(
                &[248068],
                sequence.len(),
                true,
                |_| Ok(ids.next()),
                |id| match id {
                    1 | 2 => Some(b"hidden"),
                    3 => Some(b"answer"),
                    _ => None,
                },
                |s| {
                    visible.push_str(s);
                    Ok(())
                },
            )
            .unwrap();
            assert_eq!(visible, expected);
            assert_eq!(result.reasoning_tokens, if sequence[0] == 1 { 2 } else { 0 });
            assert_eq!(result.generated_tokens, sequence.len());
        }
        for id in [END_TURN, 248068, 248058] {
            assert!(run(&[248068], 1, true, |_| Ok(Some(id)), |_| None, |_| panic!()).is_err());
        }
    }

    #[test]
    fn prefill_predicts_only_once_and_utf8_crosses_tokens() {
        for eos in [END_TEXT, END_TURN] {
            let mut steps = Vec::new();
            let mut predictions = [1, 2, 3, eos].into_iter();
            let mut output = String::new();
            let result = run(
                &[8, 9, 10],
                8,
                false,
                |ids| {
                    steps.push(ids.to_vec());
                    Ok(predictions.next())
                },
                |id| match id {
                    1 => Some(b"A\xf0"),
                    2 => Some(b"\x9f\x9a"),
                    3 => Some(b"\x80!"),
                    _ => None,
                },
                |part| {
                    output.push_str(part);
                    Ok(())
                },
            )
            .unwrap();
            assert_eq!(output, "A🚀!");
            assert_eq!(steps, [vec![8, 9, 10], vec![1], vec![2], vec![3]]);
            assert_eq!(result.generated_tokens, 4);
            assert_eq!(result.stop, Stop::End(eos));
        }
    }

    #[test]
    fn cancellation_and_unmapped_rows_end_generation() {
        let mut calls = 0;
        let error = run(
            &[7],
            3,
            false,
            |_| {
                calls += 1;
                Ok(Some(1))
            },
            |_| Some(b"text"),
            |_| Err(io::ErrorKind::Interrupted.into()),
        )
        .unwrap_err();
        assert_eq!(calls, 1);
        assert_eq!(error.kind(), io::ErrorKind::Interrupted);
        assert!(run(&[7], 1, false, |_| Ok(Some(248319)), |_| None, |_| panic!()).is_err());
        let mut output = String::new();
        let result = run(
            &[7],
            1,
            false,
            |_| Ok(Some(1)),
            |_| Some(b"a\xd0"),
            |text| {
                output.push_str(text);
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(output, "a�");
        assert_eq!(result.stop, Stop::Limit);
    }
}
