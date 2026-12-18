use super::{header, invalid, regular};
use std::io::{self, Read, Seek, SeekFrom};
use std::path::Path;

/// One supported PEFT layout. Keep the low-rank factors separate from the checkpoint.
pub fn inkling_lora(root: &Path) -> io::Result<Vec<f32>> {
    let dir = root.join("Inkling-2-Mini-Uncensored-LoRA");
    if !dir.symlink_metadata()?.is_dir() {
        return Err(invalid("expected a local adapter directory"));
    }
    let mut config = Vec::new();
    regular(&dir.join("adapter_config.json"))?
        .take(65537)
        .read_to_end(&mut config)?;
    if config.len() > 65536 {
        return Err(invalid("adapter config too large"));
    }
    let c: serde_json::Value = serde_json::from_slice(&config)?;
    if c["peft_type"] != "LORA"
        || c["base_model_name_or_path"] != "thinkingmachines/Inkling-2-Mini"
        || c["r"] != 2
        || c["lora_alpha"] != 2
        || c["bias"] != "none"
        || c["fan_in_fan_out"] != false
        || c["use_dora"] != false
        || c["use_rslora"] != false
        || !c["modules_to_save"].is_null()
        || !c["rank_pattern"].is_null()
        || !c["alpha_pattern"].is_null()
    {
        return Err(invalid("unsupported Inkling adapter settings"));
    }
    let mut file = regular(&dir.join("adapter_model.safetensors"))?;
    let weights = header::read(file.try_clone()?)?;
    if weights.tensors != 40 {
        return Err(invalid("expected 20 adapter pairs"));
    }
    let mut values = Vec::with_capacity(215040);
    for layer in 4..24 {
        for (part, shape) in [("A", [2, 3072]), ("B", [2304, 2])] {
            let key = format!("base_model.model.model.llm.layers.{layer}.attn.wo_ud.lora_{part}.weight");
            let t = weights
                .index
                .get(&key)
                .ok_or_else(|| invalid("missing adapter matrix"))?;
            if t.dtype != "F32" || t.shape != shape {
                return Err(invalid("invalid adapter shape"));
            }
            let [start, end] = t.data_offsets;
            file.seek(SeekFrom::Start(start))?;
            let mut data = vec![0; (end - start) as usize];
            file.read_exact(&mut data)?;
            for &bytes in data.as_chunks::<4>().0 {
                let v = f32::from_le_bytes(bytes);
                if !v.is_finite() || v.abs() > 1.0 {
                    return Err(invalid("invalid adapter coefficient"));
                }
                values.push(v);
            }
        }
    }
    Ok(values)
}
