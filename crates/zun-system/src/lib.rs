//! User-owned paths. Resolution never creates directories or downloads files.
use std::io::{self, ErrorKind};
use std::path::PathBuf;
use std::{env, fs};

use serde::{Deserialize, Serialize};

#[derive(Deserialize, Default)]
struct Settings {
    models_dir: Option<PathBuf>,
}

#[derive(Serialize, Debug)]
pub struct Paths {
    pub models: PathBuf,
    pub staging: PathBuf,
    pub settings: PathBuf,
    pub cache: PathBuf,
    pub control_socket: PathBuf,
    pub server_lock: PathBuf,
}

impl Paths {
    pub fn current() -> io::Result<Self> {
        let home = env::var_os("HOME").ok_or_else(|| io::Error::other("HOME is unset"))?;
        Self::resolve(home.into(), env::var_os("ZUN_MODELS").map(PathBuf::from))
    }

    fn resolve(home: PathBuf, override_dir: Option<PathBuf>) -> io::Result<Self> {
        if !home.is_absolute() {
            return Err(io::Error::new(ErrorKind::InvalidInput, "expected absolute HOME"));
        }
        let settings = home.join("Library/Application Support/ZUN/settings.json");
        let models = match override_dir {
            Some(path) => path,
            None => {
                let config: Settings = match fs::read(&settings) {
                    Ok(bytes) => serde_json::from_slice(&bytes)?,
                    Err(e) if e.kind() == ErrorKind::NotFound => Settings::default(),
                    Err(e) => return Err(e),
                };
                config.models_dir.unwrap_or_else(|| home.join("Models"))
            }
        };
        if !models.is_absolute() {
            return Err(io::Error::new(
                ErrorKind::InvalidInput,
                "expected absolute models directory",
            ));
        }
        let caches = home.join("Library/Caches");
        Ok(Self {
            staging: models.join(".staging"),
            models,
            settings,
            cache: caches.join("ZUN"),
            control_socket: home.join(".cache/zun/control.sock"),
            server_lock: caches.join("zun-server.lock"),
        })
    }
}
