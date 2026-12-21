use serde_json::{Value, json};
use std::io;
use zun_core::memory::Estimate;
use zun_core::qwen4::ple::{CACHE_BYTES, Table};
use zun_core::qwen4::sparse::{KvFormat, PAGE_TOKENS};
use zun_core::qwen38;
use zun_model::Sharded;

/// Separate from launch planning: no worker may use this hypothetical budget to start.
pub fn report(model: &Sharded, context: u32, used: u32) -> io::Result<Value> {
    let plan =
        |n| Estimate::sharded(model, n).ok_or_else(|| io::Error::other("unsupported model or context"));
    let limit = plan(context)?;
    let active = plan(used)?;
    let vision = model.prefix_bytes("vision_tower.");
    let mut result = json!({
        "scenario_only": true, "maximum": limit, "active": active,
        "vision_bytes": vision,
        "unfilled_context_bytes": limit.total_bytes - active.total_bytes,
    });
    if qwen38::Embedding::open(model).is_ok() {
        let scratch = qwen38::ROW_BYTES as u64 + 5120 * 4;
        let saved = qwen38::TABLE_BYTES - scratch;
        result["input_row_offload"] = json!({
            "table_bytes":qwen38::TABLE_BYTES, "packed_row_bytes":qwen38::ROW_BYTES,
            "scratch_bytes":scratch, "maximum_bytes":limit.total_bytes - saved,
            "active_bytes":active.total_bytes - saved,
        });
        if qwen38::Head::open(model).is_ok() {
            let buffers = scratch + qwen38::OUTPUT_SCRATCH as u64;
            let saved = 2 * qwen38::TABLE_BYTES - buffers;
            result["vocabulary_offload"] = json!({
                "output_rows_per_block":qwen38::BATCH, "scratch_bytes":buffers,
                "logical_output_bytes_per_prediction":qwen38::TABLE_BYTES,
                "maximum_bytes":limit.total_bytes - saved,
                "active_bytes":active.total_bytes - saved,
            });
        }
    }
    if model.model_type.as_deref() == Some("qwen4_moe") {
        let table = Table::open(model)?;
        let rows = table.rows();
        let bytes = rows * 80;
        let projected = |total: u64| {
            total
                .checked_sub(bytes)?
                .checked_sub(vision)?
                .checked_add(CACHE_BYTES)
        };
        result["text_with_ple_offload"] = json!({
            "rows": rows, "table_bytes": bytes, "cache_bytes": CACHE_BYTES,
            "maximum_bytes": projected(limit.total_bytes),
            "active_bytes": projected(active.total_bytes),
        });
        let t = &model.config["text_config"];
        if t["num_hidden_layers"] == 40
            && t["num_key_value_heads"] == 2
            && t["head_dim"] == 256
            && t["layer_types"]
                .as_array()
                .is_some_and(|types| types.iter().filter(|kind| *kind == "full_attention").count() == 10)
        {
            let pages = |positions| {
                let fp32 = KvFormat::Fp32.graph_bytes(positions);
                let q8 = KvFormat::Q8.graph_bytes(positions);
                json!({
                    "positions":positions, "fp32_bytes":fp32,
                    "experimental_q8_bytes":q8, "saved_bytes":fp32-q8,
                })
            };
            result["cpu_kv_pages"] = json!({
                "page_tokens":PAGE_TOKENS, "payload_only":true,
                "active":pages(used), "maximum":pages(context),
            });
        }
    }
    Ok(result)
}
