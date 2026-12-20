//! Muse Glimmer 1.5 canonical fractional_q4, distinct from GGUF Q4_K.
const GROUP: usize = 256;
const WIDTH: usize = 6656;
const ROWS: u32 = 202_048;
const PARAM: usize = 2 * WIDTH / GROUP;

use crate::backend::cpu::finite_half;
use std::io;
use zun_model::Sharded;

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid Muse fractional_q4 embedding")
}

pub struct Embedding<'a> {
    model: &'a Sharded,
    keys: [String; 3],
}

impl<'a> Embedding<'a> {
    pub fn open(model: &'a Sharded) -> io::Result<Self> {
        let text = &model.config["text_config"];
        let keys =
            ["packed", "scale", "offset"].map(|s| format!("model.language_model.embed_tokens.weight_{s}"));
        if model.model_type.as_deref() != Some("muse_glimmer")
            || text["hidden_size"] != WIDTH
            || text["vocab_size"] != ROWS
            || model.shape(&keys[0], "U8")? != [u64::from(ROWS), (WIDTH / 2) as u64]
            || model.shape(&keys[1], "F16")? != [u64::from(ROWS), (WIDTH / GROUP) as u64]
            || model.shape(&keys[2], "F16")? != [u64::from(ROWS), (WIDTH / GROUP) as u64]
        {
            return Err(invalid());
        }
        Ok(Self { model, keys })
    }

    /// Three positional reads, 3432 bytes total. Return the trained INT4 model's BF16 bits.
    pub fn row(&self, id: u32) -> io::Result<[u16; WIDTH]> {
        if id >= ROWS {
            return Err(invalid());
        }
        let mut packed = [0; WIDTH / 2];
        let mut scales = [0; PARAM];
        let mut offsets = [0; PARAM];
        for (key, dst) in self
            .keys
            .iter()
            .zip([packed.as_mut_slice(), &mut scales, &mut offsets])
        {
            self.model
                .read_range(key, u64::from(id) * dst.len() as u64, dst)?;
        }
        decode(&packed, &scales, &offsets)
    }
}

fn decode(packed: &[u8; WIDTH / 2], scales: &[u8; PARAM], offsets: &[u8; PARAM]) -> io::Result<[u16; WIDTH]> {
    let mut row = [0; WIDTH];
    for (i, dst) in row.as_chunks_mut::<GROUP>().0.iter_mut().enumerate() {
        let param = |bytes: &[u8]| u16::from_le_bytes([bytes[i * 2], bytes[i * 2 + 1]]);
        *dst = unpack(
            &packed.as_chunks::<{ GROUP / 2 }>().0[i],
            param(scales),
            param(offsets),
        )
        .ok_or_else(invalid)?;
    }
    Ok(row)
}

fn rounded_bf16(value: f32) -> u16 {
    let bits = value.to_bits();
    ((bits + 0x7fff + ((bits >> 16) & 1)) >> 16) as u16
}

/// Reconstruct the reference BF16 bits for one group using FP16 parameters.
/// The additive offset is fractional and can be negative.
pub fn unpack(codes: &[u8; GROUP / 2], scale: u16, offset: u16) -> Option<[u16; GROUP]> {
    let scale = finite_half(scale)?;
    let offset = finite_half(offset)?;
    let levels: [u16; 16] = std::array::from_fn(|q| rounded_bf16((q as f32 + offset) * scale));
    let mut values = [0; GROUP];
    for (pair, &packed) in values.as_chunks_mut::<2>().0.iter_mut().zip(codes) {
        *pair = [levels[usize::from(packed & 15)], levels[usize::from(packed >> 4)]];
    }
    Some(values)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "set ZUN_MUSE_SAMPLE to a packed row and independently decoded BF16 reference"]
    fn local_embedding_row() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_MUSE_SAMPLE").unwrap());
        let read = |file| std::fs::read(dir.join(file)).unwrap();
        let actual = decode(
            &read("weight_packed").try_into().unwrap(),
            &read("weight_scale").try_into().unwrap(),
            &read("weight_offset").try_into().unwrap(),
        )
        .unwrap();
        let reference = read("decoded.bf16");
        assert_eq!(reference.len(), WIDTH * 2);
        for (i, pair) in reference.as_chunks::<2>().0.iter().enumerate() {
            assert_eq!(actual[i], u16::from_le_bytes(*pair), "channel {i}");
        }
    }

    #[test]
    fn fractional_offset_and_nibble_order() {
        let packed = std::array::from_fn(|i| (i % 8) as u8 * 0x22 + 0x10);
        let expected = [
            0xbe05, 0xbde1, 0xbdb8, 0xbd8f, 0xbd4d, 0xbcf5, 0xbc24, 0x3c24, 0x3cf5, 0x3d4d, 0x3d8f, 0x3db8,
            0x3de1, 0x3e05, 0x3e19, 0x3e2e,
        ];
        let actual = unpack(&packed, 0x251d, 0xc680).unwrap();
        for group in actual.as_chunks::<16>().0 {
            assert_eq!(group, &expected);
        }
        assert!(unpack(&packed, 0x7c00, 0).is_none());
        assert!(unpack(&packed, 1, 0xfe01).is_none());
        let tiny = unpack(&packed, 1, 0xb800).unwrap();
        assert_eq!([tiny[0], tiny[1], tiny[255]], [0xb300, 0x3300, 0x3568]);
    }

    #[test]
    fn ties_round_to_even() {
        assert_eq!(rounded_bf16(f32::from_bits(0x3f80_8000)), 0x3f80);
        assert_eq!(rounded_bf16(f32::from_bits(0xbf81_8000)), 0xbf82);
    }
}
