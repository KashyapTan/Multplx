//! Document access rechecks authority in the very same transaction as the
//! read or write. Document changes do not invalidate the live catalog.
use super::{
    DENIED, INVALID, Result, STALE, Safe, WidgetStore, entry,
    model::{State, includes},
    pack, pair, unpack,
};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Document {
    revision: u64,
    value: Value,
}

fn document(db: &Connection, id: &str) -> Result<Document> {
    match db
        .query_row(
            "SELECT payload,checksum FROM documents WHERE id=?1",
            [id],
            pair,
        )
        .optional()
        .safe()?
    {
        Some(row) => unpack(id, row),
        None => Ok(Document {
            revision: 0,
            value: Value::Null,
        }),
    }
}

fn bounded(value: &Value, depth: u8) -> bool {
    if depth == 0 {
        return false;
    }
    match value {
        Value::Object(map) => map.values().all(|v| bounded(v, depth - 1)),
        Value::Array(list) => list.iter().all(|v| bounded(v, depth - 1)),
        _ => true,
    }
}

impl WidgetStore {
    pub(crate) fn authorize(
        &mut self,
        id: &str,
        version: u64,
        generation: u64,
        permission: &str,
    ) -> Result<()> {
        self.transaction(false, |db| {
            entry(db, id, None)?.authorize(version, generation, permission)
        })
    }
    pub(crate) fn jira_binding(
        &mut self,
        id: &str,
        version: u64,
        generation: u64,
    ) -> Result<String> {
        self.transaction(false, |db| {
            let e = entry(db, id, None)?;
            e.authorize(version, generation, "jira.assigned")?;
            e.jira.ok_or_else(|| DENIED.into())
        })
    }
    pub(crate) fn preview_storage(
        &mut self,
        id: &str,
        version: u64,
        revision: u64,
    ) -> Result<Value> {
        self.transaction(false, |db| {
            let item = entry(db, id, None)?.item;
            if !item.enabled
                || item.state != State::Staging
                || item.revision != revision
                || !item.candidate.is_some_and(|r| {
                    r.version == version && includes(&r.manifest.permissions, "storage")
                })
            {
                return Err(DENIED.into());
            }
            serde_json::to_value(document(db, id)?).safe()
        })
    }
    pub(crate) fn storage(
        &mut self,
        id: &str,
        version: u64,
        generation: u64,
        method: &str,
        args: Value,
    ) -> Result<Value> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Write {
            expected_revision: u64,
            value: Value,
        }
        let change = match method {
            "storage.read" if args.as_object().is_some_and(|o| o.is_empty()) => None,
            "storage.write" => Some(serde_json::from_value::<Write>(args).map_err(|_| INVALID)?),
            _ => return Err(INVALID.into()),
        };
        self.transaction(change.is_some(), |db| {
            let e = entry(db, id, None)?;
            e.authorize(version, generation, "storage")?;
            if e.starting() && change.is_some() {
                return Err(DENIED.into());
            }
            let mut doc = document(db, id)?;
            if let Some(change) = change {
                if doc.revision != change.expected_revision {
                    return Err(STALE.into());
                }
                if !bounded(&change.value, 32) {
                    return Err(INVALID.into());
                }
                doc.value = change.value;
                doc.revision += 1;
                let (data, checksum) = pack(id, &doc)?;
                if data.len() > 96 * 1024 {
                    return Err("Widget document exceeds 96 KiB.".into());
                }
                db.execute(
                    "INSERT INTO documents VALUES(?1,?2,?3)
                     ON CONFLICT(id) DO UPDATE SET
                     payload=excluded.payload, checksum=excluded.checksum",
                    params![id, data, checksum],
                )
                .safe()?;
            }
            serde_json::to_value(doc).safe()
        })
    }
}
