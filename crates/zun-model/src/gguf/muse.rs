use super::{HashSet, Header, Read, invalid, io};

const PATTERN: &str = "muse-glimmer.attention.sliding_window_pattern";
const TOKENS: &str = "tokenizer.ggml.tokens";
const LAYERS: u64 = 52;
const WIDTH: u64 = 6656;
const FFN: u64 = 19968;
const VOCAB: u64 = 202048;
const INTS: &[(&str, u64)] = &[
    ("block_count", LAYERS),
    ("embedding_length", WIDTH),
    ("feed_forward_length", FFN),
    ("attention.head_count", 32),
    ("attention.head_count_kv", 2),
    ("attention.key_length", 128),
    ("attention.value_length", 128),
    ("attention.sliding_window", 2048),
    ("rope.dimension_count", 128),
    ("context_length", 1048576),
    ("vocab_size", VOCAB),
];
const FLOATS: &[(&str, f32)] = &[
    ("rope.freq_base", 500000.0),
    ("rope.freq_base_swa", 500000.0),
    ("attention.layer_norm_rms_epsilon", 1e-5),
    ("final_logit_softcapping", 20.0),
    ("logit_scale", 0.19611613),
];

pub(super) fn field(h: &mut Header<impl io::BufRead>, key: &str, kind: u32) -> io::Result<()> {
    if key == PATTERN {
        if kind != 9 || h.word()? != 7 || h.long()? != LAYERS {
            return Err(invalid("invalid Muse attention pattern type or length"));
        }
        let mut pattern = [0; LAYERS as usize];
        h.0.read_exact(&mut pattern)?;
        if !pattern.as_chunks::<4>().0.iter().all(|p| *p == [1, 1, 1, 0]) {
            return Err(invalid("invalid Muse attention pattern"));
        }
        return Ok(());
    }
    if key == TOKENS {
        if kind != 9 || h.word()? != 8 || h.long()? != VOCAB {
            return Err(invalid("invalid Muse token table"));
        }
        for _ in 0..VOCAB {
            h.field(8)?;
        }
        return Ok(());
    }
    if let Some(name) = key.strip_prefix("muse-glimmer.") {
        if let Some((_, value)) = INTS.iter().find(|(k, _)| *k == name) {
            if kind != 4 || u64::from(h.word()?) != *value {
                return Err(invalid("invalid Muse integer parameter"));
            }
            return Ok(());
        }
        if let Some((_, value)) = FLOATS.iter().find(|(k, _)| *k == name) {
            if kind != 6 || h.word()? != value.to_bits() {
                return Err(invalid("invalid Muse float parameter"));
            }
            return Ok(());
        }
    }
    h.field(kind)
}

pub(super) fn metadata(arch: &str, keys: &HashSet<String>, count: u64) -> io::Result<()> {
    if arch != "muse-glimmer" || count != 3 + 14 * LAYERS {
        return Err(invalid("expected Muse Glimmer 1.5 30B text tensors"));
    }
    let mut names = INTS.iter().map(|x| x.0).chain(FLOATS.iter().map(|x| x.0));
    if !keys.contains(PATTERN)
        || !keys.contains(TOKENS)
        || !names.all(|k| keys.contains(&format!("muse-glimmer.{k}")))
    {
        return Err(invalid("missing Muse metadata"));
    }
    Ok(())
}

// Exact count + unique names + canonical layer indices guarantee completeness.
pub(super) fn tensor(key: &str, rank: u32, width: u64, rows: u64, kind: u32) -> io::Result<()> {
    let matrix = |w, r| (2, w, r, 12);
    let vector = |w| (1, w, 1, 0);
    let expected = match key {
        "token_embd.weight" | "output.weight" => matrix(WIDTH, VOCAB),
        "output_norm.weight" => vector(WIDTH),
        _ => {
            let (index, name) = key
                .strip_prefix("blk.")
                .and_then(|s| s.split_once('.'))
                .ok_or_else(|| invalid("unknown Muse tensor"))?;
            if !index
                .parse::<u64>()
                .is_ok_and(|i| i < LAYERS && i.to_string() == index)
            {
                return Err(invalid("invalid Muse block index"));
            }
            match name {
                "attn_q.weight" | "attn_gate.weight" => matrix(WIDTH, 4096),
                "attn_k.weight" | "attn_v.weight" => matrix(WIDTH, 256),
                "attn_output.weight" => matrix(4096, WIDTH),
                "ffn_gate.weight" | "ffn_up.weight" => matrix(WIDTH, FFN),
                "ffn_down.weight" => matrix(FFN, WIDTH),
                "attn_norm.weight"
                | "ffn_norm.weight"
                | "post_attention_norm.weight"
                | "post_ffw_norm.weight" => vector(WIDTH),
                "attn_q_norm.weight" | "attn_k_norm.weight" => vector(128),
                _ => return Err(invalid("unknown Muse block tensor")),
            }
        }
    };
    if expected != (rank, width, rows, kind) {
        return Err(invalid("invalid Muse tensor shape or type"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reject_aliases_transposes_and_flattened_vectors() {
        for i in 0..52 {
            let key = format!("blk.{i}.attn_q_norm.weight");
            tensor(&key, 1, 128, 1, 0).unwrap();
            assert!(tensor(&key, 2, 128, 1, 0).is_err());
            assert!(tensor(&format!("blk.0{i}.attn_q_norm.weight"), 1, 128, 1, 0).is_err());
        }
        for key in [
            "blk.52.attn_q.weight",
            "blk.+1.attn_q.weight",
            "blk.3.extra.weight",
        ] {
            assert!(tensor(key, 2, 6656, 4096, 12).is_err());
        }
        assert!(tensor("blk.51.ffn_down.weight", 2, 6656, 19968, 12).is_err());
        assert!(tensor("output.weight", 2, 6656, 202048, 0).is_err());
        assert!(tensor("output_norm.weight", 2, 6656, 1, 0).is_err());
    }

    #[test]
    fn reject_wrong_window_order_and_scalar_types() {
        let check = |bytes: &[u8], key, kind| field(&mut Header(bytes.take(1024)), key, kind);
        let mut bytes = 7u32.to_le_bytes().to_vec();
        bytes.extend(52u64.to_le_bytes());
        bytes.extend([1, 1, 1, 0].repeat(13));
        check(&bytes, PATTERN, 9).unwrap();
        bytes.swap(62, 63);
        assert!(check(&bytes, PATTERN, 9).is_err());
        assert!(check(&bytes, PATTERN, 7).is_err());
        assert!(check(&52u32.to_le_bytes(), "muse-glimmer.block_count", 6).is_err());
        assert!(check(&51u32.to_le_bytes(), "muse-glimmer.block_count", 4).is_err());
        assert!(check(&f32::NAN.to_le_bytes(), "muse-glimmer.logit_scale", 6).is_err());
    }
}
