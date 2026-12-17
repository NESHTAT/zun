//! Reference operations on contiguous row-major tensors.
pub mod cpu;

#[derive(Debug, PartialEq, Eq)]
pub enum NormError {
    InvalidWidth,
    InvalidEpsilon,
    ShapeMismatch,
}

#[derive(Debug, PartialEq, Eq)]
pub enum GemvError {
    EmptyVector,
    ShapeMismatch,
}
