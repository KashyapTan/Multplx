//! Never traverse a link or wait for a FIFO, even if a source changes during review.
use rustix::fs::{Dir, Mode, OFlags, openat};
use serde::de::{Deserialize, Deserializer, MapAccess, SeqAccess, Visitor};
use serde_json::Value;
use std::fs::File;
use std::io::{self, ErrorKind, Read};
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path};

const MAX_CONFIG: u64 = 2 * 1024 * 1024;
const MAX_ENTRIES: usize = 1024;

pub(crate) fn open(path: &Path, directory: bool) -> io::Result<File> {
    if !path.is_absolute() || path.file_name().is_none() {
        return Err(ErrorKind::InvalidInput.into());
    }
    open_relative(
        &File::open("/")?,
        path.strip_prefix("/").unwrap(),
        directory,
    )
}

/// Bundle reads begin at the reviewed directory, including the empty path
/// for enumerating the root. Never resolve a descendant link or parent step.
pub(in crate::library) fn open_relative(
    base: &File,
    path: &Path,
    directory: bool,
) -> io::Result<File> {
    let mut file = base.try_clone()?;
    let mut parts = path.components().peekable();
    while let Some(part) = parts.next() {
        let Component::Normal(name) = part else {
            return Err(ErrorKind::InvalidInput.into());
        };
        let mut flags = OFlags::CLOEXEC | OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK;
        if directory || parts.peek().is_some() {
            flags |= OFlags::DIRECTORY;
        }
        file = openat(&file, name, flags, Mode::empty())?.into();
    }
    let meta = file.metadata()?;
    if (directory && !meta.is_dir())
        || (!directory && (!meta.is_file() || meta.nlink() != 1))
        || meta.mode() & 0o022 != 0
        || (meta.uid() != rustix::process::geteuid().as_raw() && meta.uid() != 0)
    {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(file)
}

pub(super) fn names(dir: &File) -> io::Result<Vec<String>> {
    let mut names = vec![];
    for entry in Dir::read_from(dir)? {
        let entry = entry?;
        let name = entry
            .file_name()
            .to_str()
            .map_err(|_| ErrorKind::InvalidData)?;
        if !name.starts_with('.') {
            if names.len() >= MAX_ENTRIES {
                return Err(ErrorKind::InvalidData.into());
            }
            names.push(name.to_owned());
        }
    }
    names.sort_unstable();
    Ok(names)
}

pub(super) fn config(path: &Path) -> io::Result<Value> {
    let file = open(path, false)?;
    if file.metadata()?.len() > MAX_CONFIG {
        return Err(ErrorKind::InvalidData.into());
    }
    let mut text = String::new();
    file.take(MAX_CONFIG + 1).read_to_string(&mut text)?;
    if text.len() as u64 > MAX_CONFIG {
        return Err(ErrorKind::InvalidData.into());
    }
    let data: Value = if path.extension().is_some_and(|ext| ext == "toml") {
        toml_edit::de::from_str(&text).map_err(|_| ErrorKind::InvalidData)?
    } else {
        serde_json::from_str::<Unique>(&text)
            .map_err(|_| ErrorKind::InvalidData)?
            .0
    };
    if !data.is_object() {
        return Err(ErrorKind::InvalidData.into());
    }
    Ok(data)
}

// Value's normal decoder silently replaces earlier keys, including duplicate
// server names, disabled flags and tool restrictions. Reject the entire source.
struct Unique(Value);

impl<'de> Deserialize<'de> for Unique {
    fn deserialize<D: Deserializer<'de>>(decoder: D) -> Result<Self, D::Error> {
        struct Strict;
        impl<'de> Visitor<'de> for Strict {
            type Value = Unique;

            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("JSON with unique keys")
            }
            fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Unique, M::Error> {
                let mut out = serde_json::Map::new();
                while let Some((key, Unique(value))) = map.next_entry()? {
                    if out.len() >= 16384 || out.insert(key, value).is_some() {
                        return Err(serde::de::Error::custom("oversized or duplicate map"));
                    }
                }
                Ok(Unique(Value::Object(out)))
            }
            fn visit_seq<S: SeqAccess<'de>>(self, mut seq: S) -> Result<Unique, S::Error> {
                let mut out = vec![];
                while let Some(Unique(value)) = seq.next_element()? {
                    if out.len() >= 16384 {
                        return Err(serde::de::Error::custom("oversized list"));
                    }
                    out.push(value);
                }
                Ok(Unique(Value::Array(out)))
            }
            fn visit_str<E>(self, s: &str) -> Result<Unique, E> {
                Ok(Unique(s.into()))
            }
            fn visit_bool<E>(self, v: bool) -> Result<Unique, E> {
                Ok(Unique(v.into()))
            }
            fn visit_unit<E>(self) -> Result<Unique, E> {
                Ok(Unique(Value::Null))
            }
            fn visit_i64<E>(self, v: i64) -> Result<Unique, E> {
                Ok(Unique(v.into()))
            }
            fn visit_u64<E>(self, v: u64) -> Result<Unique, E> {
                Ok(Unique(v.into()))
            }
            fn visit_f64<E>(self, v: f64) -> Result<Unique, E> {
                Ok(Unique(v.into()))
            }
        }
        decoder.deserialize_any(Strict)
    }
}
