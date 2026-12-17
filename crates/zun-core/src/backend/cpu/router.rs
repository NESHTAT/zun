use super::hadamard32;

#[derive(Debug, PartialEq, Eq)]
pub enum RouterError {
    Shape,
    InvalidSigns,
    NonFinite,
}

#[derive(Debug)]
pub struct Route {
    pub expert: usize,
    pub weight: f32,
}

/// Inkling Mini BF16 router. Bias changes the ranking, never the mixture.
pub fn route_inkling(
    input: &[f32],
    weights: &[u16],
    bias: &[f32],
    signs: Option<&[i32]>,
) -> Result<[Route; 8], RouterError> {
    if input.len() != 2304 || weights.len() != 128 * 2304 || bias.len() != 128 {
        return Err(RouterError::Shape);
    }
    let mut rotated = [0.; 2304];
    let x = if let Some(d) = signs {
        hadamard32(input, d, &mut rotated).map_err(|_| RouterError::InvalidSigns)?;
        &rotated[..]
    } else {
        input
    };
    let mut scores = [0f64; 128];
    let mut rank = [0f32; 128];
    for (i, row) in weights.as_chunks::<2304>().0.iter().enumerate() {
        let logit = row
            .iter()
            .zip(x)
            .map(|(&w, &v)| f64::from(f32::from_bits(u32::from(w) << 16)) * f64::from(v))
            .sum::<f64>();
        if !logit.is_finite() || !bias[i].is_finite() {
            return Err(RouterError::NonFinite);
        }
        scores[i] = 1. / (1. + (-logit).exp());
        rank[i] = scores[i] as f32 + bias[i];
    }
    let mut ids: [usize; 128] = std::array::from_fn(|i| i);
    ids.sort_unstable_by(|&a, &b| rank[b].total_cmp(&rank[a]).then(a.cmp(&b)));
    let denom = ids[..8].iter().map(|&i| scores[i]).sum::<f64>() + 1e-6;
    Ok(std::array::from_fn(|i| Route {
        expert: ids[i],
        weight: (8. * scores[ids[i]] / denom) as f32,
    }))
}

#[test]
fn gating_bias_selects_without_reweighting() {
    let mut bias = [0.; 128];
    bias[127] = 1.;
    let weights = vec![0; 128 * 2304];
    let routes = route_inkling(&[1.; 2304], &weights, &bias, None).unwrap();
    assert_eq!(routes.each_ref().map(|r| r.expert), [127, 0, 1, 2, 3, 4, 5, 6]);
    assert!(routes.iter().all(|r| r.weight == (4. / 4.000001_f64) as f32));
    bias[127] = f32::NAN;
    assert!(matches!(
        route_inkling(&[1.; 2304], &weights, &bias, None),
        Err(RouterError::NonFinite)
    ));
}
