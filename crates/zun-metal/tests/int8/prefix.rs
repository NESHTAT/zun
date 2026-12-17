use super::{checkpoint::Checkpoint, cpu, embedding, load_projection, router, sequence, sources, support};
use serde_json::{Value, json};
use zun_core::inkling::{
    residual_read,
    schedule::{Bodies, Row, Schedule, Visit},
};

struct Prefix<'a> {
    file: &'a Checkpoint,
    cases: Vec<Value>,
    expected: Vec<([cpu::Route; 8], Row)>,
}

impl Prefix<'_> {
    fn floats(&self, key: &str, shape: &[usize]) -> Vec<f32> {
        let (bytes, _) = self
            .file
            .read(key, "F32", shape, 0, shape.iter().product::<usize>() * 4);
        bytes
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&b| f32::from_le_bytes(b))
            .collect()
    }

    fn filter(&self, name: &str, x: &[f32]) -> (Vec<f32>, Row) {
        let filter = self.floats(&format!("{name}.output_conv.weights"), &[2304, 4]);
        let mut y = [0.; 2304];
        cpu::conv4(x, &filter, 2304, &mut y).unwrap();
        (filter, y)
    }
}

impl Bodies for Prefix<'_> {
    type Error = ();
    fn attention(&mut self, v: &Visit, x: &[Row], messages: &[Row]) -> Result<Row, ()> {
        assert!(messages.is_empty());
        let layer = v.layer;
        let base = format!("decoder.transformer.layers.{layer}.mixer");
        let full = layer == 5;
        let count = if full { 3 } else { 1 };
        let queries = if layer == 0 {
            vec![]
        } else {
            self.floats(&format!("{base}.connection.scaled_queries"), &[count, 2304])
        };
        let mut maps = Vec::new();
        let mut raw = Vec::new();
        for i in 0..count {
            let input = if layer == 0 {
                x[0]
            } else {
                residual_read(&[&x[0], &x[1]], &queries.as_chunks::<2304>().0[i]).unwrap()
            };
            let mut norm = [0.; 2304];
            cpu::rms_norm(&input, 2304, None, 1e-6, &mut norm).unwrap();
            let (projection, rows) = [
                ("qkvg_projection", if full { 6552 } else { 8600 }),
                ("key_value_projections.0", 1056),
                ("key_value_projections.1", 1056),
            ][i];
            let matrix = load_projection(self.file, layer, projection, rows);
            raw.push(matrix.apply(&norm));
            maps.push(matrix.layout);
        }
        let (block, _, gated) = sequence(self.file, layer, &raw, 0, 1).pop().unwrap();
        let output = load_projection(self.file, layer, "out_projection", 2304);
        let (filter, update) = self.filter(&base, &output.apply(&gated));
        self.cases
            .push(json!({"width":2304,"block":block,"mapped":output.layout,
            "prefix":{"layer":layer,"queries":queries,"inputs":maps,"filter":filter}}));
        Ok(update)
    }

    fn mlp(&mut self, v: &Visit, x: &[Row], messages: &[Row]) -> Result<Row, ()> {
        assert!(messages.is_empty());
        let base = format!("decoder.transformer.layers.{}.mlp", v.layer);
        let query = self.floats(&format!("{base}.connection.scaled_query"), &[2304]);
        let scale = self.floats(&format!("{base}.pre_norm.scales"), &[2304]);
        let read = residual_read(&[&x[0], &x[1]], query.as_slice().try_into().unwrap()).unwrap();
        let mut norm = [0.; 2304];
        cpu::rms_norm(&read, 2304, Some(&scale), 1e-6, &mut norm).unwrap();
        let (bytes, matrix) = self.file.read(
            &format!("{base}.body.router.weights.weights"),
            "BF16",
            &[128, 2304],
            0,
            128 * 2304 * 2,
        );
        let weights = bytes
            .as_chunks::<2>()
            .0
            .iter()
            .map(|&b| u16::from_le_bytes(b))
            .collect::<Vec<_>>();
        let (bytes, bias) = self
            .file
            .read(&format!("{base}.body.expert_bias"), "F32", &[128], 0, 512);
        let shifts = bytes
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&b| f32::from_le_bytes(b))
            .collect::<Vec<_>>();
        let routes = cpu::route_inkling(&norm, &weights, &shifts, None).unwrap();
        let (experts, values) = router::mixture(self.file, &format!("{base}.body"), &norm, &routes);
        let (filter, update) = self.filter(&base, &values[8 * 2304..]);
        let case = &mut self.cases[v.index];
        case["router"] = json!({"file":self.file.identity,"matrix":matrix,"bias":bias,"experts":experts});
        case["prefix"]["mlpFilter"] = json!(filter);
        case["prefix"]["query"] = json!(query);
        case["prefix"]["scale"] = json!(scale);
        self.expected
            .push((routes, std::array::from_fn(|i| x[1][i] + update[i])));
        Ok(update)
    }
}

#[test]
#[ignore = "set ZUN_INKLING_FILE to a trusted Inkling Mini model.safetensors"]
fn inkling_prefix() {
    let Some(file) = Checkpoint::open("ZUN_INKLING_FILE") else {
        return;
    };
    let path = std::path::PathBuf::from(std::env::var_os("ZUN_INKLING_FILE").unwrap());
    assert_eq!(path.file_name().unwrap(), "model.safetensors");
    let dir = path.parent().unwrap();
    let model =
        zun_model::Model::inspect(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
    let schedule = Schedule::new(&model.inkling_order().unwrap(), 1).unwrap();
    let (layout, embedding) = embedding::rows(&file, &[32269]).remove(0);
    let mut prefix = Prefix {
        file: &file,
        cases: Vec::new(),
        expected: Vec::new(),
    };
    let result = schedule
        .prefix(embedding.as_slice().try_into().unwrap(), &mut prefix)
        .unwrap();
    assert_eq!(result.len(), 2);
    assert_eq!(result[0].as_slice(), embedding);
    assert_eq!(result[1], prefix.expected[5].1);
    prefix.cases[0]["embedding"] = layout;
    let actual = support::run("inkling_prefix", &sources(), prefix.cases);
    assert_eq!(actual.len(), 6);
    for (layer, (row, (routes, reference))) in actual.iter().zip(prefix.expected).enumerate() {
        assert_eq!(row.len(), 2320);
        let mut peak = 0f32;
        for (i, r) in routes.iter().enumerate() {
            assert_eq!(row[i], r.expert as f32, "layer {layer}, rank {i}");
            assert!((row[i + 8] - r.weight).abs() < 1e-5, "layer {layer}, weight {i}");
        }
        for (&gpu, cpu) in row[16..].iter().zip(reference) {
            let err = (gpu - cpu).abs();
            assert!(
                err <= 5e-5 + 1e-5 * cpu.abs(),
                "layer {layer}: CPU {cpu} Metal {gpu}"
            );
            peak = peak.max(err);
        }
        println!("layer {layer}: 8 matching experts, 2304 residual values, maximum error {peak:e}");
    }
}
