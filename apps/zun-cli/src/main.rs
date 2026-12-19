mod chat;
use std::{env, io, process::ExitCode};

use serde_json::{Value, json};
use zun_core::memory::Estimate;
use zun_model::Model;
use zun_system::Paths;

const USAGE: &str = "zun --version | paths | ls | inspect <folder> [--with-plan] | plan <folder> [--available-bytes N] | schedule <folder> | tokenize <folder> [--chat] <text> | chat <folder> [--check] [--interactive] [--stream] [--thinking] [--stable-swap] [--system-stdin] [--paired|--paired-int8] [--profile|--profile-overlap] [--lora PERCENT] [--max-tokens N] [question]";

fn estimate(model: &Model) -> io::Result<Estimate> {
    let layout = model.inkling_layout()?;
    Estimate::inkling_4k(&layout, model.weights.file_bytes)
        .ok_or_else(|| io::Error::other("memory estimate overflow"))
}

fn run(args: &[String]) -> io::Result<Value> {
    let paths = Paths::current()?;
    let usage = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    match args {
        [cmd, folder, options @ ..] if cmd == "chat" => chat::run(&paths.models, folder, options),
        [cmd] if cmd == "paths" => Ok(serde_json::to_value(paths)?),
        [cmd] if cmd == "ls" => Ok(json!(zun_model::list(&paths.models)?)),
        [cmd, folder, flag, text] if cmd == "tokenize" && flag == "--chat" => {
            let model = Model::inspect(&paths.models, folder)?;
            let chat = zun_model::InklingChat::open(&paths.models.join(folder), &model)?;
            let ids = chat.prompt(&[], text);
            Ok(json!({"count":ids.len(),"ids":ids,"eos":zun_model::InklingChat::EOS}))
        }
        [cmd, folder, text] if cmd == "tokenize" => {
            Model::inspect(&paths.models, folder)?.inkling_order()?;
            let encoder = zun_model::InklingEncoder::open(&paths.models.join(folder))?;
            let ids = encoder.encode(text);
            Ok(json!({"count":ids.len(),"ids":ids}))
        }
        [cmd, folder] if cmd == "schedule" => {
            let model = Model::inspect(&paths.models, folder)?;
            let order = model.inkling_order()?;
            let schedule = zun_core::inkling::schedule::Schedule::new(&order, 4096)
                .map_err(|_| io::Error::other("invalid schedule"))?;
            Ok(serde_json::to_value(schedule)?)
        }
        [cmd, folder, options @ ..] if cmd == "inspect" => {
            let with_plan = match options {
                [] => false,
                [flag] if flag == "--with-plan" => true,
                _ => return Err(usage()),
            };
            let model = Model::inspect(&paths.models, folder)?;
            let mut result = json!({"name": folder, "weights": model.weights});
            if with_plan {
                result["estimate"] = match estimate(&model) {
                    Ok(plan) => serde_json::to_value(plan)?,
                    Err(e) if e.kind() == io::ErrorKind::InvalidData => Value::Null,
                    Err(e) => return Err(e),
                };
            }
            Ok(result)
        }
        [cmd, folder, options @ ..] if cmd == "plan" => {
            let available = match options {
                [] => None,
                [key, n] if key == "--available-bytes" => Some(n.parse::<u64>().map_err(|_| usage())?),
                _ => return Err(usage()),
            };
            let model = Model::inspect(&paths.models, folder)?;
            let plan = estimate(&model)?;
            let margin = available.map(|n| plan.margin(n));
            Ok(json!({"name": folder, "estimate": plan, "margin_bytes": margin}))
        }
        _ => Err(usage()),
    }
}

fn main() -> ExitCode {
    let args: Vec<_> = env::args().skip(1).collect();
    if matches!(args.as_slice(), [flag] if flag == "--version" || flag == "-V") {
        println!("zun {}", env!("CARGO_PKG_VERSION"));
        return ExitCode::SUCCESS;
    }
    if args.is_empty() || matches!(args.as_slice(), [flag] if flag == "--help" || flag == "-h") {
        println!("{USAGE}");
        return ExitCode::SUCCESS;
    }
    match run(&args) {
        Ok(Value::Null) => ExitCode::SUCCESS,
        Ok(value) => {
            println!("{value}");
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("{}", json!({"error": e.to_string()}));
            ExitCode::FAILURE
        }
    }
}
