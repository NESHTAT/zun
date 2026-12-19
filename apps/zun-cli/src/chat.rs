use serde_json::Value;
use std::{io, path::Path};

#[cfg(not(target_os = "macos"))]
pub fn run(_: &Path, _: &str, _: &[String]) -> io::Result<Value> {
    Err(io::Error::other("chat requires macOS and Metal"))
}

#[cfg(target_os = "macos")]
fn question() -> io::Result<String> {
    use std::io::{BufRead, IsTerminal, Read, Write};
    if io::stdin().is_terminal() {
        eprint!("Вы: ");
        io::stderr().flush()?;
    }
    let mut line = String::new();
    io::stdin().lock().take(4097).read_line(&mut line)?;
    if line.len() > 4096 {
        return Err(io::Error::other("question exceeds 4096 bytes"));
    }
    Ok(line.trim_end_matches(['\r', '\n']).to_owned())
}

#[cfg(target_os = "macos")]
pub fn run(root: &Path, folder: &str, args: &[String]) -> io::Result<Value> {
    use serde_json::json;
    use std::io::{BufReader, Write};
    use std::process::{Command, Stdio};
    use zun_model::{InklingChat, Model};

    let check = args.first().is_some_and(|s| s == "--check");
    let args = &args[usize::from(check)..];
    let interactive = args.first().is_some_and(|s| s == "--interactive");
    let args = &args[usize::from(interactive)..];
    let stream = args.first().is_some_and(|s| s == "--stream");
    let args = &args[usize::from(stream)..];
    let thinking = args.first().is_some_and(|s| s == "--thinking");
    let args = &args[usize::from(thinking)..];
    let stable_swap = args.first().is_some_and(|s| s == "--stable-swap");
    if check && stream || thinking && interactive {
        return Err(io::Error::other(super::USAGE));
    }
    let args = &args[usize::from(stable_swap)..];
    let system = args.first().is_some_and(|s| s == "--system-stdin");
    let args = &args[usize::from(system)..];
    let paired_int8 = args.first().is_some_and(|s| s == "--paired-int8");
    let paired = paired_int8 || args.first().is_some_and(|s| s == "--paired");
    let args = &args[usize::from(paired)..];
    let overlap = args.first().is_some_and(|s| s == "--profile-overlap");
    let profile = overlap || args.first().is_some_and(|s| s == "--profile");
    let args = &args[usize::from(profile)..];
    let (strength, args) = if args.first().is_some_and(|s| s == "--lora") {
        if folder != "Inkling-2-Mini-M" {
            return Err(io::Error::other("LoRA requires the original Inkling-2-Mini-M"));
        }
        let n = args
            .get(1)
            .and_then(|s| s.parse::<u8>().ok())
            .filter(|n| (1..=100).contains(n))
            .ok_or_else(|| io::Error::other("expected --lora 1 to 100"))?;
        (Some(n), &args[2..])
    } else {
        (None, args)
    };
    let (limit, args) = if args.first().is_some_and(|s| s == "--max-tokens") {
        let n = args
            .get(1)
            .and_then(|s| s.parse::<usize>().ok())
            .filter(|n| (3..=64).contains(n))
            .ok_or_else(|| io::Error::other("expected --max-tokens 3 to 64"))?;
        (n, &args[2..])
    } else {
        (
            if thinking {
                64
            } else if interactive {
                8
            } else {
                12
            },
            args,
        )
    };
    let model = Model::inspect(root, folder)?;
    let dir = root.join(folder);
    let instruction = if system { question()? } else { String::new() };
    let text = match args {
        [] => question()?,
        [text] => text.clone(),
        _ => return Err(io::Error::other(super::USAGE)),
    };
    if text.len() > 4096 || text.trim().is_empty() {
        return Err(io::Error::other("expected a short nonempty question"));
    }
    let started = std::time::Instant::now();
    let chat = InklingChat::open(&dir, &model)?;
    let question_text = text.trim_end_matches(['\r', '\n']);
    let prompt = chat.first_prompt(question_text, instruction.trim(), thinking)?;
    let max_prompt = 64;
    if prompt.len() > max_prompt {
        return Err(io::Error::other(format!(
            "chat prompt exceeds {max_prompt} tokens including role headers"
        )));
    }
    let mut request = model.inkling_execution_index()?;
    request["prompt"] = json!(prompt);
    request["limit"] = json!(limit);
    request["interactive"] = json!(interactive);
    request["paired"] = json!(paired);
    request["pairedInt8"] = json!(paired_int8);
    request["profile"] = json!(profile);
    request["overlap"] = json!(overlap);
    request["stream"] = json!(stream);
    request["stableSwap"] = json!(stable_swap);
    request["check"] = json!(check);
    if let Some(percent) = strength {
        request["adapter"] =
            json!({"scale":f32::from(percent)/100.0,"values":zun_model::inkling_lora(root)?});
    }
    request["source"] = if check {
        json!("")
    } else if strength.is_some() {
        json!(zun_metal::inkling_kernels() + "\n" + zun_metal::LORA)
    } else {
        json!(zun_metal::inkling_kernels())
    };
    let mut worker = Command::new("/usr/sbin/taskpolicy");
    worker.args(["-b", "/usr/bin/nice", "-n", "15"]);
    // Choose at build time. Never search the model folder or PATH for helpers.
    #[cfg(feature = "compiled-worker")]
    worker.arg(std::env::current_exe()?.with_file_name("zun-metal-worker"));
    #[cfg(not(feature = "compiled-worker"))]
    worker.args(["/usr/bin/xcrun", "swift", "-e", zun_metal::CHAT_WORKER]);
    let worker_started = std::time::Instant::now();
    let mut child = worker
        .current_dir("/")
        .env("ZUN_INKLING_FILE", dir.join("model.safetensors"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut pipe = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let exchange = (|| {
        let mut packet = serde_json::to_vec(&request)?;
        packet.push(b'\n');
        pipe.write_all(&packet)?;
        let turn = |output: &mut BufReader<std::process::ChildStdout>| {
            if !stream {
                return receive(output);
            }
            stream_turn(output, &mut io::stdout().lock(), limit, thinking, |id| {
                chat.decoder().bytes(id)
            })
        };
        let first = turn(&mut output)?;
        let worker_ms = worker_started.elapsed().as_secs_f64() * 1000.0;
        let first = if check {
            if first["visits"] != 48 || first["tensors"] != model.weights.tensors {
                return Err(io::Error::other("incomplete execution layout"));
            }
            let mut report = json!({"checked":true,"memory":first["memory"],"visits":48,"tensors":model.weights.tensors,
                   "prompt_tokens":prompt.len(),"max_new_tokens":limit,"positions":first["positions"],"worker_ms":worker_ms});
            if profile {
                if first["profile"] != true || (overlap && first["overlap"] != true) {
                    return Err(io::Error::other("worker lacks profiling support"));
                }
                report["profile"] = json!(true);
                report["overlap"] = json!(overlap);
            }
            if paired {
                if first["prefill_batches"] != prompt.len().div_ceil(2) {
                    return Err(io::Error::other("unexpected prefill schedule"));
                }
                report["prefill_batches"] = first["prefill_batches"].clone();
                if paired_int8 {
                    if first["paired_int8"] != true {
                        return Err(io::Error::other("worker lacks paired INT8 support"));
                    }
                    report["paired_int8"] = json!(true);
                }
            }
            if let Some(percent) = strength {
                let scale = first["lora"]
                    .as_f64()
                    .ok_or_else(|| io::Error::other("adapter not loaded"))?;
                if (scale * 100.0 - f64::from(percent)).abs() > 0.001 {
                    return Err(io::Error::other("incorrect adapter scale"));
                }
                report["lora_percent"] = json!(percent);
            }
            report
        } else {
            decode(&chat, first, limit, prompt.len(), started, thinking)?
        };
        if !interactive {
            return Ok(first);
        }
        let mut reply = first;
        for _ in 1..4 {
            writeln!(io::stdout(), "{reply}")?;
            io::stdout().flush()?;
            // The worker enforces its own idle deadline and checks sensors. Let
            // it end the session even when the terminal is blocked on a line.
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn(move || {
                let _ = tx.send(question());
            });
            let line = loop {
                match rx.recv_timeout(std::time::Duration::from_millis(200)) {
                    Ok(line) => break line?,
                    Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                        if let Some(status) = child.try_wait()? {
                            return if status.success() {
                                Ok(Value::Null)
                            } else {
                                receive(&mut output)
                            };
                        }
                    }
                    Err(_) => return Err(io::Error::other("stdin unavailable")),
                }
            };
            if line.trim().is_empty() || line.trim() == "/exit" {
                return Ok(Value::Null);
            }
            let started = std::time::Instant::now();
            let suffix = chat.follow_up(&line);
            let available = max_prompt;
            if suffix.len() > available {
                return Err(io::Error::other(format!(
                    "follow-up exceeds {} text tokens",
                    available - 5
                )));
            }
            writeln!(pipe, "{}", json!(suffix))?;
            let packet = turn(&mut output)?;
            reply = if check {
                if packet["follow_up_tokens"] != suffix.len() {
                    return Err(io::Error::other("invalid follow-up layout"));
                }
                json!({"checked":true,"follow_up_tokens":suffix.len(),"max_new_tokens":limit})
            } else {
                decode(&chat, packet, limit, suffix.len(), started, false)?
            };
        }
        Ok(reply)
    })();
    drop(pipe);
    if exchange.is_err() && child.try_wait()?.is_none() {
        let _ = child.kill();
    }
    let status = child.wait()?;
    let result = exchange?;
    if !status.success() {
        return Err(io::Error::other("Metal worker failed"));
    }
    Ok(result)
}

#[cfg(any(target_os = "macos", test))]
fn stream_turn<'a>(
    reader: &mut impl io::BufRead,
    writer: &mut impl io::Write,
    limit: usize,
    thinking: bool,
    bytes: impl Fn(u32) -> Option<&'a [u8]>,
) -> io::Result<Value> {
    let mut ids = Vec::new();
    let mut pending = Vec::new();
    let mut ended = false;
    loop {
        let packet = receive(reader)?;
        let Some(token) = packet.get("token") else {
            if !pending.is_empty() || packet["ids"] != serde_json::json!(ids) {
                return Err(io::Error::other("inconsistent token stream"));
            }
            return Ok(packet);
        };
        let id: u32 = serde_json::from_value(token.clone())?;
        if ids.len() >= limit || ids.last() == Some(&zun_model::InklingChat::EOS) {
            return Err(io::Error::other("unexpected extra token"));
        }
        ids.push(id);
        let reasoning = if thinking {
            let (_, answer) = zun_model::InklingChat::thinking_parts(&ids)?;
            if id >= 199998 {
                if !pending.is_empty() {
                    return Err(io::Error::other("split UTF-8 at channel boundary"));
                }
                continue;
            }
            answer.is_empty()
        } else {
            false
        };
        if id == 200010 || id == zun_model::InklingChat::EOS {
            ended = true;
            continue;
        }
        if ended || id >= 199998 {
            return Err(io::Error::other("expected plain text stream"));
        }
        pending.extend_from_slice(bytes(id).ok_or_else(|| io::Error::other("unknown token"))?);
        let text = match std::str::from_utf8(&pending) {
            Ok(text) => text,
            Err(e) if e.error_len().is_none() => std::str::from_utf8(&pending[..e.valid_up_to()]).unwrap(),
            Err(_) => return Err(io::Error::other("invalid UTF-8 stream")),
        };
        if !text.is_empty() {
            let key = if reasoning { "reasoning_delta" } else { "delta" };
            writeln!(writer, "{}", serde_json::json!({(key):text}))?;
            writer.flush()?;
            pending.drain(..text.len());
        }
    }
}

#[cfg(any(target_os = "macos", test))]
fn receive(reader: &mut impl io::BufRead) -> io::Result<Value> {
    let mut line = String::new();
    if reader.read_line(&mut line)? == 0 {
        return Err(io::Error::other("Metal worker closed without a response"));
    }
    let result: Value = serde_json::from_str(&line)?;
    if !result["guard"].is_null() {
        return Err(io::Error::other(match result["guard"].as_str() {
            Some("swap") => "chat stopped: swap is in use",
            Some("swapLimit") => "chat stopped: swap exceeds 512 MiB",
            Some("swapGrowth") => "chat stopped: swap increased",
            Some("swapSensor") => "chat stopped: swap sensor unavailable",
            Some("pressure") => "chat stopped: memory pressure is elevated or unavailable",
            Some("temperature") => "chat stopped: temperature exceeded the limit",
            Some("thermalTimeout") => "chat stopped: thermal holds reached 10 seconds",
            Some("cooldown") => "chat stopped: no five consecutive readings below 55 C within 60 seconds",
            Some("sensors") => "chat stopped: required temperature sensors unavailable",
            Some("memory") => "chat stopped: model exceeds the Metal working set budget",
            _ => "Metal worker failed",
        }));
    }
    Ok(result)
}

#[cfg(test)]
#[test]
fn streaming_preserves_utf8_and_hides_controls() {
    let mut input = &b"{\"token\":1}\n{\"token\":2}\n{\"token\":200010}\n{\"token\":200006}\n{\"ids\":[1,2,200010,200006]}\n"[..];
    let mut output = Vec::new();
    stream_turn(&mut input, &mut output, 4, false, |id| match id {
        1 => Some(b"A\xf0\x9f"),
        2 => Some(b"\xa6\x8a"),
        _ => None,
    })
    .unwrap();
    assert_eq!(
        String::from_utf8(output).unwrap(),
        "{\"delta\":\"A\"}\n{\"delta\":\"🦊\"}\n"
    );
    for bad in [
        "{\"token\":200008}\n",
        "{\"token\":1}\n{\"ids\":[2]}\n",
        "{\"guard\":\"swap\"}\n",
    ] {
        let mut buf = Vec::new();
        assert!(stream_turn(&mut bad.as_bytes(), &mut buf, 4, false, |_| Some(b"\xd0")).is_err());
        assert!(buf.is_empty());
    }
}

#[cfg(target_os = "macos")]
fn decode(
    chat: &zun_model::InklingChat,
    result: Value,
    limit: usize,
    tokens: usize,
    started: std::time::Instant,
    thinking: bool,
) -> io::Result<Value> {
    use serde_json::json;
    let ids: Vec<u32> = serde_json::from_value(result["ids"].clone())?;
    if ids.len() > limit || ids.last() != Some(&zun_model::InklingChat::EOS) {
        return Err(io::Error::other("incomplete response: generation limit reached"));
    }
    let (reasoning, answer) = if thinking {
        chat.thinking_answer(&ids)?
    } else {
        (String::new(), chat.answer(&ids)?)
    };
    let mut timing = result["timing_ms"].clone();
    timing["request"] = json!(started.elapsed().as_secs_f64() * 1000.0);
    let mut report = json!({"answer":answer,"prompt_tokens":tokens,"generated_tokens":ids.len(),
              "host_waits":result["host_waits"],"timing_ms":timing});
    if let Some(stats) = result.get("visit_scratch") {
        report["visit_scratch"] = stats.clone();
    }
    if let Some(thermal) = result.get("thermal") {
        report["thermal"] = thermal.clone();
    }
    if let Some(count) = result.get("paired_int8_dispatches") {
        report["paired_int8_dispatches"] = count.clone();
    }
    if let Some(profile) = result.get("profile") {
        report["profile"] = profile.clone();
        report["overlap"] = result["overlap"].clone();
    }
    if thinking {
        report["reasoning_content"] = json!(reasoning);
    }
    Ok(report)
}

#[test]
fn thinking_stream_isolates_channels() {
    fn run(ids: &[u32], output: &mut Vec<u8>) -> io::Result<Value> {
        let mut input = String::new();
        for id in ids {
            input.push_str(&format!("{{\"token\":{id}}}\n"));
        }
        input.push_str(&serde_json::json!({"ids":ids}).to_string());
        stream_turn(&mut input.as_bytes(), output, 64, true, |id| match id {
            1 => Some(b"\xd0"),
            2 => Some(b"\x90"),
            3 => Some(b"4"),
            _ => None,
        })
    }
    let mut output = Vec::new();
    run(&[1, 2, 200010, 200001, 200004, 3, 200010, 200006], &mut output).unwrap();
    assert_eq!(
        String::from_utf8(output).unwrap(),
        "{\"reasoning_delta\":\"А\"}\n{\"delta\":\"4\"}\n"
    );
    for bad in [
        &[1, 200010, 200001, 200004, 2][..],
        &[200010, 200000, 200004, 3],
        &[200010, 200001, 200008, 3],
        &[200006],
    ] {
        let mut output = Vec::new();
        assert!(run(bad, &mut output).is_err());
        assert!(output.is_empty());
    }
}
