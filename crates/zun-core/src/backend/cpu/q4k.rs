//! CPU reference for GGUF type 12. Each block contains eight groups of 32.
use super::finite_half;

#[derive(Debug, PartialEq, Eq)]
pub enum Q4KError {
    Shape,
    Scale,
}

pub fn q4k_block(block: &[u8; 144]) -> Result<[f32; 256], Q4KError> {
    let half = |i| finite_half(u16::from_le_bytes([block[i], block[i + 1]])).ok_or(Q4KError::Scale);
    let scale = half(0)?;
    let minimum = half(2)?;
    let params = &block[4..16];
    let mut out = [0.; 256];
    for (group, dst) in out.as_chunks_mut::<32>().0.iter_mut().enumerate() {
        // The last four groups borrow the high two bits of the first eight bytes.
        let (s, m) = if group < 4 {
            (params[group] & 63, params[group + 4] & 63)
        } else {
            let pair = params[group + 4];
            (
                (pair & 15) | ((params[group - 4] >> 6) << 4),
                (pair >> 4) | ((params[group] >> 6) << 4),
            )
        };
        let d = scale * f32::from(s);
        let bias = minimum * f32::from(m);
        let base = 16 + (group / 2) * 32;
        let shift = (group % 2) * 4;
        for (i, y) in dst.iter_mut().enumerate() {
            *y = d * f32::from((block[base + i] >> shift) & 15) - bias;
        }
    }
    Ok(out)
}

/// Row-major packed weights. Decode one block at a time and accumulate in f64.
pub fn q4k_gemv(matrix: &[u8], x: &[f32], out: &mut [f32]) -> Result<(), Q4KError> {
    let (chunks, rest) = x.as_chunks::<256>();
    let stride = chunks.len() * 144;
    if chunks.is_empty()
        || !rest.is_empty()
        || out.is_empty()
        || stride.checked_mul(out.len()) != Some(matrix.len())
    {
        return Err(Q4KError::Shape);
    }
    for (row, dst) in matrix.chunks_exact(stride).zip(out) {
        let mut sum = 0f64;
        for (packed, input) in row.as_chunks::<144>().0.iter().zip(chunks) {
            for (w, &v) in q4k_block(packed)?.into_iter().zip(input) {
                sum += f64::from(w) * f64::from(v);
            }
        }
        *dst = sum as f32;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn high_scale_bits_and_row_stride() {
        let mut block = [0u8; 144];
        block[..4].copy_from_slice(&[0, 0x3c, 0, 0x38]);
        block[4] = 0x82;
        block[8] = 0xc3;
        block[12] = 0x54;
        block[16] = 0x23;
        block[80] = 0x17;
        let values = q4k_block(&block).unwrap();
        assert_eq!(values[0], 4.5);
        assert_eq!(values[128], 225.5);
        let mut x = [0.; 512];
        x[0] = 1.;
        x[384] = -2.;
        let mut y = [0.; 2];
        let matrix = [block, [0; 144], [0; 144], block].concat();
        q4k_gemv(&matrix, &x, &mut y).unwrap();
        assert_eq!(y, [4.5, -451.]);
        assert_eq!(q4k_gemv(&matrix[1..], &x, &mut y), Err(Q4KError::Shape));
        block[3] = 0x7c;
        assert_eq!(q4k_block(&block), Err(Q4KError::Scale));
    }

    #[test]
    #[ignore = "ZUN_Q4K_SAMPLE: records of u32 width, packed row, reference f32 row (little endian)"]
    fn local_q4k_rows() {
        let data = std::fs::read(std::env::var_os("ZUN_Q4K_SAMPLE").unwrap()).unwrap();
        let mut bytes = data.as_slice();
        let mut count = 0;
        while !bytes.is_empty() {
            let width = u32::from_le_bytes(bytes[..4].try_into().unwrap()) as usize;
            assert!(width.is_multiple_of(256) && width > 0);
            let (packed, tail) = bytes[4..].split_at(width / 256 * 144);
            let (raw, next) = tail.split_at(width * 4);
            bytes = next;
            let expected: Vec<_> = raw
                .as_chunks::<4>()
                .0
                .iter()
                .map(|b| f32::from_le_bytes(*b))
                .collect();
            for (block, reference) in packed
                .as_chunks::<144>()
                .0
                .iter()
                .zip(expected.as_chunks::<256>().0)
            {
                assert_eq!(&q4k_block(block).unwrap(), reference);
            }
            let x: Vec<_> = (0..width).map(|i| (i % 37) as f32 / 32. - 0.5).collect();
            let mut dense = [0.];
            let mut actual = [0.];
            super::super::gemv(&expected, &x, &mut dense).unwrap();
            q4k_gemv(packed, &x, &mut actual).unwrap();
            assert_eq!(actual, dense);
            count += width;
        }
        assert!(count > 0);
        println!("Q4_K reference: {count} weights");
    }
}
