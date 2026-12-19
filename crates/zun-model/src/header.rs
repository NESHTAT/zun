use std::collections::HashMap;
use std::fs::File;
use std::io::{self, Read};

use serde::de::{Error, MapAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};

use super::invalid;

#[derive(Serialize, Debug)]
pub struct Weights {
    pub file_bytes: u64,
    pub tensors: usize,
    #[serde(skip)]
    pub(crate) index: HashMap<String, Tensor>,
    #[serde(skip)]
    pub(crate) metadata: std::fs::Metadata,
    #[serde(skip)]
    pub(crate) specs: Specs,
}

#[derive(Debug, Deserialize, Serialize)]
pub(crate) struct Tensor {
    pub(crate) dtype: String,
    pub(crate) shape: Vec<u64>,
    pub(crate) data_offsets: [u64; 2],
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

#[derive(Debug, Default, Deserialize)]
pub(crate) struct Specs {
    #[serde(rename = "decoder.embedding.input_embedding.spec")]
    pub input: Option<String>,
    #[serde(rename = "decoder.transformer.residual_head.reader.down_projection.weights.spec")]
    pub down: Option<String>,
    #[serde(rename = "decoder.transformer.residual_head.reader.up_projection.weights.spec")]
    pub up: Option<String>,
    #[serde(rename = "decoder.transformer.residual_head.reader.down_projection.weights.quantized.spec")]
    pub down_quant: Option<String>,
    #[serde(rename = "decoder.transformer.residual_head.reader.up_projection.weights.quantized.spec")]
    pub up_quant: Option<String>,
}

impl<'de> Visitor<'de> for Index {
    type Value = (HashMap<String, Tensor>, Specs);

    fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str("a safetensors index")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut tensors = HashMap::new();
        let mut metadata_seen = false;
        let mut specs = Specs::default();
        while let Some(name) = map.next_key::<String>()? {
            if tensors.contains_key(&name) || (name == "__metadata__" && metadata_seen) {
                return Err(A::Error::custom("duplicate index entry"));
            }
            if name == "__metadata__" {
                metadata_seen = true;
                specs = map.next_value::<Option<Specs>>()?.unwrap_or_default();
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
            tensors.insert(name, tensor);
        }
        Ok((tensors, specs))
    }
}

pub(super) fn read(mut file: File) -> io::Result<Weights> {
    let metadata = file.metadata()?;
    let file_bytes = metadata.len();
    let mut prefix = [0; 8];
    file.read_exact(&mut prefix)?;
    let len = u64::from_le_bytes(prefix);
    if !(2..=8 << 20).contains(&len) || len + 8 > file_bytes {
        return Err(invalid("invalid safetensors header length"));
    }
    let mut header = vec![0; len as usize];
    file.read_exact(&mut header)?;
    let mut parser = serde_json::Deserializer::from_slice(&header);
    let (mut index, specs) = parser.deserialize_map(Index)?;
    parser.end()?;
    let mut ranges: Vec<_> = index.values().map(|t| t.data_offsets).collect();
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
    // Export only checked, absolute byte ranges to the Metal worker.
    for tensor in index.values_mut() {
        for offset in &mut tensor.data_offsets {
            *offset += 8 + len;
        }
    }
    Ok(Weights {
        file_bytes,
        tensors: ranges.len(),
        index,
        specs,
        metadata,
    })
}
