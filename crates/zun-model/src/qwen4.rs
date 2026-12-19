use std::io;

use super::{Model, invalid};

/// Evidence for the fixed 35B-A3B text-state plan, not an execution permit.
pub struct Qwen4Layout {
    sparse: [usize; 10],
}

impl Qwen4Layout {
    pub fn sparse_layers(&self) -> &[usize; 10] {
        &self.sparse
    }
}

impl Model {
    pub fn qwen4_layout(&self) -> io::Result<Qwen4Layout> {
        let decoder = &self.config["decoder_config"];
        let t = &decoder["transformer_config"];
        let residual = &t["residual_config"];
        let unsupported = || invalid("unsupported Qwen4 35B-A3B hybrid layout");
        let layers = t["layer_configs"].as_array().ok_or_else(unsupported)?;
        if decoder["vocab_size"] != 248320
            || t["model_dim"] != 2048
            || !t["layer_order"].is_null()
            || residual["type"] != "GatedResidualConfig"
            || residual["stream_count"] != 4
            || layers.len() != 40
        {
            return Err(unsupported());
        }
        let mut sparse = [0; 10];
        for (i, layer) in layers.iter().enumerate() {
            let tensor = |suffix: &str, dtype: &str, shape: &[u64]| -> io::Result<()> {
                let name = format!("decoder.transformer.layers.{i}.{suffix}");
                match self.weights.index.get(&name) {
                    Some(value) if value.dtype == dtype && value.shape == shape => Ok(()),
                    _ => Err(invalid(
                        "missing or incompatible Qwen4 projection or state tensor",
                    )),
                }
            };
            let mlp = &layer["mlp"]["body_config"];
            if mlp["type"] != "MixtureOfExpertsConfig"
                || mlp["num_routed_experts"] != 256
                || mlp["num_active_routed_experts"] != 8
                || mlp["num_shared_experts"] != 1
                || mlp["expert_hidden_dim"] != 512
                || !layer["kv_source_layer_index"].is_null()
            {
                return Err(unsupported());
            }
            tensor("mlp.body.router.weights.quantized.weights", "BF16", &[256, 2048])?;
            for (bank, count) in [("routed", 256), ("shared", 1)] {
                let prefix = format!("mlp.body.{bank}_experts");
                tensor(
                    &format!("{prefix}.up_projection.weights.quantized.weights"),
                    "U8",
                    &[count, 1024, 1024],
                )?;
                tensor(
                    &format!("{prefix}.down_projection.weights.quantized.weights"),
                    "U8",
                    &[count, 2048, 256],
                )?;
            }
            let body = &layer["mixer"]["body_config"];
            if i % 4 == 3 {
                let a = &body["attention_config"];
                let index = &body["indexer_config"];
                if body["type"] != "SparseAttentionConfig"
                    || a["type"] != "AttentionConfig"
                    || a["num_heads"] != 16
                    || a["num_groups"] != 2
                    || a["head_dim"] != 256
                    || a["is_causal"] != true
                    || a["has_gate"] != true
                    || a["has_sinks"] != false
                    || a["normalize_values"] != false
                    || !a["scale"].is_null()
                    || !a["logit_soft_cap"].is_null()
                    || !a["log_scaling_config"].is_null()
                    || a["is_kv_sharing"] != false
                    || !a["sliding_window_size"].is_null()
                    || index["num_heads"] != 4
                    || index["head_dim"] != 128
                    || index["compression_ratio"] != 4
                    || index["token_budget"] != 2048
                {
                    return Err(unsupported());
                }
                tensor(
                    "mixer.body.attention.qkvg_projection.weights.quantized.weights",
                    "U8",
                    &[9856, 2048],
                )?;
                tensor(
                    "mixer.body.attention.out_projection.weights.quantized.weights",
                    "U8",
                    &[2048, 4096],
                )?;
                tensor("mixer.body.indexer.key_norm.scales", "F32", &[128])?;
                sparse[i / 4] = i;
            } else {
                if body["type"] != "DeltaNetConfig"
                    || body["num_heads"] != 32
                    || body["num_groups"] != 16
                    || body["head_dim"] != 128
                    || body["value_head_dim"] != 128
                    || body["kernel_size"] != 4
                    || body["conv_config"]["has_biases"] != false
                    || body["output_gate"]["type"] != "Sigmoid"
                    || body["norm_config"]["epsilon"] != 1e-6
                    || !body["norm_config"]["scale_offset"].is_null()
                {
                    return Err(unsupported());
                }
                tensor("mixer.body.conv.weights", "F32", &[8192, 4])?;
                tensor("mixer.body.a_log", "F32", &[32])?;
                tensor("mixer.body.dt_bias", "F32", &[32])?;
                tensor("mixer.body.norm.scales", "F32", &[128])?;
                tensor(
                    "mixer.body.in_proj.weights.quantized.weights",
                    "U8",
                    &[12352, 2048],
                )?;
                tensor(
                    "mixer.body.out_proj.weights.quantized.weights",
                    "U8",
                    &[2048, 4096],
                )?;
            }
        }
        Ok(Qwen4Layout { sparse })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR to a local model directory; reads only the config and index"]
    fn hybrid_layout_rejects_mismatched_metadata() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let mut model =
            Model::inspect(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        let layout = model.qwen4_layout().unwrap();
        assert_eq!(layout.sparse_layers(), &[3, 7, 11, 15, 19, 23, 27, 31, 35, 39]);
        let original = model.config.clone();
        for key in [
            "/0/mixer/body_config/kernel_size",
            "/1/mixer/body_config/output_gate/type",
            "/2/mixer/body_config/norm_config/epsilon",
            "/3/mixer/body_config/attention_config/num_groups",
            "/7/mixer/body_config/attention_config/scale",
            "/39/mixer/body_config/indexer_config/compression_ratio",
            "/38/mlp/body_config/num_active_routed_experts",
        ] {
            let layers = &mut model.config["decoder_config"]["transformer_config"]["layer_configs"];
            *layers.pointer_mut(key).unwrap() = 0.into();
            assert!(model.qwen4_layout().is_err());
            model.config.clone_from(&original);
        }
        let name = "decoder.transformer.layers.38.mixer.body.conv.weights";
        let mut tensor = model.weights.index.remove(name).unwrap();
        assert!(model.qwen4_layout().is_err());
        tensor.shape.reverse();
        model.weights.index.insert(name.to_owned(), tensor);
        assert!(model.qwen4_layout().is_err());
    }
}
