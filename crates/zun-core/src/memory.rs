use serde::Serialize;
use zun_model::{InklingLayout, Qwen4Layout};

#[derive(Debug, Serialize)]
pub struct Qwen4State {
    pub sparse_layers: [usize; 10],
    pub delta_layers: usize,
    pub recurrent_bytes: u64,
    pub convolution_bytes: u64,
    pub index_bytes: u64,
}

#[derive(Debug, Serialize)]
pub struct Estimate {
    pub context: u32,
    pub weights_bytes: u64,
    pub kv_bytes: u64,
    pub history_bytes: u64,
    pub reserve_bytes: u64,
    pub total_bytes: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub qwen4: Option<Qwen4State>,
}

impl Estimate {
    /// Full file residency, FP16 KV and FP32 recurrent state. No SSD offload assumed.
    pub fn sharded(model: &zun_model::Sharded, context: u32) -> Option<Self> {
        let config = &model.config;
        let t = config.get("text_config").unwrap_or(config);
        let dim = |key: &str| t[key].as_u64().filter(|n| (1..=65536).contains(n));
        let layers = dim("num_hidden_layers")?;
        if !(1..=131072).contains(&context) || u64::from(context) > t["max_position_embeddings"].as_u64()? {
            return None;
        }
        let mut full = layers;
        let mut local_positions = 0;
        let mut history_bytes = 0u64;
        match model.model_type.as_deref()? {
            "muse_glimmer" => {
                let types = t["layer_types"].as_array()?;
                if types.len() as u64 != layers
                    || layers != 52
                    || dim("sliding_window")? != 2048
                    || dim("num_key_value_heads")? != 2
                    || dim("head_dim")? != 128
                    || types.iter().enumerate().any(|(i, kind)| {
                        kind != if i % 4 == 3 {
                            "full_attention"
                        } else {
                            "sliding_attention"
                        }
                    })
                {
                    return None;
                }
                full = layers / 4;
                local_positions = (layers - full) * u64::from(context.min(2048));
            }
            "qwen3_5" | "qwen3_5_moe" | "qwen4_moe" | "qwen3_next" => {
                let types = t["layer_types"].as_array()?;
                if types.len() as u64 != layers
                    || types
                        .iter()
                        .any(|k| k != "full_attention" && k != "linear_attention")
                {
                    return None;
                }
                full = types.iter().filter(|k| *k == "full_attention").count() as u64;
                let k = dim("linear_key_head_dim")?;
                let v = dim("linear_value_head_dim")?;
                let heads = dim("linear_num_value_heads")?;
                let width = 2 * k * dim("linear_num_key_heads")? + v * heads;
                let conv = width * (dim("linear_conv_kernel_dim")? - 1);
                history_bytes = (heads * k * v + conv).checked_mul(4 * (layers - full))?;
                if model.model_type.as_deref() == Some("qwen4_moe") {
                    let index = 4 * dim("indexer_head_dim")? * dim("indexer_kv_heads")? * full;
                    history_bytes = history_bytes.checked_add(index.checked_mul(context.into())?)?;
                    if let Some(ids) = t.get("ple_layer_ids") {
                        let count = ids.as_array()?.len() as u64;
                        if count > layers {
                            return None;
                        }
                        if count > 0 {
                            let window = (dim("ple_conv_kernel_size")? - 1) * dim("ngram_size")?;
                            let channels = dim("hidden_size")? * dim("hc_count")?;
                            let bytes = (4 * count).checked_mul(channels)?.checked_mul(window)?;
                            history_bytes = history_bytes.checked_add(bytes)?;
                        }
                    }
                }
            }
            "llama" | "mistral" | "qwen2" | "qwen3" | "qwen3_moe" => {}
            _ => return None,
        }
        let head_dim = dim("head_dim").or_else(|| {
            let hidden = dim("hidden_size")?;
            let heads = dim("num_attention_heads")?;
            hidden.is_multiple_of(heads).then_some(hidden / heads)
        })?;
        let row = 4 * dim("num_key_value_heads")? * head_dim;
        let kv_bytes = row.checked_mul(full * u64::from(context) + local_positions)?;
        let reserve_bytes = 3 << 30;
        let weights_bytes = model.file_bytes;
        let total_bytes = weights_bytes
            .checked_add(kv_bytes)?
            .checked_add(history_bytes)?
            .checked_add(reserve_bytes)?;
        Some(Self {
            context,
            weights_bytes,
            kv_bytes,
            history_bytes,
            reserve_bytes,
            total_bytes,
            qwen4: None,
        })
    }

    /// Conservative planning scenario, not a measured footprint or permission to launch.
    pub fn inkling_4k(layout: &InklingLayout, weights_bytes: u64) -> Option<Self> {
        const CONTEXT: u32 = 4096;
        const KV_WIDTH: u64 = 8 * 128;
        // K and V each store 8 quantized heads with a two-byte scale per head.
        const KV_ROW: u64 = 2 * (KV_WIDTH + 8 * 2);
        // Three prior FP32 rows for K, V, attention output and feed-forward output.
        const HISTORY: u64 = 3 * (KV_WIDTH * 2 + 2304 * 2) * 4;
        let mut kv_bytes = 0;
        for window in layout.windows {
            let retained = window.unwrap_or(CONTEXT).min(CONTEXT);
            // Include room for an uncommitted block before evicting old entries.
            kv_bytes += u64::from(retained + CONTEXT) * KV_ROW;
        }
        let history_bytes = HISTORY * layout.windows.len() as u64;
        let reserve_bytes = 3 << 30;
        let total_bytes = weights_bytes.checked_add(kv_bytes + history_bytes + reserve_bytes)?;
        Some(Self {
            qwen4: None,
            context: CONTEXT,
            weights_bytes,
            kv_bytes,
            history_bytes,
            reserve_bytes,
            total_bytes,
        })
    }

    /// Text-only scenario. Sparse selection does not bound the historical KV store.
    pub fn qwen4(layout: &Qwen4Layout, weights_bytes: u64, context: u32) -> Option<Self> {
        let schedule = crate::qwen4::Schedule::new(layout, context)?;
        let sparse_layers = *layout.sparse_layers();
        let delta_layers = schedule.visits.len() - sparse_layers.len();
        let kv_bytes = schedule.breakdown.kv;
        let index_bytes = schedule.breakdown.index;
        let recurrent_bytes = schedule.breakdown.recurrent;
        let convolution_bytes = schedule.breakdown.convolution;
        let history_bytes = recurrent_bytes + convolution_bytes + index_bytes;
        let reserve_bytes = 3 << 30;
        let total_bytes = weights_bytes.checked_add(schedule.state_bytes + reserve_bytes)?;
        Some(Self {
            context,
            weights_bytes,
            kv_bytes,
            history_bytes,
            reserve_bytes,
            total_bytes,
            qwen4: Some(Qwen4State {
                sparse_layers,
                delta_layers,
                recurrent_bytes,
                convolution_bytes,
                index_bytes,
            }),
        })
    }

    pub fn margin(&self, available_bytes: u64) -> i128 {
        i128::from(available_bytes) - i128::from(self.total_bytes)
    }
}
