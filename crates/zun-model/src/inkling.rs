use std::io;

use super::{Model, invalid};

/// Number of cache slots for each invocation, not each physical layer.
pub struct InklingLayout {
    pub windows: [Option<u32>; 48],
}

/// Only the fixed three-pass Mini topology has an execution schedule.
/// The memory estimator can also inspect other orderings.
pub struct InklingOrder {
    layers: [usize; 48],
}

impl InklingOrder {
    pub fn layers(&self) -> &[usize; 48] {
        &self.layers
    }

    pub fn mini() -> Self {
        Self {
            layers: std::array::from_fn(|i| match i {
                0..6 => i,
                6..42 => 6 + (i - 6) % 12,
                _ => i - 24,
            }),
        }
    }
}

impl Model {
    #[cfg(unix)]
    pub fn inkling_execution_index(&self) -> std::io::Result<serde_json::Value> {
        use std::os::unix::fs::MetadataExt;
        let order = self.inkling_order()?;
        let embedding = &self.config["decoder_config"]["embedding_config"];
        if embedding["logit_soft_cap"] != 30.0 || !embedding["logit_scale"].is_null() {
            return Err(invalid("unsupported Inkling logit scaling"));
        }
        let meta = &self.weights.metadata;
        Ok(serde_json::json!({
            "file":{"device":meta.dev(),"inode":meta.ino(),"length":meta.len()},
            "tensors":self.weights.index,
            "layers":order.layers().as_slice(),
        }))
    }

    pub fn inkling_order(&self) -> io::Result<InklingOrder> {
        let layout = self.inkling_layout()?;
        let t = &self.config["decoder_config"]["transformer_config"];
        let order = InklingOrder::mini();
        let unsupported = || invalid("unsupported Inkling Mini loop or residual configuration");
        if t["residual_config"]["type"] != "BlockAttnResConfig" || t["residual_config"]["epsilon"] != 1e-6 {
            return Err(unsupported());
        }
        for (i, &id) in order.layers.iter().enumerate() {
            let layer = &t["layer_configs"][id];
            let mixer = &layer["mixer"]["connection_config"];
            let mlp = &layer["mlp"]["connection_config"];
            let full = id % 6 == 5;
            let mode = if id == 0 {
                "partial"
            } else if full {
                "separate"
            } else {
                "shared"
            };
            if t["layer_order"][i] != id
                || layout.windows[i] != (!full).then_some(1024)
                || mixer["type"] != "AttnResQKVReadConfig"
                || mixer["read_mode"] != mode
                || mixer["starts_block"] != id.is_multiple_of(6)
                || mlp["type"] != "AttnResReadConfig"
            {
                return Err(unsupported());
            }
            for name in ["mixer", "mlp"] {
                let gate = &layer[name]["connection_config"]["message_gate_config"];
                if layer[name]["output_conv_config"]["kernel_size"] != 4
                    || (if (6..18).contains(&id) {
                        gate["rank"] != 64
                    } else {
                        !gate.is_null()
                    })
                {
                    return Err(unsupported());
                }
            }
        }
        Ok(order)
    }

    pub fn inkling_layout(&self) -> io::Result<InklingLayout> {
        let transformer = &self.config["decoder_config"]["transformer_config"];
        let unsupported = || invalid("unsupported Inkling attention layout");
        let layers = transformer["layer_configs"].as_array().ok_or_else(unsupported)?;
        let order = transformer["layer_order"].as_array().ok_or_else(unsupported)?;
        let mut windows = [None; 48];
        if transformer["model_dim"] != 2304 || layers.len() != 24 || order.len() != windows.len() {
            return Err(unsupported());
        }
        for (window, index) in windows.iter_mut().zip(order) {
            let physical = index
                .as_u64()
                .and_then(|n| usize::try_from(n).ok())
                .ok_or_else(unsupported)?;
            let layer = layers.get(physical).ok_or_else(unsupported)?;
            let attention = &layer["mixer"]["body_config"];
            if !layer["kv_source_layer_index"].is_null()
                || attention["type"] != "AttentionConfig"
                || attention["is_kv_sharing"] != false
                || attention["num_groups"] != 8
                || attention["head_dim"] != 128
            {
                return Err(unsupported());
            }
            *window = match attention.get("sliding_window_size") {
                Some(v) if v.is_null() => None,
                Some(v) if v == 1024 => Some(1024),
                _ => return Err(unsupported()),
            };
        }
        if windows.iter().flatten().count() != 40 {
            return Err(unsupported());
        }
        Ok(InklingLayout { windows })
    }
}
