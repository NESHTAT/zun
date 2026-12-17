use std::io;

use super::{Model, invalid};

/// Number of cache slots for each invocation, not each physical layer.
pub struct InklingLayout {
    pub windows: [Option<u32>; 48],
}

impl Model {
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
