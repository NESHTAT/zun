#[derive(Debug, PartialEq, Eq)]
pub enum ConvError {
    InvalidWidth,
    ShapeMismatch,
}

/// Causal depthwise convolution of [time, channel] with [channel, 4]
/// coefficients ordered from oldest to current. Missing history is zero.
pub fn conv4(input: &[f32], weights: &[f32], width: usize, output: &mut [f32]) -> Result<(), ConvError> {
    apply(input, weights, width, None, output)
}

/// One additive four-tap filter per output token and group of 128 channels.
pub fn conv4_dynamic(
    input: &[f32],
    weights: &[f32],
    width: usize,
    taps: &[f32],
    output: &mut [f32],
) -> Result<(), ConvError> {
    if !width.is_multiple_of(128) {
        return Err(ConvError::InvalidWidth);
    }
    if taps.len() != input.len() / 32 {
        return Err(ConvError::ShapeMismatch);
    }
    apply(input, weights, width, Some(taps), output)
}

fn apply(
    input: &[f32],
    weights: &[f32],
    width: usize,
    taps: Option<&[f32]>,
    output: &mut [f32],
) -> Result<(), ConvError> {
    if width == 0 {
        return Err(ConvError::InvalidWidth);
    }
    if width.checked_mul(4) != Some(weights.len())
        || input.len() != output.len()
        || !input.len().is_multiple_of(width)
    {
        return Err(ConvError::ShapeMismatch);
    }
    for (i, dst) in output.iter_mut().enumerate() {
        let coeff = &weights[4 * (i % width)..][..4];
        let mut sum = 0.;
        for age in 0..=3.min(i / width) {
            let extra = taps.map_or(0., |t| t[(i / 128) * 4 + 3 - age]);
            sum += f64::from(input[i - age * width]) * (f64::from(coeff[3 - age]) + f64::from(extra));
        }
        *dst = sum as f32;
    }
    Ok(())
}

#[test]
fn current_token_selects_filter_for_past_inputs() {
    let mut x = [0.; 512];
    x[..256].fill(2.);
    let mut taps = [0.; 16];
    taps[10] = 3.;
    taps[14] = -1.;
    let mut y = [0.; 512];
    conv4_dynamic(&x, &[1.; 1024], 256, &taps, &mut y).unwrap();
    assert_eq!([y[0], y[256], y[383], y[384]], [2., 8., 8., 0.]);
    assert_eq!(
        conv4_dynamic(&x, &[1.; 1024], 256, &taps[..15], &mut y),
        Err(ConvError::ShapeMismatch)
    );
}

#[test]
fn causal_history_is_zero_padded_and_channel_local() {
    let mut y = [0.; 10];
    conv4(
        &[1., 0., 0., 2., 0., 0., 0., 0., 0., 0.],
        &[1., 2., 3., 4., -1., -2., -3., -4.],
        2,
        &mut y,
    )
    .unwrap();
    assert_eq!(y, [4., 0., 3., -8., 2., -6., 1., -4., 0., -2.]);
    assert_eq!(
        conv4(&[1.; 10], &[1.; 7], 2, &mut y),
        Err(ConvError::ShapeMismatch)
    );
}
