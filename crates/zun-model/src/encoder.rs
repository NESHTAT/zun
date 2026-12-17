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

#[derive(Deserialize)]
struct Bundle {
    normalizer: Option<serde_json::Value>,
    pre_tokenizer: serde_json::Value,
    model: Bpe,
}

#[derive(Deserialize)]
struct Bpe {
    r#type: String,
    ignore_merges: bool,
    dropout: Option<f32>,
    vocab: HashMap<String, u32>,
    merges: Vec<[String; 2]>,
}

/// Ordinary input text only. Control IDs are reserved for the chat codec.
pub struct InklingEncoder {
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
        let bundle: Bundle = serde_json::from_slice(&tokenizer_data(dir)?)?;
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
        let mut symbols = ['\0'; 256];
        for (c, b) in alphabet().into_iter().enumerate() {
            if let Some(b) = b {
                symbols[b as usize] = char::from_u32(c as u32).unwrap();
            }
        }
        let vocab = model.vocab;
        let mut seen = vec![false; 199998];
        if vocab.len() != seen.len()
            || vocab
                .values()
                .any(|&id| id >= 199998 || std::mem::replace(&mut seen[id as usize], true))
            || symbols.iter().any(|c| !vocab.contains_key(&c.to_string()))
        {
            return Err(invalid("invalid Inkling byte vocabulary"));
        }
        let lookup = |s: &str| vocab.get(s).copied().ok_or_else(|| invalid("missing BPE symbol"));
        let mut pairs = HashMap::with_capacity(model.merges.len());
        for (rank, [mut left, right]) in model.merges.into_iter().enumerate() {
            let key = (lookup(&left)?, lookup(&right)?);
            left.push_str(&right);
            if pairs.insert(key, (rank, lookup(&left)?)).is_some() {
                return Err(invalid("duplicate BPE pair"));
            }
        }
        Ok(Self {
            split: splitter(),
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
        let encoder = InklingEncoder {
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
}
