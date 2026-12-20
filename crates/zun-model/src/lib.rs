//! Read-only catalog of local model bundles.
mod chat;
mod decoder;
mod encoder;
mod gguf;
mod header;
mod inkling;
mod lora;
mod qwen4;
mod qwen4_head;
mod qwen4_input;
mod shards;

use std::fs::{self, File};
use std::io::{self, ErrorKind, Read};
use std::path::Path;

pub use chat::InklingChat;
pub use decoder::InklingDecoder;
pub use encoder::{InklingEncoder, Qwen4Codec, Qwen4Effort};
pub use gguf::{GgufQ4K, GgufTensor};
pub use header::Weights;
pub use inkling::{InklingLayout, InklingOrder};
pub use lora::inkling_lora;
pub use qwen4::Qwen4Layout;
pub use qwen4_head::{Qwen4Head, Qwen4Linear};
pub use qwen4_input::{Qwen4Input, Qwen4Row};
use serde::Serialize;
pub use shards::Sharded;

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(ErrorKind::InvalidData, message)
}

fn regular(path: &Path) -> io::Result<File> {
    if !path.symlink_metadata()?.is_file() {
        return Err(invalid("expected regular model file"));
    }
    let file = File::open(path)?;
    if file.metadata()?.len() == 0 {
        return Err(invalid("empty model file"));
    }
    Ok(file)
}

#[derive(Serialize)]
pub struct Entry {
    pub name: String,
    pub missing: Vec<&'static str>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub mlx: bool,
}

const REQUIRED: [&str; 3] = ["config.json", "model.safetensors", "tokenizer.json"];

pub fn list(root: &Path) -> io::Result<Vec<Entry>> {
    let mut entries = Vec::new();
    for item in fs::read_dir(root)? {
        let item = item?;
        let Ok(name) = item.file_name().into_string() else {
            continue;
        };
        if name.starts_with('.') || !item.file_type()?.is_dir() {
            continue;
        }
        let dir = item.path();
        let indexed = regular(&dir.join(shards::INDEX)).is_ok();
        if !indexed
            && !dir.join("model.safetensors").try_exists()?
            && !dir.join("config.json").try_exists()?
        {
            continue;
        }
        let missing = REQUIRED
            .into_iter()
            .filter(|file| (*file != "model.safetensors" || !indexed) && regular(&dir.join(file)).is_err())
            .collect();
        let mlx = indexed || Sharded::candidate(root, &name);
        entries.push(Entry { name, missing, mlx });
    }
    entries.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(entries)
}

pub struct Model {
    pub weights: Weights,
    config: serde_json::Value,
}

impl Model {
    pub fn inspect(root: &Path, name: &str) -> io::Result<Self> {
        Self::open_bundle(root, name).map(|(model, _)| model)
    }

    fn config(root: &Path, name: &str) -> io::Result<serde_json::Value> {
        if name.is_empty() || name.starts_with('.') || name.contains('/') {
            return Err(invalid("expected a model folder name, not a path"));
        }
        let dir = root.join(name);
        if !dir.symlink_metadata()?.is_dir() {
            return Err(invalid("expected model directory"));
        }
        regular(&dir.join("tokenizer.json"))?;
        let mut bytes = Vec::new();
        const LIMIT: u64 = 4 << 20;
        regular(&dir.join("config.json"))?
            .take(LIMIT + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() as u64 > LIMIT {
            return Err(invalid("configuration too large"));
        }
        let config: serde_json::Value = serde_json::from_slice(&bytes)?;
        if !config.is_object() {
            return Err(invalid("expected configuration object"));
        }
        Ok(config)
    }

    fn open_bundle(root: &Path, name: &str) -> io::Result<(Self, File)> {
        let config = Self::config(root, name)?;
        let file = regular(&root.join(name).join("model.safetensors"))?;
        let weights = header::read(file.try_clone()?)?;
        Ok((Self { weights, config }, file))
    }
}
