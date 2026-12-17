#[derive(Debug, PartialEq, Eq)]
pub enum ConvError {
    InvalidWidth,
    ShapeMismatch,
}

/// Causal depthwise convolution of [time, channel] with [channel, 4]
/// coefficients ordered from oldest to current. Missing history is zero.
pub fn conv4(input: &[f32], weights: &[f32], width: usize, output: &mut [f32]) -> Result<(), ConvError> {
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
            sum += f64::from(input[i - age * width]) * f64::from(coeff[3 - age]);
        }
        *dst = sum as f32;
    }
    Ok(())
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
