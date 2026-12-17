use super::{InklingDecoder, InklingEncoder, Model, invalid};
use std::{io, path::Path};

const USER: u32 = 200000;
const ASSISTANT: u32 = 200001;
const SYSTEM: u32 = 200002;
const TEXT: u32 = 200004;
const END: u32 = 200010;

/// Plain-text turns with reasoning disabled. Control IDs are inserted only
/// by the codec; user text never passes through a special-token matcher.
pub struct InklingChat {
    encoder: InklingEncoder,
    decoder: InklingDecoder,
}

impl InklingChat {
    pub const EOS: u32 = 200006;

    pub fn open(dir: &Path, model: &Model) -> io::Result<Self> {
        model.inkling_order()?;
        let config = &model.config["token_codec_config"];
        if config["type"] != "ChatCodecConfig" || config["eos_token"] != "<|content_model_end_sampling|>" {
            return Err(invalid("unsupported Inkling chat configuration"));
        }
        let decoder = InklingDecoder::open(dir)?;
        for (id, name) in [
            (USER, "<|message_user|>"),
            (ASSISTANT, "<|message_model|>"),
            (SYSTEM, "<|message_system|>"),
            (TEXT, "<|content_text|>"),
            (END, "<|end_message|>"),
            (Self::EOS, "<|content_model_end_sampling|>"),
        ] {
            if decoder.bytes(id) != Some(name.as_bytes()) {
                return Err(invalid("unexpected Inkling control token"));
            }
        }
        Ok(Self {
            decoder,
            encoder: InklingEncoder::open(dir)?,
        })
    }

    pub fn prompt(&self, history: &[(&str, &str)], question: &str) -> Vec<u32> {
        let mut ids = Vec::new();
        let message = |ids: &mut Vec<u32>, role, text| {
            ids.extend([role, TEXT]);
            ids.extend(self.encoder.encode(text));
            ids.push(END);
        };
        message(&mut ids, SYSTEM, "Thinking effort level: 0");
        for &(user, answer) in history {
            message(&mut ids, USER, user);
            message(&mut ids, ASSISTANT, answer);
            ids.push(Self::EOS);
        }
        ids.extend(self.follow_up(question));
        ids
    }

    /// Append after committing the previous sampled EOS to the cache.
    /// Do not replay the system settings or retokenize the generated answer.
    pub fn follow_up(&self, question: &str) -> Vec<u32> {
        let mut ids = vec![USER, TEXT];
        ids.extend(self.encoder.encode(question));
        ids.push(END);
        // Zero effort alone does not guarantee a direct answer. Prefill
        // the text header, leaving the entire answer and EOS to the model.
        ids.extend([ASSISTANT, TEXT]);
        ids
    }

    pub fn decoder(&self) -> &InklingDecoder {
        &self.decoder
    }

    /// Decode only the tokens sampled after the prefilled text header.
    pub fn answer(&self, ids: &[u32]) -> io::Result<String> {
        let body = text_body(ids)?;
        let mut bytes = Vec::new();
        for &id in body {
            bytes.extend_from_slice(self.decoder.bytes(id).ok_or_else(|| invalid("unknown token"))?);
        }
        String::from_utf8(bytes).map_err(|_| invalid("invalid UTF-8 answer"))
    }
}

fn text_body(ids: &[u32]) -> io::Result<&[u32]> {
    let body = ids
        .strip_suffix(&[InklingChat::EOS])
        .ok_or_else(|| invalid("missing end of sampling"))?;
    let body = body.strip_suffix(&[END]).unwrap_or(body);
    if body.is_empty() || body.iter().any(|&id| id >= 199998) {
        return Err(invalid("expected one plain text response"));
    }
    Ok(body)
}

#[test]
fn only_complete_text_turns_are_visible() {
    let eos = InklingChat::EOS;
    for ids in [&[19, END, eos][..], &[19, eos]] {
        assert_eq!(text_body(ids).unwrap(), [19]);
    }
    for ids in [[19, END], [200008, eos], [USER, eos], [END, eos]] {
        assert!(text_body(&ids).is_err());
    }
}
