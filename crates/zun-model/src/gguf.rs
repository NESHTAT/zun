//! Strict, single-file GGUF v3 reader for Q4_K matrices and FP32 vectors.
use super::{invalid, regular};
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Take};
use std::os::unix::fs::FileExt;
use std::path::Path;

mod muse;

const HEADER: u64 = 64 << 20;
struct Header<R>(Take<R>);

impl<R: BufRead> Header<R> {
    fn word(&mut self) -> io::Result<u32> {
        let mut bytes = [0; 4];
        self.0.read_exact(&mut bytes)?;
        Ok(u32::from_le_bytes(bytes))
    }

    fn long(&mut self) -> io::Result<u64> {
        let mut bytes = [0; 8];
        self.0.read_exact(&mut bytes)?;
        Ok(u64::from_le_bytes(bytes))
    }

    fn name(&mut self) -> io::Result<String> {
        let len = self.long()?;
        if !(1..=256).contains(&len) {
            return Err(invalid("invalid GGUF name length"));
        }
        let mut bytes = vec![0; len as usize];
        self.0.read_exact(&mut bytes)?;
        String::from_utf8(bytes).map_err(|_| invalid("invalid GGUF name"))
    }

    fn skip(&mut self, mut len: u64) -> io::Result<()> {
        if len > self.0.limit() {
            return Err(invalid("GGUF metadata exceeds header"));
        }
        while len != 0 {
            let n = self.0.fill_buf()?.len().min(len as usize);
            if n == 0 {
                return Err(invalid("truncated GGUF metadata"));
            }
            self.0.consume(n);
            len -= n as u64;
        }
        Ok(())
    }

    fn field(&mut self, kind: u32) -> io::Result<()> {
        let (kind, count) = if kind == 9 {
            (self.word()?, self.long()?)
        } else {
            (kind, 1)
        };
        if count > 2_000_000 {
            return Err(invalid("oversized GGUF array"));
        }
        let width = match kind {
            0 | 1 | 7 => 1,
            2 | 3 => 2,
            4..=6 => 4,
            10..=12 => 8,
            8 => {
                for _ in 0..count {
                    let len = self.long()?;
                    self.skip(len)?;
                }
                return Ok(());
            }
            _ => return Err(invalid("unsupported GGUF metadata type")),
        };
        self.skip(count * width)
    }
}

#[derive(Clone, Copy, Debug)]
pub struct GgufTensor {
    pub width: u64,
    pub rows: u64,
    pub q4k: bool,
    pub row_bytes: u64,
    offset: u64,
}

pub struct GgufQ4K {
    file: File,
    tensors: HashMap<String, GgufTensor>,
    architecture: String,
}

impl GgufQ4K {
    pub fn open(path: &Path) -> io::Result<Self> {
        Self::parse(path, false)
    }

    /// Validate the text-only Muse Glimmer 1.5 30B Q4_K layout before reading weights.
    pub fn open_muse(path: &Path) -> io::Result<Self> {
        Self::parse(path, true)
    }

    fn parse(path: &Path, strict_muse: bool) -> io::Result<Self> {
        let file = regular(path)?;
        let size = file.metadata()?.len();
        let mut h = Header(BufReader::new(&file).take(HEADER));
        if h.word()? != u32::from_le_bytes(*b"GGUF") || h.word()? != 3 {
            return Err(invalid("expected GGUF v3"));
        }
        let count = h.long()?;
        let fields = h.long()?;
        if !(1..=65536).contains(&count) || fields > 8192 {
            return Err(invalid("invalid GGUF counts"));
        }
        let mut keys = HashSet::new();
        let mut architecture = None;
        let mut alignment = 32u64;
        for _ in 0..fields {
            let key = h.name()?;
            let kind = h.word()?;
            match key.as_str() {
                "general.architecture" if kind == 8 => architecture = Some(h.name()?),
                "general.alignment" if kind == 4 => alignment = h.word()?.into(),
                "general.architecture" | "general.alignment" | "split.count" => {
                    return Err(invalid("invalid or split GGUF"));
                }
                _ if strict_muse => muse::field(&mut h, &key, kind)?,
                _ => h.field(kind)?,
            }
            if !keys.insert(key) {
                return Err(invalid("duplicate GGUF key"));
            }
        }
        let architecture = architecture.ok_or_else(|| invalid("missing GGUF architecture"))?;
        if strict_muse {
            muse::metadata(&architecture, &keys, count)?;
        }
        if !alignment.is_power_of_two() || !(8..=4096).contains(&alignment) {
            return Err(invalid("invalid GGUF alignment"));
        }
        let mut tensors = HashMap::new();
        let mut spans = Vec::new();
        for _ in 0..count {
            let key = h.name()?;
            let rank = h.word()?;
            if !matches!(rank, 1 | 2) {
                return Err(invalid("unsupported GGUF rank"));
            }
            let width = h.long()?;
            let rows = if rank == 2 { h.long()? } else { 1 };
            let kind = h.word()?;
            let offset = h.long()?;
            if strict_muse {
                muse::tensor(&key, rank, width, rows, kind)?;
            }
            if !(1..=1_048_576).contains(&width) || !(1..=1_048_576).contains(&rows) {
                return Err(invalid("unsupported GGUF dimensions"));
            }
            let row_bytes = match kind {
                0 => width * 4,
                12 if rank == 2 && width.is_multiple_of(256) => width / 256 * 144,
                _ => return Err(invalid("expected FP32 or Q4_K")),
            };
            let end = offset
                .checked_add(row_bytes * rows)
                .ok_or_else(|| invalid("GGUF range overflow"))?;
            spans.push((offset, end));
            let tensor = GgufTensor {
                width,
                rows,
                q4k: kind == 12,
                row_bytes,
                offset,
            };
            if tensors.insert(key, tensor).is_some() {
                return Err(invalid("duplicate GGUF tensor"));
            }
        }
        let start = (HEADER - h.0.limit()).next_multiple_of(alignment);
        spans.sort_unstable();
        let mut end = start;
        for (offset, limit) in spans {
            if !offset.is_multiple_of(alignment)
                || start.checked_add(offset) != end.checked_next_multiple_of(alignment)
                || limit > size.saturating_sub(start)
            {
                return Err(invalid("invalid GGUF tensor range"));
            }
            end = start + limit;
        }
        if size != end && Some(size) != end.checked_next_multiple_of(alignment) {
            return Err(invalid("unexpected GGUF trailing data"));
        }
        for t in tensors.values_mut() {
            t.offset += start;
        }
        Ok(Self {
            file,
            tensors,
            architecture,
        })
    }

    pub fn architecture(&self) -> &str {
        &self.architecture
    }
    pub fn tensor_count(&self) -> usize {
        self.tensors.len()
    }
    pub fn tensor(&self, key: &str) -> io::Result<GgufTensor> {
        self.tensors
            .get(key)
            .copied()
            .ok_or_else(|| invalid("missing GGUF tensor"))
    }
    pub fn read_row(&self, key: &str, row: u64, dst: &mut [u8]) -> io::Result<()> {
        let t = self.tensor(key)?;
        if row >= t.rows || dst.len() as u64 != t.row_bytes {
            return Err(invalid("invalid GGUF row"));
        }
        self.file.read_exact_at(dst, t.offset + row * t.row_bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "ZUN_MUSE_GGUF and independent ZUN_Q4K_SAMPLE, no inference"]
    fn local_gguf_ranges() {
        let file = std::env::var_os("ZUN_MUSE_GGUF").unwrap();
        let model = GgufQ4K::open_muse(Path::new(&file)).unwrap();
        assert_eq!(model.architecture(), "muse-glimmer");
        assert_eq!(model.tensor_count(), 731);
        let data = std::fs::read(std::env::var_os("ZUN_Q4K_SAMPLE").unwrap()).unwrap();
        let mut sample = data.as_slice();
        for (name, row) in [
            ("token_embd", 0),
            ("token_embd", 200000),
            ("output", 202047),
            ("blk.0.attn_q", 123),
            ("blk.3.attn_output", 0),
            ("blk.25.ffn_gate", 19967),
            ("blk.51.ffn_down", 6655),
            ("blk.51.attn_k", 255),
        ] {
            let key = format!("{name}.weight");
            let tensor = model.tensor(&key).unwrap();
            assert!(tensor.q4k);
            let width = u32::from_le_bytes(sample[..4].try_into().unwrap());
            assert_eq!(tensor.width, u64::from(width));
            let mut buf = vec![0; tensor.row_bytes as usize];
            model.read_row(&key, row, &mut buf).unwrap();
            assert_eq!(buf, &sample[4..4 + buf.len()]);
            sample = &sample[4 + buf.len() + 4 * width as usize..];
            assert!(model.read_row(&key, tensor.rows, &mut buf).is_err());
            assert!(model.read_row(&key, 0, &mut buf[1..]).is_err());
        }
        assert!(sample.is_empty());
        assert!(!model.tensor("output_norm.weight").unwrap().q4k);
    }
}
