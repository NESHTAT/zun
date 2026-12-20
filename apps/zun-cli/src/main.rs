mod chat;
mod residency;
use std::{env, io, process::ExitCode};

use serde_json::{Value, json};
use zun_core::memory::Estimate;
use zun_model::{Model, Qwen4Effort, Sharded};
use zun_system::Paths;

const USAGE: &str = "zun --version | paths | ls | inspect <folder> [--with-plan] | plan <folder> [--context N] [--available-bytes N] | residency <folder> [--context N] [--used N] | schedule <folder> [--context N] | tokenize <folder> [--chat [--effort LEVEL]] <text> | complete <folder> --check [--chat [--effort LEVEL]] --max-tokens N | chat <folder> [--check] [--interactive] [--stream] [--thinking] [--stable-swap] [--system-stdin] [--paired|--paired-int8] [--profile|--profile-overlap] [--lora PERCENT] [--max-tokens N] [question]";

fn chat_mode(options: &[String]) -> io::Result<Option<Qwen4Effort>> {
    let bad = || {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected --chat [--effort off|low|high|xhigh]",
        )
    };
    match options {
        [] => Ok(None),
        [flag] if flag == "--chat" => Ok(Some(Qwen4Effort::Off)),
        [flag, key, value] if flag == "--chat" && key == "--effort" => Ok(Some(match value.as_str() {
            "off" => Qwen4Effort::Off,
            "low" => Qwen4Effort::Low,
            "high" => Qwen4Effort::High,
            "xhigh" => Qwen4Effort::XHigh,
            _ => return Err(bad()),
        })),
        _ => Err(bad()),
    }
}

fn planning_context(options: &[String]) -> io::Result<(u32, &[String])> {
    match options {
        [flag, n, rest @ ..] if flag == "--context" => {
            let context = n
                .parse::<u32>()
                .ok()
                .filter(|n| (1..=131072).contains(n))
                .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "expected context 1 to 131072"))?;
            Ok((context, rest))
        }
        _ => Ok((4096, options)),
    }
}

fn estimate(model: &Model, context: u32) -> io::Result<Estimate> {
    let weights = model.weights.file_bytes;
    let plan = if let Ok(layout) = model.inkling_layout() {
        if context != 4096 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Inkling planning requires context 4096",
            ));
        }
        Estimate::inkling_4k(&layout, weights)
    } else {
        Estimate::qwen4(&model.qwen4_layout()?, weights, context)
    };
    plan.ok_or_else(|| io::Error::other("memory estimate overflow"))
}

fn run(args: &[String]) -> io::Result<Value> {
    let paths = Paths::current()?;
    let usage = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    match args {
        [cmd, folder, flag, mode @ .., limit, n]
            if cmd == "complete" && flag == "--check" && limit == "--max-tokens" =>
        {
            use std::io::Read;
            let chat = chat_mode(mode)?;
            let budget = n.parse::<usize>().map_err(|_| usage())?;
            let mut text = String::new();
            io::stdin().lock().take(4097).read_to_string(&mut text)?;
            let request = zun_core::qwen4::generation::Request::prepare_mode(
                &paths.models,
                folder,
                &text,
                budget,
                chat,
            )?;
            let chunk = zun_core::qwen4::ple::PREFILL;
            let passes = request.prompt_tokens().div_ceil(chunk);
            Ok(
                json!({"mode":if chat.is_some() {"chat"} else {"text"},"effort":chat.map(Qwen4Effort::label),"checked":"headers_and_prompt","inference":false,
                "cpu_kv":{"format":"fp32","page_tokens":zun_core::qwen4::sparse::PAGE_TOKENS,
                "max_payload_bytes":request.max_kv_bytes(),
                "experimental_q8_max_payload_bytes":request.kv_payload_bound(zun_core::qwen4::sparse::KvFormat::Q8)},
                "prefill":{"chunk_tokens":chunk,"chunks":passes,"layer_loads":39*passes+1},
                "prompt_tokens":request.prompt_tokens(),"max_tokens":budget}),
            )
        }
        [cmd, folder, options @ ..] if cmd == "chat" => chat::run(&paths.models, folder, options),
        [cmd] if cmd == "paths" => Ok(serde_json::to_value(paths)?),
        [cmd] if cmd == "ls" => Ok(json!(zun_model::list(&paths.models)?)),
        [cmd, folder, options @ ..] if cmd == "residency" => {
            let (context, options) = planning_context(options)?;
            let used = match options {
                [] => context,
                [key, n] if key == "--used" => n
                    .parse::<u32>()
                    .ok()
                    .filter(|n| (1..=context).contains(n))
                    .ok_or_else(usage)?,
                _ => return Err(usage()),
            };
            residency::report(&Sharded::open(&paths.models, folder)?, context, used)
        }
        [cmd, folder, mode @ .., text] if cmd == "tokenize" && !mode.is_empty() => {
            let effort = chat_mode(mode)?.ok_or_else(usage)?;
            if Sharded::candidate(&paths.models, folder) {
                let codec = zun_model::Qwen4Codec::open(&paths.models, folder)?;
                let ids = codec.chat_prompt(None, &[], text, effort);
                return Ok(
                    json!({"count":ids.len(),"ids":ids,"eos":[248046,248044],"effort":effort.label()}),
                );
            }
            if mode.len() != 1 {
                return Err(usage());
            }
            let model = Model::inspect(&paths.models, folder)?;
            let chat = zun_model::InklingChat::open(&paths.models.join(folder), &model)?;
            let ids = chat.prompt(&[], text);
            Ok(json!({"count":ids.len(),"ids":ids,"eos":zun_model::InklingChat::EOS}))
        }
        [cmd, folder, text] if cmd == "tokenize" => {
            if Sharded::candidate(&paths.models, folder) {
                let codec = zun_model::Qwen4Codec::open(&paths.models, folder)?;
                let ids = codec.encode(text);
                return Ok(json!({"count":ids.len(),"ids":ids}));
            }
            Model::inspect(&paths.models, folder)?.inkling_order()?;
            let encoder = zun_model::InklingEncoder::open(&paths.models.join(folder))?;
            let ids = encoder.encode(text);
            Ok(json!({"count":ids.len(),"ids":ids}))
        }
        [cmd, folder, options @ ..] if cmd == "schedule" => {
            let (context, rest) = planning_context(options)?;
            if !rest.is_empty() {
                return Err(usage());
            }
            let model = Model::inspect(&paths.models, folder)?;
            if let Ok(order) = model.inkling_order() {
                let schedule = zun_core::inkling::schedule::Schedule::new(&order, context as usize)
                    .map_err(|_| io::Error::other("Inkling schedule requires context 1 to 4096"))?;
                Ok(serde_json::to_value(schedule)?)
            } else {
                let schedule = zun_core::qwen4::Schedule::new(&model.qwen4_layout()?, context)
                    .ok_or_else(|| io::Error::other("invalid Qwen4 schedule"))?;
                Ok(serde_json::to_value(schedule)?)
            }
        }
        [cmd, folder, options @ ..] if cmd == "inspect" => {
            let with_plan = match options {
                [] => false,
                [flag] if flag == "--with-plan" => true,
                _ => return Err(usage()),
            };
            if Sharded::candidate(&paths.models, folder) {
                let bundle = Sharded::open(&paths.models, folder)?;
                let mut result = json!({"name":folder,"weights":bundle});
                if with_plan {
                    result["estimate"] = serde_json::to_value(Estimate::sharded(&bundle, 4096))?;
                }
                return Ok(result);
            }
            let model = Model::inspect(&paths.models, folder)?;
            let mut result = json!({"name": folder, "weights": model.weights});
            if with_plan {
                result["estimate"] = match estimate(&model, 4096) {
                    Ok(plan) => serde_json::to_value(plan)?,
                    Err(e) if e.kind() == io::ErrorKind::InvalidData => Value::Null,
                    Err(e) => return Err(e),
                };
            }
            Ok(result)
        }
        [cmd, folder, options @ ..] if cmd == "plan" => {
            let (context, options) = planning_context(options)?;
            let available = match options {
                [] => None,
                [key, n] if key == "--available-bytes" => Some(n.parse::<u64>().map_err(|_| usage())?),
                _ => return Err(usage()),
            };
            let plan = if Sharded::candidate(&paths.models, folder) {
                let bundle = Sharded::open(&paths.models, folder)?;
                Estimate::sharded(&bundle, context)
                    .ok_or_else(|| io::Error::other("unsupported sharded model or context"))?
            } else {
                estimate(&Model::inspect(&paths.models, folder)?, context)?
            };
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
