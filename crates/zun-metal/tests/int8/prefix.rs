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
    history: Vec<History>,
}

#[derive(Default)]
struct History {
    projections: Vec<Vec<f32>>,
    mixer: Vec<f32>,
    mlp: Vec<f32>,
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

    fn filter(&mut self, visit: usize, name: &str, x: &[f32], mixer: bool) -> (Vec<f32>, Row) {
        let filter = self.floats(&format!("{name}.output_conv.weights"), &[2304, 4]);
        let history = &mut self.history[visit];
        let input = if mixer {
            &mut history.mixer
        } else {
            &mut history.mlp
        };
        input.extend_from_slice(x);
        let mut y = vec![0.; input.len()];
        cpu::conv4(input, &filter, 2304, &mut y).unwrap();
        (filter, *y.last_chunk().unwrap())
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
        // Full attention expects projection-major order: Q0,Q1,K0,K1,V0,V1.
        let history = &mut self.history[v.index].projections;
        let steps = history.len() / count + 1;
        for (i, row) in raw.into_iter().enumerate() {
            history.insert((i + 1) * steps - 1, row);
        }
        let (block, _, gated) = sequence(self.file, layer, history, 0, steps).pop().unwrap();
        let output = load_projection(self.file, layer, "out_projection", 2304);
        let (filter, update) = self.filter(v.index, &base, &output.apply(&gated), true);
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
        let (filter, update) = self.filter(v.index, &base, &values[8 * 2304..], false);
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
    check_visits(Stop::Tokens(1));
}

#[test]
#[ignore = "requires Metal and ZUN_INKLING_FILE"]
fn inkling_cached_pair() {
    check_visits(Stop::Tokens(2));
}

#[test]
#[ignore = "requires Metal and ZUN_INKLING_FILE"]
fn inkling_continuation() {
    check_visits(Stop::Tokens(8));
}

#[test]
#[ignore = "requires Metal and ZUN_INKLING_FILE"]
fn inkling_prompt() {
    check_visits(Stop::Prompt("Столица Франции —", 4));
}

#[test]
#[ignore = "requires Metal and ZUN_INKLING_FILE"]
fn inkling_chat() {
    check_visits(Stop::Chat(None));
}

#[test]
#[ignore = "requires Metal and ZUN_INKLING_FILE"]
fn inkling_follow_up() {
    check_visits(Stop::Chat(Some("Add 1 to that. Only one digit.")));
}

enum Stop {
    Chat(Option<&'static str>),
    Prefix,
    Pass(LoopPass),
    Output,
    Tokens(usize),
    Prompt(&'static str, usize),
}

fn check_visits(stop: Stop) {
    let file = Checkpoint::open("ZUN_INKLING_FILE").expect("set ZUN_INKLING_FILE for this test");
    let path = std::path::PathBuf::from(std::env::var_os("ZUN_INKLING_FILE").unwrap());
    assert_eq!(path.file_name().unwrap(), "model.safetensors");
    let dir = path.parent().unwrap();
    let model =
        zun_model::Model::inspect(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
    let chat = matches!(stop, Stop::Chat(_)).then(|| zun_model::InklingChat::open(dir, &model).unwrap());
    let follow_up = match stop {
        Stop::Chat(Some(question)) => Some((question, chat.as_ref().unwrap().follow_up(question))),
        _ => None,
    };
    let (text, steps) = match stop {
        Stop::Chat(_) => ("Only one digit: 2+2?", 8),
        Stop::Prompt(text, n) => (text, n),
        Stop::Tokens(n) => ("Hello", n),
        _ => ("Hello", 1),
    };
    let prompt = if let Some(chat) = &chat {
        let ids = chat.prompt(&[], text);
        assert_eq!(
            ids,
            [
                200002, 200004, 34182, 279, 154554, 150628, 25, 220, 15, 200010, 200000, 200004, 74790,
                150011, 153297, 25, 220, 17, 10, 17, 30, 200010, 200001, 200004
            ]
        );
        ids
    } else if matches!(stop, Stop::Prompt(..)) {
        let ids = zun_model::InklingEncoder::open(dir).unwrap().encode(text);
        assert!(ids.len() > 1 && ids.len() + steps - 1 <= 12);
        println!("prompt {text:?}: {ids:?}");
        ids
    } else {
        vec![32269]
    };
    let raw_decoder = matches!(stop, Stop::Tokens(_) | Stop::Prompt(..)).then(|| {
        let decoder = zun_model::InklingDecoder::open(dir).unwrap();
        let bytes: Vec<_> = prompt
            .iter()
            .flat_map(|&id| decoder.bytes(id).unwrap())
            .copied()
            .collect();
        assert_eq!(bytes, text.as_bytes());
        decoder
    });
    let decoder = raw_decoder
        .as_ref()
        .or_else(|| chat.as_ref().map(|codec| codec.decoder()));
    let order = model.inkling_order().unwrap();
    let extra = follow_up.as_ref().map_or(0, |(_, ids)| ids.len() + steps);
    let schedule = Schedule::new(&order, steps + prompt.len() - 1 + extra).unwrap();
    let (layout, embedding) = embedding::rows(&file, &prompt[..1]).remove(0);
    let mut prefix = Prefix {
        file: &file,
        cases: Vec::new(),
        expected: Vec::new(),
        history: (0..48).map(|_| History::default()).collect(),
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
        Stop::Output | Stop::Tokens(_) | Stop::Prompt(..) | Stop::Chat(_) => {
            (schedule.forward(input, &mut prefix), 48, vec![5, 35, 41, 47])
        }
    };
    let result = result.unwrap();
    assert_eq!(result.len(), ends.len() + 1);
    assert_eq!(result[0].as_slice(), embedding);
    for (block, visit) in result[1..].iter().zip(ends) {
        assert_eq!(*block, prefix.expected[visit].1);
    }
    prefix.cases[0]["embedding"] = layout;
    let head = |prefix: &mut Prefix<'_>, result: &[Row]| {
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
        output
    };
    let output = head(&mut prefix, &result);
    let mut source = sources();
    let scores = decoder.is_some().then(|| {
        let config: Value = serde_json::from_slice(&std::fs::read(dir.join("config.json")).unwrap()).unwrap();
        let embedding = &config["decoder_config"]["embedding_config"];
        assert_eq!(embedding["logit_soft_cap"], 30.0);
        assert!(embedding["logit_scale"].is_null());
        let (layout, scores) = super::vocabulary::reference(&file, &output);
        prefix.cases[47]["prefix"]["vocabulary"] = layout;
        prefix.cases[47]["prefix"]["decodeSteps"] = json!(steps);
        prefix.cases[47]["prefix"]["prompt"] = json!(prompt);
        if chat.is_some() {
            prefix.cases[47]["prefix"]["chatEOS"] = json!(zun_model::InklingChat::EOS);
            if let Some((_, ids)) = &follow_up {
                prefix.cases[47]["prefix"]["followUp"] = json!(ids);
            }
        }
        source.push('\n');
        source.push_str(zun_metal::VOCABULARY);
        scores
    });
    let mut actual = support::run("inkling_prefix", &source, std::mem::take(&mut prefix.cases));
    let second = if let Some(chat) = &chat {
        let reply = follow_up.map(|(question, suffix)| {
            let positions = actual.pop().unwrap();
            let answer = actual.pop().unwrap();
            (question, suffix, positions, answer)
        });
        let decode = |ids: Vec<f32>| {
            assert!((1..=steps).contains(&ids.len()));
            let ids: Vec<_> = ids
                .into_iter()
                .map(|id| {
                    assert!(id.fract() == 0. && (0.0..200058.).contains(&id));
                    id as u32
                })
                .collect();
            assert_eq!(
                ids.last(),
                Some(&zun_model::InklingChat::EOS),
                "generation truncated"
            );
            let answer = chat.answer(&ids).unwrap();
            (ids, answer)
        };
        let (ids, answer) = decode(actual.pop().unwrap());
        println!(
            "question {text:?}, answer {answer:?}, {} prompt tokens, {} sampled",
            prompt.len(),
            ids.len()
        );
        assert_eq!(answer.trim(), "4");
        if let Some((question, suffix, positions, reply)) = reply {
            let (generated, result) = decode(reply);
            let mut cached = prompt.clone();
            cached.extend(ids);
            cached.extend(&suffix);
            assert_eq!(cached, chat.prompt(&[(text, &answer)], question));
            assert_eq!(positions, [(cached.len() + generated.len() - 1) as f32]);
            println!(
                "follow-up {question:?}, answer {result:?}, {} new prompt tokens, {} sampled, {} cached positions per visit",
                suffix.len(),
                generated.len(),
                positions[0]
            );
            assert_eq!(result.trim(), "5");
        }
        None
    } else if steps > 1 || prompt.len() > 1 {
        let decoder = decoder.unwrap();
        let ids = actual.pop().unwrap();
        assert!((1..=steps).contains(&ids.len()));
        let mut completion = text.as_bytes().to_vec();
        for (index, &id) in ids.iter().enumerate() {
            assert!(id.fract() == 0. && (0.0..200058.).contains(&id));
            if id >= 199998. {
                assert_eq!(index + 1, ids.len());
                break;
            }
            completion.extend_from_slice(decoder.bytes(id as u32).unwrap());
        }
        assert!(ids.len() == steps || *ids.last().unwrap() >= 199998.);
        println!(
            "Metal IDs {ids:?}, completion {:?}",
            String::from_utf8_lossy(&completion)
        );
        (prompt.len() == 1).then(|| {
            let rows = count + 3; // Residuals, head, vocabulary, selected ID.
            assert_eq!(actual.len(), 2 * rows);
            let second = actual.split_off(rows);
            assert_eq!(actual[rows - 1], [ids[0]]);
            assert_eq!(second[rows - 1], [ids[1]]);
            second
        })
    } else {
        None
    };
    let first = check_position(actual, &prefix.expected, &order, output, scores, decoder);
    if let Some(second) = second {
        prefix.expected.clear();
        let (_, row) = embedding::rows(&file, &[first.unwrap()]).remove(0);
        let result = schedule
            .forward(row.as_slice().try_into().unwrap(), &mut prefix)
            .unwrap();
        let output = head(&mut prefix, &result);
        let (_, scores) = super::vocabulary::reference(&file, &output);
        check_position(second, &prefix.expected, &order, output, Some(scores), decoder);
    }
}

fn check_position(
    mut actual: Vec<Vec<f32>>,
    expected: &[([cpu::Route; 8], Row)],
    order: &zun_model::InklingOrder,
    output: Row,
    scores: Option<Vec<f32>>,
    decoder: Option<&zun_model::InklingDecoder>,
) -> Option<u32> {
    let count = expected.len();
    let selected = scores.map(|scores| super::vocabulary::check(&mut actual, scores, decoder.unwrap()));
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
    let mut maximum = 0f32;
    for (visit, (row, (routes, reference))) in actual.iter().zip(expected).enumerate() {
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
        maximum = maximum.max(peak);
    }
    println!(
        "{count} visits, {} matching experts, maximum residual error {maximum:e}",
        count * 8
    );
    selected
}
