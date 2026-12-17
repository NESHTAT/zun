use serde::Serialize;
use zun_model::InklingLayout;

#[derive(Debug, Serialize)]
pub struct Estimate {
    pub context: u32,
    pub weights_bytes: u64,
    pub kv_bytes: u64,
    pub history_bytes: u64,
    pub reserve_bytes: u64,
    pub total_bytes: u64,
}

impl Estimate {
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
            context: CONTEXT,
            weights_bytes,
            kv_bytes,
            history_bytes,
            reserve_bytes,
            total_bytes,
        })
    }

    pub fn margin(&self, available_bytes: u64) -> i128 {
        i128::from(available_bytes) - i128::from(self.total_bytes)
    }
}
