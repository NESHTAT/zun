use super::{checkpoint::Checkpoint, cpu, embedding, load_projection, router, sequence, sources, support};
use serde_json::{Value, json};
use zun_core::inkling::{
    residual_read,
    schedule::{Bodies, LoopPass, Row, Schedule, Visit},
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
        assert_eq!(messages.len(), if v.uses_messages { 2 } else { 0 });
        let layer = v.layer;
        let base = format!("decoder.transformer.layers.{layer}.mixer");
        let full = layer % 6 == 5;
        let sources = x.iter().collect::<Vec<_>>();
        let count = if full { 3 } else { 1 };
        let queries = if layer == 0 {
            vec![]
        } else {
            self.floats(&format!("{base}.connection.scaled_queries"), &[count, 2304])
        };
        let mut maps = Vec::new();
        let mut raw = Vec::new();
        let mut gates = Vec::new();
        for i in 0..count {
            let input = if layer == 0 {
                x[0]
            } else {
                residual_read(&sources, &queries.as_chunks::<2304>().0[i]).unwrap()
            };
            let (projection, rows) = [
                ("qkvg_projection", if full { 6552 } else { 8600 }),
                ("key_value_projections.0", 1056),
                ("key_value_projections.1", 1056),
            ][i];
            let matrix = load_projection(self.file, layer, projection, rows);
            let mut project = |slot| {
                let mut norm = [0.; 2304];
                let row = if v.uses_messages {
                    let (row, layout) = super::gate::blend(
                        self.file,
                        layer,
                        "mixer",
                        slot,
                        &input,
                        messages.try_into().unwrap(),
                    );
                    gates.push(layout);
                    row
                } else {
                    input
                };
                cpu::rms_norm(&row, 2304, None, 1e-6, &mut norm).unwrap();
                matrix.apply(&norm)
            };
            let mut output = project(i);
            if !full && v.uses_messages {
                // Independent baseline: select K and V from complete projections.
                output[6552..7576].copy_from_slice(&project(1)[6552..7576]);
                output[7576..].copy_from_slice(&project(2)[7576..]);
            }
            raw.push(output);
            maps.push(matrix.layout);
        }
        let (block, _, gated) = sequence(self.file, layer, &raw, 0, 1).pop().unwrap();
        let output = load_projection(self.file, layer, "out_projection", 2304);
        let (filter, update) = self.filter(&base, &output.apply(&gated));
        self.cases
            .push(json!({"width":2304,"block":block,"mapped":output.layout,
            "prefix":{"layer":layer,"queries":queries,"inputs":maps,"filter":filter,"gates":gates}}));
        Ok(update)
    }

    fn mlp(&mut self, v: &Visit, x: &[Row], messages: &[Row]) -> Result<Row, ()> {
        let base = format!("decoder.transformer.layers.{}.mlp", v.layer);
        let query = self.floats(&format!("{base}.connection.scaled_query"), &[2304]);
        let scale = (v.layer < 20).then(|| self.floats(&format!("{base}.pre_norm.scales"), &[2304]));
        let sources = x.iter().collect::<Vec<_>>();
        let read = residual_read(&sources, query.as_slice().try_into().unwrap()).unwrap();
        let read = if v.uses_messages {
            let (row, layout) =
                super::gate::blend(self.file, v.layer, "mlp", 0, &read, messages.try_into().unwrap());
            self.cases[v.index]["prefix"]["mlpGate"] = layout;
            row
        } else {
            read
        };
        let mut norm = [0.; 2304];
        cpu::rms_norm(&read, 2304, scale.as_deref(), 1e-6, &mut norm).unwrap();
        let (routes, layout) = router::route(self.file, &format!("{base}.body"), &norm);
        let (experts, values) = router::mixture(self.file, &format!("{base}.body"), &norm, &routes);
        let (filter, update) = self.filter(&base, &values[8 * 2304..]);
        let case = &mut self.cases[v.index];
        case["router"] = layout;
        case["router"]["experts"] = experts;
        case["prefix"]["mlpFilter"] = json!(filter);
        case["prefix"]["query"] = json!(query);
        case["prefix"]["scale"] = json!(scale);
        let running = x.last().unwrap();
        self.expected
            .push((routes, std::array::from_fn(|i| running[i] + update[i])));
        Ok(update)
    }
}

#[test]
#[ignore = "set ZUN_INKLING_FILE to a trusted Inkling Mini model.safetensors"]
fn inkling_prefix() {
    check_visits(Stop::Prefix);
}

#[test]
#[ignore = "set ZUN_INKLING_FILE to a trusted Inkling Mini model.safetensors"]
fn inkling_first_pass() {
    check_visits(Stop::Pass(LoopPass::First));
}

#[test]
#[ignore = "requires Metal and ZUN_INKLING_FILE"]
fn inkling_repeated_passes() {
    check_visits(Stop::Pass(LoopPass::Third));
}

#[test]
#[ignore = "requires Metal and ZUN_INKLING_FILE"]
fn inkling_transformer() {
    check_visits(Stop::Output);
}

#[test]
#[ignore = "requires Metal and ZUN_INKLING_FILE"]
fn inkling_next_token() {
    check_visits(Stop::Token);
}

enum Stop {
    Prefix,
    Pass(LoopPass),
    Output,
    Token,
}

fn check_visits(stop: Stop) {
    let file = Checkpoint::open("ZUN_INKLING_FILE").expect("set ZUN_INKLING_FILE for this test");
    let path = std::path::PathBuf::from(std::env::var_os("ZUN_INKLING_FILE").unwrap());
    assert_eq!(path.file_name().unwrap(), "model.safetensors");
    let dir = path.parent().unwrap();
    let decoder = matches!(stop, Stop::Token).then(|| {
        let decoder = zun_model::InklingDecoder::open(dir).unwrap();
        assert_eq!(decoder.bytes(32269).unwrap(), b"Hello");
        decoder
    });
    let model =
        zun_model::Model::inspect(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
    let order = model.inkling_order().unwrap();
    let schedule = Schedule::new(&order, 1).unwrap();
    let (layout, embedding) = embedding::rows(&file, &[32269]).remove(0);
    let mut prefix = Prefix {
        file: &file,
        cases: Vec::new(),
        expected: Vec::new(),
    };
    let input = embedding.as_slice().try_into().unwrap();
    let (result, count, ends) = match stop {
        Stop::Prefix => (schedule.prefix(input, &mut prefix), 6, vec![5]),
        Stop::Pass(pass) => {
            let n = 6 + 12 * pass as usize;
            (
                schedule.through_pass(input, &mut prefix, pass),
                n,
                vec![5, n - 7, n - 1],
            )
        }
        Stop::Output | Stop::Token => (schedule.forward(input, &mut prefix), 48, vec![5, 35, 41, 47]),
    };
    let result = result.unwrap();
    assert_eq!(result.len(), ends.len() + 1);
    assert_eq!(result[0].as_slice(), embedding);
    for (block, visit) in result[1..].iter().zip(ends) {
        assert_eq!(*block, prefix.expected[visit].1);
    }
    prefix.cases[0]["embedding"] = layout;
    let mut output = [0.; 2304];
    if count == 48 {
        let query = prefix.floats("decoder.transformer.residual_head.scaled_output_query", &[2304]);
        let read = residual_read(
            &result.iter().collect::<Vec<_>>(),
            query.as_slice().try_into().unwrap(),
        )
        .unwrap();
        cpu::rms_norm(&read, 2304, None, 1e-6, &mut output).unwrap();
        prefix.cases[47]["prefix"]["head"] = json!(query);
    }
    let mut source = sources();
    let scores = matches!(stop, Stop::Token).then(|| {
        let config: Value = serde_json::from_slice(&std::fs::read(dir.join("config.json")).unwrap()).unwrap();
        let embedding = &config["decoder_config"]["embedding_config"];
        assert_eq!(embedding["logit_soft_cap"], 30.0);
        assert!(embedding["logit_scale"].is_null());
        let (layout, scores) = super::vocabulary::reference(&file, &output);
        prefix.cases[47]["prefix"]["vocabulary"] = layout;
        source.push('\n');
        source.push_str(zun_metal::VOCABULARY);
        scores
    });
    let mut actual = support::run("inkling_prefix", &source, prefix.cases);
    if let Some(scores) = scores {
        super::vocabulary::check(&mut actual, scores, decoder.as_ref().unwrap());
    }
    if count == 48 {
        let gpu = actual.pop().unwrap();
        assert_eq!(gpu.len(), 2304);
        let mut peak = 0f32;
        for (a, b) in gpu.into_iter().zip(output) {
            let err = (a - b).abs();
            assert!(err <= 5e-5 + 1e-5 * b.abs(), "output: CPU {b} Metal {a}");
            peak = peak.max(err);
        }
        println!("normalized transformer output: 2304 values, maximum error {peak:e}");
    }
    assert_eq!(actual.len(), count);
    for (visit, (row, (routes, reference))) in actual.iter().zip(prefix.expected).enumerate() {
        let layer = order.layers()[visit];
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
        println!(
            "visit {visit}, layer {layer}: 8 matching experts, 2304 residual values, maximum error {peak:e}"
        );
    }
}
