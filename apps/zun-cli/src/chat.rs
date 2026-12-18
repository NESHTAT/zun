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
    let limit = if interactive { 8 } else { 12 };
    let model = Model::inspect(root, folder)?;
    let dir = root.join(folder);
    let text = match &args[usize::from(interactive)..] {
        [] => question()?,
        [text] => text.clone(),
        _ => return Err(io::Error::other(super::USAGE)),
    };
    if text.len() > 4096 || text.trim().is_empty() {
        return Err(io::Error::other("expected a short nonempty question"));
    }
    let started = std::time::Instant::now();
    let chat = InklingChat::open(&dir, &model)?;
    let prompt = chat.prompt(&[], text.trim_end_matches(['\r', '\n']));
    let max_prompt = if interactive { 35 } else { 45 };
    if prompt.len() > max_prompt {
        return Err(io::Error::other(format!(
            "chat prompt exceeds {max_prompt} tokens including role headers"
        )));
    }
    let mut request = model.inkling_execution_index()?;
    request["prompt"] = json!(prompt);
    request["limit"] = json!(limit);
    request["interactive"] = json!(interactive);
    request["check"] = json!(check);
    request["source"] = if check {
        json!("")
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
        let first = receive(&mut output)?;
        let worker_ms = worker_started.elapsed().as_secs_f64() * 1000.0;
        let first = if check {
            if first["visits"] != 48 || first["tensors"] != model.weights.tensors {
                return Err(io::Error::other("incomplete execution layout"));
            }
            json!({"checked":true,"memory":first["memory"],"visits":48,"tensors":model.weights.tensors,
                   "prompt_tokens":prompt.len(),"max_new_tokens":limit,"worker_ms":worker_ms})
        } else {
            decode(&chat, first, limit, prompt.len(), started)?
        };
        if !interactive {
            return Ok(first);
        }
        writeln!(io::stdout(), "{first}")?;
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
        let available = (57 - prompt.len() - 2 * limit).min(24);
        if suffix.len() > available {
            return Err(io::Error::other(format!(
                "follow-up exceeds {} text tokens",
                available - 5
            )));
        }
        writeln!(pipe, "{}", json!(suffix))?;
        let second = receive(&mut output)?;
        if check {
            if second["follow_up_tokens"] != suffix.len() {
                return Err(io::Error::other("invalid follow-up layout"));
            }
            return Ok(json!({"checked":true,"follow_up_tokens":suffix.len(),"max_new_tokens":limit}));
        }
        decode(&chat, second, limit, suffix.len(), started)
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

#[cfg(target_os = "macos")]
fn receive(reader: &mut impl io::BufRead) -> io::Result<Value> {
    let mut line = String::new();
    if reader.read_line(&mut line)? == 0 {
        return Err(io::Error::other("Metal worker closed without a response"));
    }
    let result: Value = serde_json::from_str(&line)?;
    if !result["guard"].is_null() {
        return Err(io::Error::other(match result["guard"].as_str() {
            Some("swap") => "chat stopped: swap is in use or unavailable",
            Some("pressure") => "chat stopped: memory pressure is elevated or unavailable",
            Some("temperature") => "chat stopped: temperature exceeded the limit",
            Some("cooldown") => "chat stopped: no five consecutive readings below 55 C within 60 seconds",
            Some("sensors") => "chat stopped: required temperature sensors unavailable",
            Some("memory") => "chat stopped: model exceeds the Metal working set budget",
            _ => "Metal worker failed",
        }));
    }
    Ok(result)
}

#[cfg(target_os = "macos")]
fn decode(
    chat: &zun_model::InklingChat,
    result: Value,
    limit: usize,
    tokens: usize,
    started: std::time::Instant,
) -> io::Result<Value> {
    use serde_json::json;
    let ids: Vec<u32> = serde_json::from_value(result["ids"].clone())?;
    if ids.len() > limit || ids.last() != Some(&zun_model::InklingChat::EOS) {
        return Err(io::Error::other("incomplete response: generation limit reached"));
    }
    let answer = chat.answer(&ids)?;
    let mut timing = result["timing_ms"].clone();
    timing["request"] = json!(started.elapsed().as_secs_f64() * 1000.0);
    Ok(json!({"answer":answer,"prompt_tokens":tokens,"generated_tokens":ids.len(),"timing_ms":timing}))
}
