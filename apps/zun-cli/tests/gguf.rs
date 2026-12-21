use std::fs;
use tempfile::tempdir;
use zun_model::GgufQ4K;

fn fixture(second: &str, offset: u64) -> Vec<u8> {
    fn string(out: &mut Vec<u8>, value: &str) {
        out.extend((value.len() as u64).to_le_bytes());
        out.extend(value.as_bytes());
    }
    let mut b = b"GGUF".to_vec();
    b.extend(3u32.to_le_bytes());
    b.extend(2u64.to_le_bytes());
    b.extend(1u64.to_le_bytes());
    string(&mut b, "general.architecture");
    b.extend(8u32.to_le_bytes());
    string(&mut b, "test");
    for (name, start) in [("a", 0), (second, offset)] {
        string(&mut b, name);
        b.extend(2u32.to_le_bytes());
        b.extend(256u64.to_le_bytes());
        b.extend(2u64.to_le_bytes());
        b.extend(12u32.to_le_bytes());
        b.extend(start.to_le_bytes());
    }
    b.resize(b.len().next_multiple_of(32), 0);
    for i in 1..=4 {
        b.extend([i; 144]);
    }
    b
}

#[test]
fn positional_rows_reject_overlap_gaps_overflow_duplicates_and_truncation() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("model.gguf");
    let valid = fixture("b", 288);
    fs::write(&path, &valid).unwrap();
    let model = GgufQ4K::open(&path).unwrap();
    assert!(GgufQ4K::open_muse(&path).is_err());
    let mut row = [0; 144];
    model.read_row("b", 1, &mut row).unwrap();
    assert_eq!(row, [4; 144]);
    model.read_row("a", 0, &mut row).unwrap();
    assert_eq!(row, [1; 144]);
    for data in [
        fixture("a", 288),
        fixture("b", 256),
        fixture("b", 320),
        fixture("b", u64::MAX),
        valid[..valid.len() - 1].to_vec(),
    ] {
        fs::write(&path, data).unwrap();
        assert!(GgufQ4K::open(&path).is_err());
    }
    assert!(model.read_row("b", 1, &mut row).is_err());
}
