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
