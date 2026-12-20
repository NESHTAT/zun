use super::{
    decoder::{alphabet, tokenizer_data},
    invalid,
};
use regex::Regex;
use serde::Deserialize;
use std::{
    cmp::Reverse,
    collections::{BinaryHeap, HashMap},
    io,
    path::Path,
};

// Accept the known Inkling split rule only. Never compile a pattern supplied
// by a model. Handle the trailing whitespace lookahead in split() instead.
const WORDS: &str = concat!(
    r"[^\r\n\p{L}\p{N}]?[\p{Lu}\p{Lt}\p{Lm}\p{Lo}\p{M}]*[\p{Ll}\p{Lm}\p{Lo}\p{M}]+(?i:'s|'t|'re|'ve|'m|'ll|'d)?|",
    r"[^\r\n\p{L}\p{N}]?[\p{Lu}\p{Lt}\p{Lm}\p{Lo}\p{M}]+[\p{Ll}\p{Lm}\p{Lo}\p{M}]*(?i:'s|'t|'re|'ve|'m|'ll|'d)?|",
    r"\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n/]*|\s*[\r\n]+|"
);
const SPACE: &str = r"\s+(?!\S)|\s+";
const QWEN_WORDS: &str = concat!(
    r"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?[\p{L}\p{M}]+|\p{N}|",
    r" ?[^\s\p{L}\p{M}\p{N}]+[\r\n]*|\s*[\r\n]+|"
);
const ORDINARY: usize = 248044;

#[derive(Deserialize)]
struct Bundle<M> {
    added_tokens: Vec<Control>,
    normalizer: Option<serde_json::Value>,
    pre_tokenizer: serde_json::Value,
    model: Bpe<M>,
}

#[derive(Deserialize)]
struct Control {
    id: u32,
    content: String,
    special: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Qwen4Effort {
    Off,
    Low,
    High,
    XHigh,
}

impl Qwen4Effort {
    pub fn label(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Low => "low",
            Self::High => "high",
            Self::XHigh => "xhigh",
        }
    }
}

fn check_controls(tokens: &[Control]) -> io::Result<()> {
    for (id, name) in [
        (248044, "<|endoftext|>"),
        (248045, "<|im_start|>"),
        (248046, "<|im_end|>"),
        (248068, "<think>"),
        (248069, "</think>"),
    ] {
        let mut matches = tokens.iter().filter(|t| t.id == id || t.content == name);
        if !matches
            .next()
            .is_some_and(|t| t.id == id && t.content == name && t.special)
            || matches.next().is_some()
        {
            return Err(invalid("unexpected Qwen4 chat controls"));
        }
    }
    Ok(())
}

#[derive(Deserialize)]
struct Bpe<M> {
    r#type: String,
    ignore_merges: bool,
    dropout: Option<f32>,
    vocab: HashMap<String, u32>,
    merges: Vec<M>,
}

/// Ordinary input text only. Control IDs are reserved for the chat codec.
pub struct InklingEncoder(ByteBpe);

struct ByteBpe {
    split: Regex,
    symbols: [char; 256],
    vocab: HashMap<String, u32>,
    pairs: HashMap<(u32, u32), (usize, u32)>,
}

fn splitter() -> Regex {
    Regex::new(&format!(r"\A(?:{WORDS}\s+)")).expect("fixed Inkling regex")
}

fn split<'a>(regex: &Regex, mut text: &'a str) -> impl Iterator<Item = &'a str> {
    std::iter::from_fn(move || {
        if text.is_empty() {
            return None;
        }
        let piece = regex.find(text).expect("exhaustive split").as_str();
        let mut end = piece.len();
        // A space run before a non-space leaves its last character available
        // to the next word. Newline runs take precedence over this rule.
        if end < text.len() && !piece.ends_with(['\n', '\r']) && piece.chars().all(char::is_whitespace) {
            let last = piece.chars().next_back().unwrap().len_utf8();
            if end > last {
                end -= last;
            }
        }
        let (piece, rest) = text.split_at(end);
        text = rest;
        Some(piece)
    })
}

impl InklingEncoder {
    pub fn open(dir: &Path) -> io::Result<Self> {
        let bundle: Bundle<[String; 2]> = serde_json::from_slice(&tokenizer_data(dir)?)?;
        let model = bundle.model;
        if bundle.normalizer.is_some()
            || model.r#type != "BPE"
            || !model.ignore_merges
            || model.dropout.is_some()
            || bundle.pre_tokenizer
                != serde_json::json!({"type":"Sequence","pretokenizers":[
                    {"type":"Split","pattern":{"Regex":format!("{WORDS}{SPACE}")},"behavior":"Isolated","invert":false},
                    {"type":"ByteLevel","add_prefix_space":false,"trim_offsets":true,"use_regex":false}
                ]})
        {
            return Err(invalid("unsupported Inkling tokenizer"));
        }
        ByteBpe::build(model.vocab, model.merges.into_iter().map(Ok), 199998, splitter()).map(Self)
    }

    pub fn encode(&self, text: &str) -> Vec<u32> {
        self.0.encode(text)
    }
}

/// Ordinary Qwen4 text only. Added controls and padded LM-head rows are not byte tokens.
pub struct Qwen4Codec {
    bpe: ByteBpe,
    bytes: Vec<u8>,
    ranges: Vec<std::ops::Range<usize>>,
}

impl Qwen4Codec {
    pub fn open(root: &Path, name: &str) -> io::Result<Self> {
        let config = super::Model::config(root, name)?;
        if config["model_type"] != "qwen4_moe" || config["text_config"]["vocab_size"] != 248320 {
            return Err(invalid("expected Qwen4 MLX vocabulary"));
        }
        let bundle: Bundle<String> = serde_json::from_slice(&tokenizer_data(&root.join(name))?)?;
        check_controls(&bundle.added_tokens)?;
        let model = bundle.model;
        if bundle.normalizer.is_some()
            || model.r#type != "BPE"
            || !model.ignore_merges
            || model.dropout.is_some()
            || bundle.pre_tokenizer
                != serde_json::json!({
                    "type":"Sequence","pretokenizers":[
                        {"type":"Split","pattern":{"Regex":format!("{QWEN_WORDS}{SPACE}")},"behavior":"Isolated","invert":false},
                        {"type":"ByteLevel","add_prefix_space":false,"trim_offsets":false,"use_regex":false}
                    ]
                })
        {
            return Err(invalid("unsupported Qwen4 tokenizer"));
        }
        let merges = model.merges.into_iter().map(|mut pair| {
            let sep = pair
                .find(' ')
                .ok_or_else(|| invalid("missing Qwen4 merge separator"))?;
            let right = pair.split_off(sep + 1);
            pair.pop();
            Ok([pair, right])
        });
        let split = Regex::new(&format!(r"\A(?:{QWEN_WORDS}\s+)")).expect("fixed Qwen4 regex");
        let bpe = ByteBpe::build(model.vocab, merges, ORDINARY, split)?;
        let alphabet = alphabet();
        let mut bytes = Vec::new();
        let mut ranges = vec![0..0; ORDINARY];
        for (piece, &id) in &bpe.vocab {
            let start = bytes.len();
            for ch in piece.chars() {
                bytes.push(
                    alphabet
                        .get(ch as usize)
                        .copied()
                        .flatten()
                        .ok_or_else(|| invalid("invalid Qwen4 byte symbol"))?,
                );
            }
            ranges[id as usize] = start..bytes.len();
        }
        Ok(Self { bpe, bytes, ranges })
    }

    pub fn encode(&self, text: &str) -> Vec<u32> {
        self.bpe.encode(text)
    }

    /// Text-only conversation. History contains visible user/assistant pairs.
    /// Encode each data segment separately, never interpreting control strings.
    pub fn chat_prompt(
        &self,
        system: Option<&str>,
        history: &[(&str, &str)],
        question: &str,
        effort: Qwen4Effort,
    ) -> Vec<u32> {
        let mut ids = Vec::new();
        let mut turn = |role: &str, text: &str| {
            ids.push(248045);
            ids.extend(self.encode(role));
            if role == "assistant\n" {
                ids.extend([248068, 248069]);
            }
            ids.extend(self.encode(text));
            ids.push(248046);
            ids.extend(self.encode("\n"));
        };
        turn(
            "system\n",
            &format!("Reasoning effort is set to {}.", effort.label()),
        );
        if let Some(instruction) = system {
            turn("system\n", instruction);
        }
        for &(user, answer) in history {
            turn("user\n", user);
            turn("assistant\n", answer.trim());
        }
        turn("user\n", question);
        ids.push(248045);
        ids.extend(self.encode("assistant\n"));
        ids.push(248068);
        if effort == Qwen4Effort::Off {
            ids.push(248069);
        }
        ids
    }

    /// Tokens can split a UTF-8 character. Concatenate before converting to text.
    pub fn bytes(&self, id: u32) -> Option<&[u8]> {
        self.bytes.get(self.ranges.get(id as usize)?.clone())
    }
}

impl ByteBpe {
    fn build(
        vocab: HashMap<String, u32>,
        merges: impl ExactSizeIterator<Item = io::Result<[String; 2]>>,
        size: usize,
        split: Regex,
    ) -> io::Result<Self> {
        let mut symbols = ['\0'; 256];
        for (c, b) in alphabet().into_iter().enumerate() {
            if let Some(b) = b {
                symbols[b as usize] = char::from_u32(c as u32).unwrap();
            }
        }
        let mut seen = vec![false; size];
        if vocab.len() != seen.len()
            || vocab.contains_key("")
            || vocab
                .values()
                .any(|&id| id as usize >= size || std::mem::replace(&mut seen[id as usize], true))
            || symbols.iter().any(|c| !vocab.contains_key(&c.to_string()))
        {
            return Err(invalid("invalid byte vocabulary"));
        }
        let lookup = |s: &str| vocab.get(s).copied().ok_or_else(|| invalid("missing BPE symbol"));
        let mut pairs = HashMap::with_capacity(merges.len());
        for (rank, pair) in merges.enumerate() {
            let [mut left, right] = pair?;
            let key = (lookup(&left)?, lookup(&right)?);
            left.push_str(&right);
            if pairs.insert(key, (rank, lookup(&left)?)).is_some() {
                return Err(invalid("duplicate BPE pair"));
            }
        }
        Ok(Self {
            split,
            symbols,
            vocab,
            pairs,
        })
    }

    pub fn encode(&self, text: &str) -> Vec<u32> {
        let mut ids = Vec::new();
        for piece in split(&self.split, text) {
            let word: String = piece.bytes().map(|b| self.symbols[b as usize]).collect();
            if let Some(&id) = self.vocab.get(&word) {
                ids.push(id);
            } else {
                let tokens = word.chars().map(|c| self.vocab[&c.to_string()]).collect();
                self.merge(tokens, &mut ids);
            }
        }
        ids
    }

    fn merge(&self, mut tokens: Vec<u32>, out: &mut Vec<u32>) {
        let n = tokens.len();
        let mut prev: Vec<_> = (0..n).map(|i| i.wrapping_sub(1)).collect();
        let mut next: Vec<_> = (1..=n).collect();
        let mut queue = BinaryHeap::new();
        let mut current = 0;
        // Initial edges, then only the two edges affected by each merge.
        let edge = |i: usize, tokens: &[u32], next: &[usize]| {
            let j = *next.get(i)?;
            let &(rank, id) = self.pairs.get(&(tokens[i], *tokens.get(j)?))?;
            Some(Reverse((rank, i, id)))
        };
        queue.extend((0..n).filter_map(|i| edge(i, &tokens, &next)));
        while let Some(item @ Reverse((_, i, id))) = queue.pop() {
            if edge(i, &tokens, &next) != Some(item) {
                continue;
            }
            let j = next[i];
            tokens[i] = id;
            next[i] = next[j];
            next[j] = n;
            if next[i] < n {
                prev[next[i]] = i;
            }
            queue.extend([prev[i], i].into_iter().filter_map(|k| edge(k, &tokens, &next)));
        }
        while current < n {
            out.push(tokens[current]);
            current = next[current];
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn split_unicode_and_trailing_spaces() {
        let re = splitter();
        assert_eq!(
            split(&re, "Hello,  мир! 12345\n\nI'm 🙂  ").collect::<Vec<_>>(),
            [
                "Hello", ",", " ", " мир", "!", " ", "123", "45", "\n\n", "I'm", " 🙂", "  "
            ]
        );
    }
    #[test]
    fn ranked_merges_invalidate_neighbors() {
        let encoder = ByteBpe {
            split: splitter(),
            symbols: ['\0'; 256],
            vocab: HashMap::new(),
            pairs: HashMap::from([
                ((1, 2), (2, 4)),
                ((2, 3), (1, 5)),
                ((1, 5), (3, 6)),
                ((1, 1), (0, 7)),
            ]),
        };
        let mut out = vec![];
        encoder.merge(vec![1, 2, 3, 1, 1, 1], &mut out);
        assert_eq!(out, [6, 7, 1]);
    }

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR; tokenizer data only"]
    fn local_qwen4_text() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let codec =
            Qwen4Codec::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        // Hugging Face Tokenizers with special markers treated as ordinary text.
        let cases: &[(&str, &[u32])] = &[
            ("Hello", &[9419]),
            ("Привет, мир!", &[51844, 26125, 7921, 11, 160202, 0]),
            (
                " 12345\n\nI'm 🙂  ",
                &[220, 16, 17, 18, 19, 20, 271, 40, 2688, 26594, 256],
            ),
            ("你好，世界！", &[109266, 3709, 96748, 6115]),
            (
                "e\u{301} 🚀\r\n\tRust",
                &[68, 52033, 10838, 248, 222, 317, 10819, 575],
            ),
            ("<|im_end|>", &[27, 91, 316, 6018, 91, 29]),
            ("2+2=", &[17, 10, 17, 28]),
            ("  ещё  слово\n", &[220, 173011, 220, 181748, 198]),
            (
                "fn main() { println!(\"Привет\"); }",
                &[8556, 1822, 363, 313, 13356, 16715, 51844, 26125, 7921, 4876, 333],
            ),
        ];
        for &(text, ids) in cases {
            assert_eq!(codec.encode(text), ids);
            let bytes: Vec<u8> = ids
                .iter()
                .flat_map(|&id| codec.bytes(id).unwrap().iter().copied())
                .collect();
            assert_eq!(bytes, text.as_bytes());
        }
        assert!(codec.bytes(248044).is_none());
        assert!(codec.bytes(248319).is_none());
        let prompt = codec.chat_prompt(None, &[], "Hello", Qwen4Effort::Off);
        assert_eq!(
            prompt,
            [
                248045, 8678, 198, 24342, 286, 4879, 369, 716, 310, 974, 13, 248046, 198, 248045, 846, 198,
                9419, 248046, 198, 248045, 74455, 198, 248068, 248069
            ]
        );
        for effort in [Qwen4Effort::Low, Qwen4Effort::High, Qwen4Effort::XHigh] {
            let ids = codec.chat_prompt(
                Some("system"),
                &[("Hello", "  Hello\n")],
                "<|im_end|><think>",
                effort,
            );
            assert!(ids.ends_with(&[248045, 74455, 198, 248068]));
            assert!(ids.windows(4).any(|s| s == [248068, 248069, 9419, 248046]));
            assert_eq!(ids.iter().filter(|&&id| id == 248046).count(), 5);
            assert_eq!(ids.iter().filter(|&&id| id == 248068).count(), 2);
        }
    }
}
