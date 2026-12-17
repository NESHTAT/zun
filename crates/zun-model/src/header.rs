use std::collections::HashSet;
use std::fs::File;
use std::io::{self, Read};

use serde::de::{Error, IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};

use super::invalid;

#[derive(Serialize, Debug)]
pub struct Weights {
    pub file_bytes: u64,
    pub tensors: usize,
}

#[derive(Deserialize)]
struct Tensor {
    dtype: String,
    shape: Vec<u64>,
    data_offsets: [u64; 2],
}

impl Tensor {
    fn byte_len(&self) -> Option<u64> {
        let width: u64 = match self.dtype.as_str() {
            "U8" | "I8" | "BOOL" | "F8_E4M3" | "F8_E5M2" => 1,
            "BF16" | "F16" | "I16" | "U16" => 2,
            "F32" | "U32" | "I32" => 4,
            "F64" | "U64" | "I64" => 8,
            _ => return None,
        };
        self.shape.iter().try_fold(width, |n, &axis| n.checked_mul(axis))
    }
}

// Parse entries directly: deserializing into a JSON object would silently
// discard duplicate tensor names and keep the last occurrence.
struct Index;

impl<'de> Visitor<'de> for Index {
    type Value = Vec<[u64; 2]>;

    fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str("a safetensors index")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut names = HashSet::new();
        let mut ranges = Vec::new();
        while let Some(name) = map.next_key::<String>()? {
            let metadata = name == "__metadata__";
            if !names.insert(name) {
                return Err(A::Error::custom("duplicate index entry"));
            }
            if metadata {
                map.next_value::<IgnoredAny>()?;
                continue;
            }
            let tensor = map.next_value::<Tensor>()?;
            let [start, end] = tensor.data_offsets;
            let size = tensor
                .byte_len()
                .ok_or_else(|| A::Error::custom("invalid dtype or size overflow"))?;
            if end.checked_sub(start) != Some(size) {
                return Err(A::Error::custom("tensor size does not match offsets"));
            }
            ranges.push([start, end]);
        }
        Ok(ranges)
    }
}

pub(super) fn read(mut file: File) -> io::Result<Weights> {
    let file_bytes = file.metadata()?.len();
    let mut prefix = [0; 8];
    file.read_exact(&mut prefix)?;
    let len = u64::from_le_bytes(prefix);
    if !(2..=8 << 20).contains(&len) || len + 8 > file_bytes {
        return Err(invalid("invalid safetensors header length"));
    }
    let mut header = vec![0; len as usize];
    file.read_exact(&mut header)?;
    let mut parser = serde_json::Deserializer::from_slice(&header);
    let mut ranges = parser.deserialize_map(Index)?;
    parser.end()?;
    ranges.sort_unstable();
    let mut cursor = 0;
    for &[start, end] in &ranges {
        if start != cursor {
            return Err(invalid("gap or overlap in tensor ranges"));
        }
        cursor = end;
    }
    if cursor == 0 || cursor != file_bytes - 8 - len {
        return Err(invalid("tensor payload length mismatch"));
    }
    Ok(Weights {
        file_bytes,
        tensors: ranges.len(),
    })
}
