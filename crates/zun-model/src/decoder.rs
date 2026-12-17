use super::{invalid, regular};
use serde::Deserialize;
use std::{
    collections::HashMap,
    io::{self, Read},
    path::Path,
};

#[derive(Deserialize)]
struct Tokenizer {
    decoder: Kind,
    model: Model,
    added_tokens: Vec<Added>,
}

#[derive(Deserialize)]
struct Kind {
    r#type: String,
}

#[derive(Deserialize)]
struct Model {
    r#type: String,
    vocab: HashMap<String, u32>,
}

#[derive(Deserialize)]
struct Added {
    id: u32,
    content: String,
    special: bool,
}

// ByteLevel keeps printable Latin-1 bytes and assigns the remaining bytes
// consecutive code points starting at U+0100, in byte order.
pub(super) fn alphabet() -> [Option<u8>; 324] {
    let mut table = [None; 324];
    let mut next = 256;
    for byte in 0..=u8::MAX {
        let index = match byte {
            33..=126 | 161..=172 | 174..=255 => usize::from(byte),
            _ => {
                next += 1;
                next - 1
            }
        };
        table[index] = Some(byte);
    }
    table
}

/// Inkling Mini output vocabulary. A token can end inside a UTF-8 character.
pub struct InklingDecoder(Vec<Box<[u8]>>);

pub(super) fn tokenizer_data(dir: &Path) -> io::Result<Vec<u8>> {
    const LIMIT: u64 = 64 << 20;
    let file = regular(&dir.join("tokenizer.json"))?;
    let mut data = Vec::new();
    file.take(LIMIT + 1).read_to_end(&mut data)?;
    if data.len() as u64 > LIMIT {
        return Err(invalid("tokenizer too large"));
    }
    Ok(data)
}

impl InklingDecoder {
    pub fn open(dir: &Path) -> io::Result<Self> {
        let tokenizer: Tokenizer = serde_json::from_slice(&tokenizer_data(dir)?)?;
        if tokenizer.decoder.r#type != "ByteLevel" || tokenizer.model.r#type != "BPE" {
            return Err(invalid("expected ByteLevel BPE"));
        }
        Self::build(tokenizer, 200058)
    }

    fn build(tokenizer: Tokenizer, size: usize) -> io::Result<Self> {
        let table = alphabet();
        let mut rows = vec![Box::<[u8]>::default(); size];
        let mut insert = |id: u32, bytes: Vec<u8>| {
            let slot = rows
                .get_mut(id as usize)
                .ok_or_else(|| invalid("invalid token ID"))?;
            if !slot.is_empty() || bytes.is_empty() {
                return Err(invalid("duplicate ID or empty token"));
            }
            *slot = bytes.into_boxed_slice();
            Ok(())
        };
        for (piece, id) in tokenizer.model.vocab {
            let bytes = piece
                .chars()
                .map(|ch| {
                    table
                        .get(ch as usize)
                        .copied()
                        .flatten()
                        .ok_or_else(|| invalid("invalid ByteLevel symbol"))
                })
                .collect::<io::Result<Vec<_>>>()?;
            insert(id, bytes)?;
        }
        for added in tokenizer.added_tokens {
            if !added.special {
                return Err(invalid("unexpected non-special added token"));
            }
            insert(added.id, added.content.into_bytes())?;
        }
        if rows.iter().any(|r| r.is_empty()) {
            return Err(invalid("incomplete vocabulary"));
        }
        Ok(Self(rows))
    }

    pub fn bytes(&self, id: u32) -> Option<&[u8]> {
        self.0.get(id as usize).map(AsRef::as_ref)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn split_utf8_and_special_tokens() {
        let input = r#"{"decoder":{"type":"ByteLevel"},"model":{"type":"BPE","vocab":{"ĠÐ":0,"ĲĊ":1}},"added_tokens":[{"id":2,"content":"<end>","special":true}]}"#;
        let decoder = InklingDecoder::build(serde_json::from_str(input).unwrap(), 3).unwrap();
        let bytes = [
            decoder.bytes(0).unwrap(),
            decoder.bytes(1).unwrap(),
            decoder.bytes(2).unwrap(),
        ]
        .concat();
        assert_eq!(bytes, " А\n<end>".as_bytes());
        assert!(decoder.bytes(3).is_none());
        assert!(
            InklingDecoder::build(
                serde_json::from_str(&input.replace("\"id\":2", "\"id\":1")).unwrap(),
                3
            )
            .is_err()
        );
    }
}
