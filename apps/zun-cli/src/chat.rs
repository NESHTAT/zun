use serde_json::Value;
use std::{io, path::Path};

#[cfg(not(target_os = "macos"))]
pub fn run(_: &Path, _: &str, _: &[String]) -> io::Result<Value> {
    Err(io::Error::other("chat requires macOS and Metal"))
}

#[cfg(target_os = "macos")]
pub fn run(root: &Path, folder: &str, args: &[String]) -> io::Result<Value> {
    use serde_json::json;
    use std::io::{BufRead, IsTerminal, Read, Write};
    use std::process::{Command, Stdio};
    use zun_model::{InklingChat, Model};

    const LIMIT: usize = 12;
    let check = args.first().is_some_and(|s| s == "--check");
    let model = Model::inspect(root, folder)?;
    let dir = root.join(folder);
    let question = match &args[usize::from(check)..] {
        [] => {
            if io::stdin().is_terminal() {
                eprint!("Вы: ");
                io::stderr().flush()?;
            }
            let mut line = String::new();
            io::stdin().lock().take(4097).read_line(&mut line)?;
            line
        }
        [text] => text.clone(),
        _ => return Err(io::Error::other(super::USAGE)),
    };
    if question.len() > 4096 || question.trim().is_empty() {
        return Err(io::Error::other("expected a short nonempty question"));
    }
    let started = std::time::Instant::now();
    let chat = InklingChat::open(&dir, &model)?;
    let prompt = chat.prompt(&[], question.trim_end_matches(['\r', '\n']));
    if prompt.len() + LIMIT - 1 > 56 {
        return Err(io::Error::other(
            "chat prompt exceeds 45 tokens including role headers",
        ));
    }
    let mut request = model.inkling_execution_index()?;
    request["prompt"] = json!(prompt);
    request["limit"] = json!(LIMIT);
    request["check"] = json!(check);
    request["source"] = if check {
        json!("")
    } else {
        json!(zun_metal::inkling_kernels())
    };
    let mut child = Command::new("/usr/sbin/taskpolicy")
        .args([
            "-b",
            "/usr/bin/nice",
            "-n",
            "15",
            "/usr/bin/xcrun",
            "swift",
            "-e",
            zun_metal::CHAT_WORKER,
        ])
        .current_dir("/")
        .env("ZUN_INKLING_FILE", dir.join("model.safetensors"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let written = {
        let mut pipe = io::BufWriter::new(child.stdin.take().unwrap());
        serde_json::to_writer(&mut pipe, &request)
            .map_err(io::Error::from)
            .and_then(|_| pipe.flush())
    };
    let output = child.wait_with_output()?;
    if !output.status.success() {
        let reason = serde_json::from_slice::<Value>(&output.stdout).unwrap_or_default();
        return Err(io::Error::other(match reason["guard"].as_str() {
            Some("swap") => "chat stopped: swap is in use or unavailable",
            Some("pressure") => "chat stopped: memory pressure is elevated or unavailable",
            Some("temperature") => "chat stopped: temperature exceeded the limit",
            Some("cooldown") => "chat stopped: no five consecutive readings below 55 C within 60 seconds",
            Some("sensors") => "chat stopped: required temperature sensors unavailable",
            Some("memory") => "chat stopped: model exceeds the Metal working set budget",
            _ => "Metal worker failed",
        }));
    }
    written?;
    let result: Value = serde_json::from_slice(&output.stdout)?;
    if check {
        if result["visits"] != 48 || result["tensors"] != model.weights.tensors {
            return Err(io::Error::other("incomplete execution layout"));
        }
        return Ok(
            json!({"checked":true,"memory":result["memory"],"visits":48,"tensors":model.weights.tensors,
            "prompt_tokens":prompt.len(),"max_new_tokens":LIMIT}),
        );
    }
    let ids: Vec<u32> = serde_json::from_value(result["ids"].clone())?;
    if ids.len() > LIMIT || ids.last() != Some(&InklingChat::EOS) {
        return Err(io::Error::other("incomplete response: generation limit reached"));
    }
    let answer = chat.answer(&ids)?;
    let mut timing = result["timing_ms"].clone();
    timing["request"] = json!(started.elapsed().as_secs_f64() * 1000.0);
    Ok(json!({"answer":answer,"prompt_tokens":prompt.len(),"generated_tokens":ids.len(),"timing_ms":timing}))
}
