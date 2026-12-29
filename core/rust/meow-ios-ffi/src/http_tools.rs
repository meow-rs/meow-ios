//! Device-local HTTP settings. The private signing identity never enters the
//! subscription, effective YAML, or the JSON exchanged with the app.
use anyhow::{Context, Result};
use meow_config::{raw::RawConfig, surge_modules};
use serde::Deserialize;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

#[derive(Deserialize)]
struct Settings {
    modules: Vec<Module>,
    mitm: bool,
    hosts: Vec<String>,
}

#[derive(Deserialize)]
struct Module {
    url: surge_modules::Entry,
    enabled: bool,
}

fn directory(config_path: &str) -> PathBuf {
    Path::new(config_path).with_file_name("http-tools")
}

pub fn install(raw: &mut RawConfig, config_path: &str, candidate: Option<&str>) -> Result<()> {
    let dir = directory(config_path);
    let saved;
    let json = match candidate {
        Some(json) => json,
        None => {
            saved = match fs::read_to_string(dir.join("settings.json")) {
                Ok(saved) => saved,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
                Err(e) => return Err(e.into()),
            };
            &saved
        }
    };
    let settings: Settings = serde_json::from_str(json).context("invalid HTTP settings")?;
    let modules: Vec<_> = settings
        .modules
        .into_iter()
        .filter(|module| module.enabled)
        .map(|module| module.url)
        .collect();
    if !modules.is_empty() {
        raw.module = Some(modules);
    }
    if settings.mitm {
        // The core inserts its signing fields into a private, empty JSON
        // object. Only take the identity from that file, never from a profile.
        let file = fs::File::open(dir.join("identity.json"))?;
        let mut identity: serde_json::Value = serde_json::from_reader(file)?;
        let mut mitm = identity["mitm"].take();
        anyhow::ensure!(mitm.is_object(), "missing MITM identity");
        mitm["hostname"] = settings.hosts.into();
        raw.mitm = Some(
            serde_json::from_value(mitm).map_err(|_| anyhow::anyhow!("invalid MITM identity"))?,
        );
    }
    Ok(())
}

pub async fn prepare(
    raw: &mut RawConfig,
    config_path: &str,
    settings: Option<&str>,
    cache: &Path,
) -> Result<surge_modules::PendingCache> {
    install(raw, config_path, settings)?;
    tokio::time::timeout(
        std::time::Duration::from_secs(15),
        surge_modules::prepare(raw, Some(cache)),
    )
    .await
    .context("module preparation timed out")?
}

/// Compiled routes own the loaded policy. Keep the controller's serializable
/// document and disk baseline free of signing material and module URLs.
pub fn remove_overlay(raw: &mut RawConfig) {
    raw.mitm = None;
    raw.module = None;
}

/// Publish only after the entire candidate (including downloads) compiles.
pub fn save(config_path: &str, json: &str) -> Result<()> {
    let dir = directory(config_path);
    fs::create_dir_all(&dir)?;
    let mut file = tempfile::NamedTempFile::new_in(&dir)?;
    file.write_all(json.as_bytes())?;
    file.persist(dir.join("settings.json"))?;
    Ok(())
}
