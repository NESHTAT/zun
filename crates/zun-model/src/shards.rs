//! Validate the external tensor map against every shard before serving byte ranges.
use super::{Model, Weights, header, invalid, regular};
use serde::de::{Error, MapAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::{BTreeSet, HashMap};
use std::fs::File;
use std::io::{self, Read};
use std::os::unix::fs::FileExt;
use std::path::Path;

pub(super) const INDEX: &str = "model.safetensors.index.json";

#[derive(Deserialize)]
struct Manifest {
    #[serde(deserialize_with = "unique_map")]
    weight_map: HashMap<String, String>,
    metadata: Option<Metadata>,
}

#[derive(Deserialize)]
struct Metadata {
    total_size: Option<u64>,
}

fn unique_map<'de, D: Deserializer<'de>>(d: D) -> Result<HashMap<String, String>, D::Error> {
    struct Names;
    impl<'de> Visitor<'de> for Names {
        type Value = HashMap<String, String>;
        fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
            f.write_str("a tensor-to-shard map")
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut result = HashMap::new();
            while let Some((name, file)) = map.next_entry::<String, String>()? {
                if name.is_empty()
                    || file.starts_with('.')
                    || !file.ends_with(".safetensors")
                    || file.len() > 255
                    || !file
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
                    || result.insert(name, file).is_some()
                {
                    return Err(A::Error::custom("invalid or duplicate shard entry"));
                }
            }
            Ok(result)
        }
    }
    d.deserialize_map(Names)
}

#[derive(Serialize)]
pub struct Sharded {
    pub file_bytes: u64,
    pub payload_bytes: u64,
    pub tensors: usize,
    pub shards: usize,
    pub model_type: Option<String>,
    pub bits: Option<u64>,
    #[serde(skip)]
    pub config: serde_json::Value,
    #[serde(skip)]
    files: HashMap<String, (File, Weights)>,
    #[serde(skip)]
    map: HashMap<String, String>,
}

impl Sharded {
    /// Discovery only. A present index is authoritative, even if unreadable.
    pub fn candidate(root: &Path, name: &str) -> bool {
        if name.is_empty() || name.starts_with('.') || name.contains('/') {
            return false;
        }
        let dir = root.join(name);
        dir.join(INDEX).symlink_metadata().is_ok()
            || (dir.join("model.safetensors").is_file()
                && Model::config(root, name).is_ok_and(|config| Self::single_config(&config)))
    }

    fn single_config(config: &serde_json::Value) -> bool {
        let q = &config["quantization"];
        matches!(
            config["model_type"].as_str(),
            Some("qwen3_5" | "qwen3_5_moe" | "qwen2" | "qwen3" | "qwen3_moe" | "llama" | "mistral")
        ) && matches!(q["bits"].as_u64(), Some(2..=8))
            && matches!(q["group_size"].as_u64(), Some(32 | 64 | 128))
            && (q.get("mode").is_none() || q["mode"] == "affine")
    }

    fn single(dir: &Path, config: serde_json::Value) -> io::Result<Self> {
        if !Self::single_config(&config) {
            return Err(invalid("unsupported single-file MLX configuration"));
        }
        const FILE: &str = "model.safetensors";
        for item in std::fs::read_dir(dir)? {
            let filename = item?.file_name();
            let name = filename.to_string_lossy();
            if name != FILE && name.starts_with("model") && name.ends_with(".safetensors") {
                return Err(invalid("multiple MLX weight files require an index"));
            }
        }
        let file = regular(&dir.join(FILE))?;
        let weights = header::read(file.try_clone()?)?;
        let payload_bytes = weights
            .index
            .values()
            .map(|t| t.data_offsets[1] - t.data_offsets[0])
            .sum();
        let map = weights
            .index
            .keys()
            .map(|k| (k.clone(), FILE.to_owned()))
            .collect();
        Ok(Self {
            file_bytes: weights.file_bytes,
            payload_bytes,
            tensors: weights.tensors,
            shards: 1,
            model_type: config["model_type"].as_str().map(str::to_owned),
            bits: config["quantization"]["bits"].as_u64(),
            config,
            files: HashMap::from([(FILE.to_owned(), (file, weights))]),
            map,
        })
    }

    pub fn open(root: &Path, name: &str) -> io::Result<Self> {
        let config = Model::config(root, name)?;
        let dir = root.join(name);
        if let Err(e) = dir.join(INDEX).symlink_metadata() {
            if e.kind() == io::ErrorKind::NotFound {
                return Self::single(&dir, config);
            }
            return Err(e);
        }
        let index = regular(&dir.join(INDEX))?;
        const LIMIT: u64 = 16 << 20;
        let mut bytes = Vec::new();
        index.take(LIMIT + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 > LIMIT {
            return Err(invalid("shard index too large"));
        }
        let manifest: Manifest = serde_json::from_slice(&bytes)?;
        let map = manifest.weight_map;
        let names: BTreeSet<_> = map.values().collect();
        if !(1..=256).contains(&names.len()) {
            return Err(invalid("expected 1 to 256 shards"));
        }
        let mut files = HashMap::new();
        let mut file_bytes = 0u64;
        let mut payload_bytes = 0u64;
        let mut tensors = 0;
        for filename in names {
            let file = regular(&dir.join(filename))?;
            let weights = header::read(file.try_clone()?)?;
            file_bytes = file_bytes
                .checked_add(weights.file_bytes)
                .ok_or_else(|| invalid("shard size overflow"))?;
            for (key, tensor) in &weights.index {
                if map.get(key) != Some(filename) {
                    return Err(invalid("unlisted tensor or incorrect shard assignment"));
                }
                payload_bytes += tensor.data_offsets[1] - tensor.data_offsets[0];
                tensors += 1;
            }
            if file_bytes - payload_bytes > 64 << 20 {
                return Err(invalid("combined shard headers too large"));
            }
            files.insert(filename.clone(), (file, weights));
        }
        if tensors != map.len() {
            return Err(invalid("missing tensor in sharded checkpoint"));
        }
        if let Some(size) = manifest.metadata.and_then(|m| m.total_size)
            && size != payload_bytes
            && size != file_bytes
        {
            return Err(invalid("shard index total size mismatch"));
        }
        Ok(Self {
            file_bytes,
            payload_bytes,
            tensors,
            shards: files.len(),
            model_type: config["model_type"].as_str().map(str::to_owned),
            bits: config["quantization"]["bits"].as_u64(),
            config,
            files,
            map,
        })
    }

    /// The caller supplies the buffer. A read may never cross into the next tensor.
    pub fn read_range(&self, name: &str, offset: u64, buf: &mut [u8]) -> io::Result<()> {
        let (file, tensor) = self.tensor(name)?;
        let [start, end] = tensor.data_offsets;
        let pos = start
            .checked_add(offset)
            .filter(|&p| p <= end && buf.len() as u64 <= end - p)
            .ok_or_else(|| invalid("read outside tensor"))?;
        file.read_exact_at(buf, pos)
    }

    pub fn prefix_bytes(&self, prefix: &str) -> u64 {
        self.files
            .values()
            .flat_map(|(_, weights)| &weights.index)
            .filter(|(name, _)| name.starts_with(prefix))
            .map(|(_, tensor)| tensor.data_offsets[1] - tensor.data_offsets[0])
            .sum()
    }

    pub fn shape(&self, name: &str, dtype: &str) -> io::Result<&[u64]> {
        let (_, tensor) = self.tensor(name)?;
        if tensor.dtype != dtype {
            return Err(invalid("unexpected tensor dtype"));
        }
        Ok(&tensor.shape)
    }

    fn tensor(&self, name: &str) -> io::Result<(&File, &header::Tensor)> {
        let shard = self.map.get(name).ok_or_else(|| invalid("unknown tensor"))?;
        let (file, weights) = self.files.get(shard).ok_or_else(|| invalid("unknown shard"))?;
        Ok((file, &weights.index[name]))
    }
}
