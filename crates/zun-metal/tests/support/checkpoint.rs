use serde_json::{Value, json};
use std::fs::File;
use std::io::Read;
use std::os::unix::fs::{FileExt, MetadataExt};

/// Bounded, read-only access for opt-in tests on trusted local fixtures.
pub struct Checkpoint {
    file: File,
    base: u64,
    payload: u64,
    pub index: Value,
    pub identity: Value,
}

impl Checkpoint {
    pub fn open(variable: &str) -> Option<Self> {
        let path = std::env::var_os(variable)?;
        assert!(std::fs::symlink_metadata(&path).unwrap().is_file());
        let mut file = File::open(path).unwrap();
        let mut prefix = [0; 8];
        file.read_exact(&mut prefix).unwrap();
        let len = usize::from_le_bytes(prefix);
        assert!((2..=8 << 20).contains(&len));
        let mut header = vec![0; len];
        file.read_exact(&mut header).unwrap();
        let index = serde_json::from_slice(&header).unwrap();
        let base = len as u64 + 8;
        let meta = file.metadata().unwrap();
        let identity = json!({"device":meta.dev(),"inode":meta.ino(),"length":meta.len()});
        Some(Self {
            file,
            base,
            payload: meta.len() - base,
            index,
            identity,
        })
    }

    pub fn read(
        &self,
        key: &str,
        dtype: &str,
        shape: &[usize],
        offset: usize,
        size: usize,
    ) -> (Vec<u8>, u64) {
        let t = &self.index[key];
        assert_eq!(t["dtype"], dtype);
        assert_eq!(t["shape"], json!(shape));
        let start = t["data_offsets"][0].as_u64().unwrap();
        let end = t["data_offsets"][1].as_u64().unwrap();
        let unit = match dtype {
            "F32" | "I32" | "U32" => 4usize,
            "BF16" => 2,
            "U8" | "F8_E4M3" => 1,
            _ => panic!("unexpected fixture dtype"),
        };
        let span = shape
            .iter()
            .try_fold(unit, |n, &axis| n.checked_mul(axis))
            .unwrap();
        assert!(end <= self.payload && end.checked_sub(start) == Some(span as u64));
        assert!(offset <= span && size <= span - offset);
        let mut data = vec![0; size];
        let position = self.base + start + offset as u64;
        self.file.read_exact_at(&mut data, position).unwrap();
        (data, position)
    }
}
