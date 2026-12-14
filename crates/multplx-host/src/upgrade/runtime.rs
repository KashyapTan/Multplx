//! Capture once on trusted launch, after the Mac bridge's signature check.
//! The manifest binds components together. It cannot establish signing trust.
use super::Installation;
use crate::{protocol::VERSION, store::SCHEMA};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs::File,
    io::{self, Read},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

#[derive(Debug, Clone, Eq, PartialEq)]
struct Stamp(u64, u64, i64, i64, u64);

impl Stamp {
    fn read(path: &Path) -> Option<Self> {
        let m = path.symlink_metadata().ok()?;
        (m.is_file() && path.canonicalize().ok()? == path)
            .then(|| Self(m.dev(), m.ino(), m.ctime(), m.ctime_nsec(), m.len()))
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Manifest {
    identifier: String,
    channel: String,
    version: String,
    build: u64,
    protocol_min: u32,
    protocol_max: u32,
    schema_min: u32,
    schema_max: u32,
    files: BTreeMap<String, String>,
}

#[derive(Debug, Clone)]
pub struct Runtime(Option<Image>);

#[derive(Debug, Clone)]
struct Image {
    app: Option<Installation>,
    host: Installation,
    stamps: BTreeMap<PathBuf, Stamp>,
}

impl Runtime {
    pub fn current() -> Self {
        Self(
            std::env::current_exe()
                .ok()
                .and_then(|path| Image::read(&path)),
        )
    }

    pub(super) fn observe(&self) -> Option<(Option<Installation>, Installation)> {
        let image = self.0.as_ref()?;
        image
            .stamps
            .iter()
            .all(|(path, stamp)| Stamp::read(path).as_ref() == Some(stamp))
            .then(|| (image.app.clone(), image.host.clone()))
    }
}

fn hash(path: &Path, stamps: &mut BTreeMap<PathBuf, Stamp>) -> Option<String> {
    let stamp = Stamp::read(path)?;
    let mut file = File::open(path).ok()?;
    let mut digest = Sha256::new();
    if io::copy(&mut file, &mut digest).ok()? != stamp.4 || Stamp::read(path)? != stamp {
        return None;
    }
    stamps.insert(path.to_owned(), stamp);
    Some(format!("{:x}", digest.finalize()))
}

impl Image {
    fn read(path: &Path) -> Option<Self> {
        let resolved = path.canonicalize().ok()?;
        path.to_str()?;
        resolved.to_str()?;
        let mut stamps = BTreeMap::new();
        let mut host = Installation {
            path: path.into(),
            sha256: hash(&resolved, &mut stamps)?,
            resolved: resolved.clone(),
            version: env!("CARGO_PKG_VERSION").into(),
            origin: "unbundled".into(),
            protocol: format!("wire-{VERSION}/schema-{SCHEMA}"),
        };
        let macos = resolved.parent()?;
        if !macos.ends_with("Contents/MacOS") {
            // Cargo host used by integration tests. Unbundled changes have no
            // signed build lineage and cannot adopt an existing app record.
            return Some(Self {
                host,
                app: None,
                stamps,
            });
        }
        let manifest = macos.parent()?.join("Resources/RuntimeManifest.json");
        let stamp = Stamp::read(&manifest)?;
        let mut data = Vec::new();
        File::open(&manifest)
            .ok()?
            .take(65537)
            .read_to_end(&mut data)
            .ok()?;
        if data.len() > 65536 || Stamp::read(&manifest)? != stamp {
            return None;
        }
        stamps.insert(manifest, stamp);
        let m: Manifest = serde_json::from_slice(&data).ok()?;
        let suffix = match m.channel.as_str() {
            "release" => "",
            "development" => ".dev",
            "testing" => ".tests",
            "homebrew" => ".brew",
            _ => return None,
        };
        if m.identifier != format!("com.kashyaptan.multplx{suffix}")
            || m.version.trim().is_empty()
            || m.build == 0
            || !(m.protocol_min..=m.protocol_max).contains(&VERSION)
            || !(m.schema_min..=m.schema_max).contains(&SCHEMA)
            || !resolved.ends_with("MacOS/multplx-host")
            || m.files.get("MacOS/multplx-host")? != &host.sha256
            || m.files.get("MacOS/MultplxService")?
                != &hash(&macos.join("MultplxService"), &mut stamps)?
        {
            return None;
        }
        host.version = format!("{} ({})", m.version, m.build);
        host.origin = m.identifier;
        let app = macos.join("Multplx");
        let digest = hash(&app, &mut stamps)?;
        let app = Installation {
            path: app.clone(),
            resolved: app,
            // Replacing just the manifest or a helper also changes this ID.
            sha256: format!("{:x}", Sha256::digest([digest.as_bytes(), &data].concat())),
            ..host.clone()
        };
        Some(Self {
            host,
            app: Some(app),
            stamps,
        })
    }
}

#[cfg(test)]
mod tests;
