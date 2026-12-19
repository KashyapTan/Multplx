//! Preserve unrelated provider state. Keep raw JSON values (including large
//! integers) intact, and use a formatting-preserving TOML editor for Codex.
use super::{BTreeMap, Change, Deserialize, Path, PathBuf, Result, Serialize, Value, read};
use serde::de::{MapAccess, Visitor};
use serde_json::value::RawValue;
use toml_edit::{DocumentMut, Item, Table};

#[derive(Clone, Copy, Debug, PartialOrd, Ord, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Provider {
    Codex,
    Claude,
    Cursor,
    Pi,
}

#[cfg(test)]
pub(super) const PROVIDERS: [Provider; 4] = [
    Provider::Codex,
    Provider::Claude,
    Provider::Cursor,
    Provider::Pi,
];

impl Provider {
    pub(super) fn configured(self) -> (&'static str, &'static str) {
        (
            "configured",
            match self {
                Self::Codex => "User configuration. Reload or start a new session.",
                Self::Claude => "User configuration. Reconnect or start a new session.",
                Self::Cursor => "User configuration. Cursor may require approval on launch.",
                Self::Pi => "User configuration. Use /reload or restart an MCP-capable Pi.",
            },
        )
    }
}

const INVALID: &str = "A selected profile is malformed or unsupported. No changes were made.";

#[derive(Default, Serialize)]
struct Object(BTreeMap<String, Box<RawValue>>);

impl<'de> Deserialize<'de> for Object {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct Unique;
        impl<'de> Visitor<'de> for Unique {
            type Value = Object;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<M: MapAccess<'de>>(
                self,
                mut map: M,
            ) -> std::result::Result<Object, M::Error> {
                let mut values = Object::default();
                while let Some((key, value)) = map.next_entry()? {
                    if values.0.insert(key, value).is_some() {
                        return Err(serde::de::Error::custom("duplicate key"));
                    }
                }
                Ok(values)
            }
        }
        d.deserialize_map(Unique)
    }
}

enum Format {
    Toml(Box<DocumentMut>),
    Json(Object, Object),
}

pub(super) struct Config {
    path: PathBuf,
    pub(super) before: Option<Vec<u8>>,
    format: Format,
    pub entries: BTreeMap<String, Value>,
}

impl Config {
    pub fn load(provider: Provider, path: &Path) -> Result<Self> {
        let before = read(path)?;
        let (format, entries) = if provider == Provider::Codex {
            let text =
                std::str::from_utf8(before.as_deref().unwrap_or_default()).map_err(|_| INVALID)?;
            let doc = text.parse::<DocumentMut>().map_err(|_| INVALID)?;
            #[derive(Deserialize)]
            struct Servers {
                #[serde(default)]
                mcp_servers: BTreeMap<String, Value>,
            }
            let parsed: Servers = toml_edit::de::from_str(text).map_err(|_| INVALID)?;
            (Format::Toml(Box::new(doc)), parsed.mcp_servers)
        } else {
            let root: Object =
                serde_json::from_slice(before.as_deref().unwrap_or(b"{}")).map_err(|_| INVALID)?;
            let servers: Object =
                serde_json::from_str(root.0.get("mcpServers").map_or("{}", |v| v.get()))
                    .map_err(|_| INVALID)?;
            let mut entries = BTreeMap::new();
            for (name, raw) in &servers.0 {
                let _: Object = serde_json::from_str(raw.get()).map_err(|_| INVALID)?;
                entries.insert(
                    name.clone(),
                    serde_json::from_str(raw.get()).map_err(|_| INVALID)?,
                );
            }
            (Format::Json(root, servers), entries)
        };
        Ok(Self {
            path: path.to_owned(),
            before,
            format,
            entries,
        })
    }

    pub fn edit(&mut self, name: &str, entry: Option<Value>) -> Result<Change> {
        let after = match &mut self.format {
            Format::Toml(doc) => {
                if !doc.contains_key("mcp_servers") {
                    let mut table = Table::new();
                    table.set_implicit(true);
                    doc.insert("mcp_servers", Item::Table(table));
                }
                let table = doc["mcp_servers"].as_table_like_mut().ok_or(INVALID)?;
                if let Some(value) = entry {
                    let server = toml_edit::ser::to_document(&value)
                        .map_err(|_| INVALID)?
                        .into_table();
                    table.insert(name, Item::Table(server));
                } else {
                    table.remove(name);
                }
                doc.to_string().into_bytes()
            }
            Format::Json(root, servers) => {
                if let Some(value) = entry {
                    servers.0.insert(
                        name.into(),
                        serde_json::value::to_raw_value(&value).map_err(|_| INVALID)?,
                    );
                } else {
                    servers.0.remove(name);
                }
                root.0.insert(
                    "mcpServers".into(),
                    serde_json::value::to_raw_value(&servers).map_err(|_| INVALID)?,
                );
                let mut text = serde_json::to_vec_pretty(&root).map_err(|_| INVALID)?;
                text.push(b'\n');
                text
            }
        };
        Ok(Change {
            path: self.path.clone(),
            before: self.before.take(),
            after,
        })
    }
}

impl Config {
    pub(super) fn clear_codex_servers(&mut self) -> Result<Change> {
        let Format::Toml(document) = &mut self.format else {
            return Err(INVALID);
        };
        document.remove("mcp_servers").ok_or(INVALID)?;
        Ok(Change {
            path: self.path.clone(),
            before: self.before.take(),
            after: document.to_string().into_bytes(),
        })
    }
}
