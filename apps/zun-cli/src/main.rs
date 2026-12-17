use std::{env, io, process::ExitCode};

use serde_json::{Value, json};
use zun_core::memory::Estimate;
use zun_model::Model;
use zun_system::Paths;

const USAGE: &str = "zun paths | ls | inspect <folder> | plan <folder> [--available-bytes N]";

fn run(args: &[String]) -> io::Result<Value> {
    let paths = Paths::current()?;
    let usage = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    match args {
        [cmd] if cmd == "paths" => Ok(serde_json::to_value(paths)?),
        [cmd] if cmd == "ls" => Ok(json!(zun_model::list(&paths.models)?)),
        [cmd, folder] if cmd == "inspect" => {
            let model = Model::inspect(&paths.models, folder)?;
            Ok(json!({"name": folder, "weights": model.weights}))
        }
        [cmd, folder, options @ ..] if cmd == "plan" => {
            let available = match options {
                [] => None,
                [key, n] if key == "--available-bytes" => Some(n.parse::<u64>().map_err(|_| usage())?),
                _ => return Err(usage()),
            };
            let model = Model::inspect(&paths.models, folder)?;
            let layout = model.inkling_layout()?;
            let plan = Estimate::inkling_4k(&layout, model.weights.file_bytes)
                .ok_or_else(|| io::Error::other("memory estimate overflow"))?;
            let margin = available.map(|n| plan.margin(n));
            Ok(json!({"name": folder, "estimate": plan, "margin_bytes": margin}))
        }
        _ => Err(usage()),
    }
}

fn main() -> ExitCode {
    let args: Vec<_> = env::args().skip(1).collect();
    if args.is_empty() || matches!(args.as_slice(), [flag] if flag == "--help" || flag == "-h") {
        println!("{USAGE}");
        return ExitCode::SUCCESS;
    }
    match run(&args) {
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
