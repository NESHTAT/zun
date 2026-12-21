//! Demand-paged Qwen4 MLX N-gram rows and per-sequence token lookup.
use std::io;
use zun_model::Sharded;

mod block;
pub use block::{
    AttentionEntry, AttentionInput, Block, Layer, LayerState, PREFILL, State, TextGraph, Vocabulary,
};

const BASE: &str = "language_model.model.layers.1.ple.ple_embedding.ngram_embedding";
const EMBEDDING: &str = "language_model.model.layers.1.ple.ple_embedding";
const PARTS: usize = 128;
const SETS: usize = 1024;
const WAYS: usize = 4;
const WIDTH: usize = 128;
type Row = [f32; WIDTH];

#[derive(Default, Clone, Copy, PartialEq, Debug)]
pub struct History {
    recent: [Option<u32>; 2],
}

struct Lookup {
    multipliers: [u64; 3],
    sizes: [u64; 16],
    offsets: [u64; 16],
    eos: u32,
    vocab: u32,
}

fn integers<const N: usize>(model: &Sharded, suffix: &str) -> io::Result<[u64; N]> {
    let name = format!("{EMBEDDING}.{suffix}");
    if model.shape(&name, "I64")? != [N as u64] {
        return Err(invalid());
    }
    let mut bytes = vec![0; N * 8];
    model.read_range(&name, 0, &mut bytes)?;
    let mut result = [0; N];
    for (out, &word) in result.iter_mut().zip(bytes.as_chunks::<8>().0) {
        *out = u64::try_from(i64::from_le_bytes(word)).map_err(|_| invalid())?;
    }
    Ok(result)
}

impl Lookup {
    fn open(model: &Sharded, rows: u64) -> io::Result<Self> {
        let t = &model.config["text_config"];
        let number = |name: &str| {
            t[name]
                .as_u64()
                .and_then(|v| u32::try_from(v).ok())
                .ok_or_else(invalid)
        };
        let vocab = number("vocab_size")?;
        let eos = number("eos_token_id")?;
        if vocab < 2
            || eos >= vocab
            || t["ngram_size"] != 3
            || t["heads_per_ngram"] != 8
            || t["ple_embed_dim"] != 2048
            || t["make_ngram_vocab_size_divisible_by"] != 512
        {
            return Err(invalid());
        }
        let multipliers = integers(model, "layer_multipliers")?;
        let sizes = integers(model, "ngram_heads_vocab_sizes")?;
        let offsets = integers(model, "ngram_heads_offsets")?;
        let max = i64::MAX as u64 / u64::from(vocab - 1);
        if multipliers.iter().any(|&v| v == 0 || v > max) {
            return Err(invalid());
        }
        let mut end = 0u64;
        for (&size, &start) in sizes.iter().zip(&offsets) {
            if size == 0 || start != end {
                return Err(invalid());
            }
            end = end.checked_add(size).ok_or_else(invalid)?;
        }
        if end.checked_next_multiple_of(512) != Some(rows) {
            return Err(invalid());
        }
        Ok(Self {
            multipliers,
            sizes,
            offsets,
            eos,
            vocab,
        })
    }

    fn indices(&self, history: History, token: u32) -> io::Result<[u64; 16]> {
        let [last, older] = history.recent.map(|v| v.unwrap_or(self.eos));
        if token.max(last).max(older) >= self.vocab {
            return Err(invalid());
        }
        let [a, b, c] = self.multipliers;
        let pair = (u64::from(token) * a) ^ (u64::from(last) * b);
        let triple = pair ^ (u64::from(older) * c);
        Ok(std::array::from_fn(|i| {
            let mixed = if i < 8 { pair } else { triple };
            self.offsets[i] + mixed % self.sizes[i]
        }))
    }
}

#[derive(Clone)]
struct Entry {
    id: u64,
    row: Row,
}

#[derive(Clone)]
struct Set {
    entries: [Option<Entry>; WAYS],
    hand: usize,
}

pub const CACHE_BYTES: u64 = (SETS * size_of::<Set>()) as u64;

struct Part {
    start: u64,
    keys: [String; 3],
}

pub struct Table<'a> {
    model: &'a Sharded,
    lookup: Lookup,
    parts: Vec<Part>,
    rows: u64,
    scale: f32,
    cache: Vec<Set>,
    hits: u64,
    misses: u64,
}

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid Qwen4 affine N-gram table")
}

fn bf16(bytes: &[u8]) -> f32 {
    f32::from_bits(u32::from(u16::from_le_bytes([bytes[0], bytes[1]])) << 16)
}

fn decode(bytes: &[u8; 80], gain: f32) -> io::Result<Row> {
    let mut row = [0.; WIDTH];
    for (group, dst) in row.as_chunks_mut::<32>().0.iter_mut().enumerate() {
        // MLX affine scales can be negative, unlike offset-binary INT8 scales.
        let scale = bf16(&bytes[64 + 2 * group..]);
        let bias = bf16(&bytes[72 + 2 * group..]);
        for (i, value) in dst.iter_mut().enumerate() {
            let code = (bytes[group * 16 + i / 2] >> (4 * (i % 2))) & 15;
            *value = (f32::from(code) * scale + bias) * gain;
            if !value.is_finite() {
                return Err(invalid());
            }
        }
    }
    Ok(row)
}

impl<'a> Table<'a> {
    pub fn open(model: &'a Sharded) -> io::Result<Self> {
        let config = &model.config;
        if model.model_type.as_deref() != Some("qwen4_moe")
            || config["text_config"]["split_ngram_parts"] != PARTS
        {
            return Err(invalid());
        }
        let mut rows = 0u64;
        let mut parts = Vec::with_capacity(PARTS);
        for i in 0..PARTS {
            let base = format!("{BASE}.shards.{i}");
            let q = &config["quantization"][&base];
            let keys = ["weight", "scales", "biases"].map(|suffix| format!("{base}.{suffix}"));
            let &[count, 16] = model.shape(&keys[0], "U32")? else {
                return Err(invalid());
            };
            if count == 0
                || q["mode"] != "affine"
                || q["bits"] != 4
                || q["group_size"] != 32
                || model.shape(&keys[1], "BF16")? != [count, 4]
                || model.shape(&keys[2], "BF16")? != [count, 4]
            {
                return Err(invalid());
            }
            parts.push(Part { start: rows, keys });
            rows = rows.checked_add(count).ok_or_else(invalid)?;
        }
        let key = format!("{BASE}.weight_scale");
        if model.shape(&key, "BF16")? != [1] {
            return Err(invalid());
        }
        let mut raw = [0; 2];
        model.read_range(&key, 0, &mut raw)?;
        let scale = bf16(&raw);
        if !scale.is_finite() {
            return Err(invalid());
        }
        let cache = vec![
            Set {
                entries: [const { None }; WAYS],
                hand: 0
            };
            SETS
        ];
        Ok(Self {
            model,
            lookup: Lookup::open(model, rows)?,
            parts,
            rows,
            scale,
            cache,
            hits: 0,
            misses: 0,
        })
    }

    pub fn rows(&self) -> u64 {
        self.rows
    }

    /// Gather a complete token embedding before committing the new history.
    pub fn step(&mut self, history: &mut History, token: u32) -> io::Result<[f32; 2048]> {
        let ids = self.lookup.indices(*history, token)?;
        let mut output = [0.; 2048];
        for (dst, id) in output.as_chunks_mut::<WIDTH>().0.iter_mut().zip(ids) {
            dst.copy_from_slice(&self.row(id)?);
        }
        history.recent = if token == self.lookup.eos {
            [None; 2]
        } else {
            [Some(token), history.recent[0]]
        };
        Ok(output)
    }

    pub fn stats(&self) -> (u64, u64) {
        (self.hits, self.misses)
    }

    pub fn row(&mut self, id: u64) -> io::Result<Row> {
        if id >= self.rows {
            return Err(invalid());
        }
        let set = &mut self.cache[id as usize % SETS];
        if let Some(hit) = set.entries.iter().flatten().find(|e| e.id == id) {
            self.hits += 1;
            return Ok(hit.row);
        }
        let part = &self.parts[self.parts.partition_point(|p| p.start <= id) - 1];
        let local = id - part.start;
        let mut bytes = [0; 80];
        self.model
            .read_range(&part.keys[0], local * 64, &mut bytes[..64])?;
        self.model
            .read_range(&part.keys[1], local * 8, &mut bytes[64..72])?;
        self.model
            .read_range(&part.keys[2], local * 8, &mut bytes[72..])?;
        let row = decode(&bytes, self.scale)?;
        set.entries[set.hand] = Some(Entry { id, row });
        set.hand = (set.hand + 1) % WAYS;
        self.misses += 1;
        Ok(row)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pair_ignores_oldest_token_but_triple_uses_it() {
        let lookup = Lookup {
            multipliers: [1, 3, 5],
            sizes: [101; 16],
            offsets: std::array::from_fn(|i| 101 * i as u64),
            eos: 10,
            vocab: 11,
        };
        let history = History {
            recent: [Some(1), Some(2)],
        };
        let rows = lookup.indices(history, 4).unwrap();
        assert_eq!(rows[0], 7);
        assert_eq!(rows[8], 808 + 13);
        assert_eq!(lookup.indices(History::default(), 4).unwrap()[0], 26);
        assert!(lookup.indices(history, 11).is_err());
    }

    #[test]
    fn affine_groups_keep_signed_scales_and_nibble_order() {
        let mut bytes = [0; 80];
        bytes[..64].fill(0xf1);
        bytes[64..66].copy_from_slice(&0xbf80u16.to_le_bytes());
        bytes[74..76].copy_from_slice(&0x4000u16.to_le_bytes());
        let row = decode(&bytes, 0.5).unwrap();
        assert_eq!([row[0], row[31], row[32], row[64]], [-0.5, -7.5, 1., 0.]);
        bytes[78..].copy_from_slice(&0x7fc0u16.to_le_bytes());
        assert!(decode(&bytes, 1.).is_err());
    }

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR to the local MLX oQ4e bundle"]
    fn local_ple_rows() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let model = Sharded::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        let mut table = Table::open(&model).unwrap();
        assert_eq!(table.rows(), 160_003_584);
        for (id, l1) in [
            (0, 28.439453125),
            (63 * 1_250_028 + 1_000_000, 24.443603515625),
            (table.rows() - 1, 1.2730712890625),
        ] {
            let row = table.row(id).unwrap();
            assert_eq!(row.iter().map(|x| f64::from(x.abs())).sum::<f64>(), l1);
            assert_eq!(row, table.row(id).unwrap());
        }
        assert!(table.row(table.rows()).is_err());
        assert_eq!(table.stats(), (3, 3));
        for i in 1..=4 {
            table.row(i * SETS as u64).unwrap();
        }
        table.row(0).unwrap();
        assert_eq!(table.stats(), (3, 8));
        let mut table = Table::open(&model).unwrap();
        let mut norm = 0.;
        for part in 0..128 {
            for id in [part * 1_250_028, (part + 1) * 1_250_028 - 1] {
                let row = table.row(id).unwrap();
                norm += row.iter().map(|x| f64::from(x.abs())).sum::<f64>();
                assert_eq!(table.row(id).unwrap(), row);
            }
        }
        assert_eq!(table.stats(), (256, 256));
        assert_eq!(norm, 6403.7081298828125);
        println!("256 boundary rows, L1={norm}, cache={CACHE_BYTES} bytes");
        let mut table = Table::open(&model).unwrap();
        let mut history = History::default();
        for (token, expected) in [
            (0, 434.046630859375),
            (95, 396.90625),
            (248319, 407.857666015625),
            (248044, 379.158203125),
            (0, 434.046630859375),
        ] {
            let row = table.step(&mut history, token).unwrap();
            assert_eq!(row.iter().map(|x| f64::from(x.abs())).sum::<f64>(), expected);
        }
        let saved = history;
        assert!(table.step(&mut history, 248320).is_err());
        assert_eq!(history, saved);
        assert_eq!(table.stats(), (16, 64));
    }
}
