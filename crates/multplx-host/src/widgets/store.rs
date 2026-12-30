//! The registry owns code, consent and the mutable document in separate rows.
//! Authoring never switches active code. A trusted preview result must name
//! both the exact candidate and the current item revision.
mod disk;
mod model;
mod private;
mod storage;
#[cfg(test)]
mod tests;

use model::{Code, Entry, Manage, Origin, Release, Stage, text};
pub(crate) use model::{private_name, unsupported_source};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

const UNAVAILABLE: &str = "Private widget storage is unavailable.";
const DENIED: &str = "This widget is unavailable.";
const STALE: &str = "Widget changed. Refresh and try again.";
const INVALID: &str = "Invalid widget request or manifest.";
const FULL: &str = "Widget storage limit reached.";
type Result<T> = std::result::Result<T, String>;

trait Safe<T> {
    fn safe(self) -> Result<T>;
}
impl<T, E> Safe<T> for std::result::Result<T, E> {
    fn safe(self) -> Result<T> {
        self.map_err(|_| UNAVAILABLE.into())
    }
}

pub(crate) struct WidgetStore {
    db: Connection,
    location: disk::Location,
}

fn digest(key: &str, bytes: &[u8]) -> String {
    let mut hash = Sha256::new();
    hash.update(key);
    hash.update([0]);
    hash.update(bytes);
    format!("{:x}", hash.finalize())
}

// Detect damaged payloads and misplaced rows before deserialization. The
// private home, file permissions and host protocol are the trust boundary.
fn pack(key: &str, value: &impl Serialize) -> Result<(String, String)> {
    let payload = serde_json::to_string(value).safe()?;
    let checksum = digest(key, payload.as_bytes());
    Ok((payload, checksum))
}

fn unpack<T: DeserializeOwned>(key: &str, (payload, checksum): (String, String)) -> Result<T> {
    if digest(key, payload.as_bytes()) != checksum {
        return Err(UNAVAILABLE.into());
    }
    serde_json::from_str(&payload).safe()
}

fn pair(row: &rusqlite::Row<'_>) -> rusqlite::Result<(String, String)> {
    Ok((row.get(0)?, row.get(1)?))
}

fn lookup(db: &Connection, id: &str) -> Result<Option<Entry>> {
    let row = db
        .query_row(
            "SELECT payload,checksum FROM entries WHERE id=?1",
            [id],
            |r| {
                Ok((
                    r.get::<_, Option<String>>(0)?,
                    r.get::<_, Option<String>>(1)?,
                ))
            },
        )
        .optional()
        .safe()?;
    match row {
        Some((Some(payload), Some(checksum))) => unpack(id, (payload, checksum))
            .map(Entry::without_retired_grants)
            .map(Some),
        Some((None, None)) => Err(DENIED.into()), // retired IDs cannot be recreated
        Some(_) => Err(UNAVAILABLE.into()),
        None => Ok(None),
    }
}

fn entry(db: &Connection, id: &str) -> Result<Entry> {
    lookup(db, id)?.ok_or_else(|| DENIED.into())
}

fn code(db: &Connection, id: &str, version: u64) -> Result<Code> {
    let row = db
        .query_row(
            "SELECT payload,checksum FROM releases WHERE id=?1 AND version=?2",
            params![id, version],
            pair,
        )
        .optional()
        .safe()?
        .ok_or(DENIED)?;
    let checksum = row.1.clone();
    let mut code: Code = unpack(&format!("{id}/{version}"), row)?;
    code.validate(Origin::Installed)?;
    code.release = code.release.with_digest(checksum)?;
    Ok(code)
}

fn insert_code(db: &Connection, e: &Entry, input: Stage) -> Result<Release> {
    let id = &e.item.id;
    let version: u64 = db
        .query_row(
            "SELECT coalesce(max(version),0)+1 FROM releases WHERE id=?1",
            [id],
            |r| r.get(0),
        )
        .safe()?;
    let code = Code {
        release: Release {
            version,
            manifest: input.manifest,
            release_digest: None,
        },
        html: input.html,
        source: input.source,
    };
    code.validate(Origin::Proposed)?;
    let (data, checksum) = pack(&format!("{id}/{version}"), &code)?;
    db.execute(
        "INSERT INTO releases VALUES(?1,?2,?3,?4)",
        params![id, version, data, checksum],
    )
    .safe()?;
    // The public rollback target may be absent during a rollback. Retain
    // the verified startup fallback independently of that UI pointer.
    db.execute(
        "DELETE FROM releases WHERE id=?1 AND version<=?2 AND version NOT IN (?3,?4,?5)",
        params![
            id,
            version.saturating_sub(4),
            e.item.active.as_ref().map_or(0, |r| r.version),
            e.item.previous.unwrap_or(0),
            e.fallback_version().unwrap_or(0)
        ],
    )
    .safe()?;
    code.release.with_digest(checksum)
}

fn revision(db: &Connection) -> Result<u64> {
    db.query_row("SELECT revision FROM catalog WHERE singleton=1", [], |r| {
        r.get(0)
    })
    .safe()
}

fn changed(db: &Connection) -> Result<()> {
    if db
        .execute(
            "UPDATE catalog SET revision=revision+1 WHERE singleton=1",
            [],
        )
        .safe()?
        != 1
    {
        return Err(UNAVAILABLE.into());
    }
    Ok(())
}

// v1 gated source access per session and required per-version review.
// Migrate the live metadata in one writer transaction after the database
// identity check. Immutable code, user documents and tombstones stay intact.
fn migrate(db: &Connection) -> Result<()> {
    // A competing opener may have upgraded the registry before our write lock.
    match db
        .pragma_query_value(None, "user_version", |r| r.get::<_, u32>(0))
        .safe()?
    {
        2 => return Ok(()),
        1 => (),
        _ => return Err(UNAVAILABLE.into()),
    }
    let mut select = db
        .prepare("SELECT id,payload,checksum FROM entries WHERE payload IS NOT NULL LIMIT 129")
        .safe()?;
    let mut rows = select.query([]).safe()?;
    let mut live = Vec::new();
    while let Some(row) = rows.next().safe()? {
        // Quarantine a damaged entry exactly as the catalog reader does.
        if let Ok(entry) = decode(row) {
            live.push(entry)
        }
    }
    drop(rows);
    if live.len() > 128 {
        return Err(UNAVAILABLE.into());
    }
    for mut entry in live {
        let revoked = db
            .query_row(
                "SELECT operation='revoke' FROM history WHERE id=?1
             AND operation IN ('revoke','approve') ORDER BY revision DESC LIMIT 1",
                [&entry.item.id],
                |r| r.get::<_, bool>(0),
            )
            .optional()
            .safe()?
            .unwrap_or(false);
        entry.migrate(revoked);
        save(db, &mut entry.without_retired_grants(), "upgrade")?;
    }
    db.pragma_update(None, "user_version", 2).safe()
}

fn decode(row: &rusqlite::Row<'_>) -> Result<Entry> {
    let id: String = row.get(0).safe()?;
    let entry: Entry = unpack(&id, (row.get(1).safe()?, row.get(2).safe()?))?;
    if entry.item.id != id {
        return Err(UNAVAILABLE.into());
    }
    Ok(entry)
}

fn check_budget(entry: &Entry) -> Result<()> {
    // Bound each projection independently so a damaged or oversized row
    // cannot consume another widget's allowance. Reserve room for diagnostics,
    // optional fields and the envelope in a 128-item, 512 KiB catalog.
    let mut projection = entry.value(false)?;
    projection
        .as_object_mut()
        .ok_or(UNAVAILABLE)?
        .remove("error");
    projection["revision"] = u64::MAX.into();
    projection["generation"] = u64::MAX.into();
    projection["state"] = "disabled".into();
    projection["enabled"] = false.into();
    projection["shared"] = false.into();
    if serde_json::to_vec(&projection).safe()?.len() > 4016 {
        return Err(FULL.into());
    }
    Ok(())
}

fn persist(db: &Connection, entry: &Entry) -> Result<()> {
    check_budget(entry)?;
    if entry.starting() {
        // Even after another proposal arrives a failed live start must fit.
        let mut restored = entry.clone();
        restored.runtime_error(|_| true);
        check_budget(&restored)?;
    }
    let id = &entry.item.id;
    let (data, checksum) = pack(id, entry)?;
    db.execute(
        "INSERT INTO entries VALUES(?1,?2,?3)
        ON CONFLICT(id) DO UPDATE SET payload=excluded.payload,checksum=excluded.checksum",
        params![id, data, checksum],
    )
    .safe()?;
    Ok(())
}

fn save(db: &Connection, entry: &mut Entry, operation: &str) -> Result<()> {
    entry.item.revision += 1;
    persist(db, entry)?;
    let id = &entry.item.id;
    // Preserve the exact editing scope and native decisions privately. These
    // snapshots carry metadata only and are discarded with the widget.
    db.execute(
        "INSERT INTO history(id,revision,operation,payload,checksum)
         SELECT id,?2,?3,payload,checksum FROM entries WHERE id=?1",
        params![id, entry.item.revision, operation],
    )
    .safe()?;
    db.execute(
        "DELETE FROM history WHERE id=?1 AND revision<=?2",
        params![id, entry.item.revision.saturating_sub(16)],
    )
    .safe()?;
    changed(db)
}

fn remove(db: &Connection, id: &str) -> Result<Value> {
    db.execute("DELETE FROM history WHERE id=?1", [id]).safe()?;
    db.execute("DELETE FROM documents WHERE id=?1", [id])
        .safe()?;
    db.execute("DELETE FROM releases WHERE id=?1", [id])
        .safe()?;
    db.execute("DELETE FROM receipts WHERE id=?1", [id])
        .safe()?;
    db.execute(
        "UPDATE entries SET payload=NULL,checksum=NULL WHERE id=?1",
        [id],
    )
    .safe()?;
    changed(db)?;
    Ok(Value::Null)
}

#[derive(Deserialize, Serialize)]
struct Receipt {
    request_digest: String,
    result: Value,
}

fn receipt(db: &Connection, key: &str, request_digest: &str) -> Result<Option<Value>> {
    let row = db
        .query_row(
            "SELECT id,payload,checksum FROM receipts WHERE request=?1",
            [key],
            |r| Ok((r.get::<_, String>(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .safe()?;
    let Some((id, data, checksum)) = row else {
        return Ok(None);
    };
    let saved: Receipt = unpack(key, (data, checksum))?;
    if saved.request_digest != request_digest || saved.result["id"] != id {
        return Err(STALE.into());
    }
    entry(db, &id)?;
    Ok(Some(saved.result))
}

impl WidgetStore {
    // Immediate writes perform authorization, compare-and-swap and publication
    // under one SQLite writer reservation, including across host restarts.
    fn transaction<T>(
        &mut self,
        write: bool,
        f: impl FnOnce(&Connection) -> Result<T>,
    ) -> Result<T> {
        self.location.verify()?;
        let mode = if write {
            TransactionBehavior::Immediate
        } else {
            TransactionBehavior::Deferred
        };
        let tx = self.db.transaction_with_behavior(mode).safe()?;
        let result = f(&tx)?;
        if write {
            self.location.verify()?;
        }
        tx.commit().safe()?;
        Ok(result)
    }

    pub(crate) fn revision(&mut self) -> Result<u64> {
        self.location.verify()?;
        revision(&self.db)
    }
    pub(crate) fn catalog(&mut self) -> Result<Value> {
        self.list(false)
    }
    pub(crate) fn catalog_for(&mut self, _actor: &str) -> Result<Value> {
        self.list(true)
    }
    fn list(&mut self, agent: bool) -> Result<Value> {
        self.transaction(false, |db| {
            let mut stmt = db
                .prepare(
                    "SELECT id,payload,checksum FROM entries
                 WHERE payload IS NOT NULL OR checksum IS NOT NULL ORDER BY id LIMIT 129",
                )
                .safe()?;
            let mut rows = stmt.query([]).safe()?;
            let mut items = Vec::new();
            let mut damaged = false;
            while let Some(row) = rows.next().safe()? {
                // Corrupt metadata makes only its own ID unavailable. Never
                // disclose which session owns a damaged entry.
                match decode(row) {
                    Ok(e) => items.push(e.without_retired_grants().value(agent)?),
                    Err(_) => damaged = true,
                }
            }
            if items.len() > 128 {
                return Err(UNAVAILABLE.into());
            }
            let mut catalog = json!({"revision":revision(db)?,"items":items});
            if damaged && !agent {
                catalog["warning"] =
                    json!("Some widgets could not be read. Their stored data is unchanged.");
            }
            Ok(catalog)
        })
    }
    pub(crate) fn status(&mut self, id: &str) -> Result<Value> {
        self.transaction(false, |db| entry(db, id)?.value(false))
    }
    pub(crate) fn status_for(&mut self, id: &str, _actor: &str) -> Result<Value> {
        self.transaction(false, |db| entry(db, id)?.value(true))
    }
    pub(crate) fn read(&mut self, id: &str, version: u64) -> Result<Value> {
        self.transaction(false, |db| {
            entry(db, id)?;
            code(db, id, version)?.value()
        })
    }
    pub(crate) fn read_for(&mut self, id: &str, version: u64, _actor: &str) -> Result<Value> {
        self.read(id, version)
    }

    pub(crate) fn replay(
        &mut self,
        actor: &str,
        request_id: &str,
        request_digest: &str,
    ) -> Result<Option<Value>> {
        self.transaction(false, |db| {
            receipt(db, &digest(actor, request_id.as_bytes()), request_digest)
        })
    }

    // Widget source belongs to the host workspace. The caller's actor key
    // still isolates retries and records authorship in the private audit.
    #[cfg(test)]
    pub(crate) fn stage(&mut self, actor: &str, args: Value) -> Result<Value> {
        self.stage_from(actor, None, args)
    }

    pub(crate) fn stage_from(
        &mut self,
        actor: &str,
        project_id: Option<&str>,
        mut args: Value,
    ) -> Result<Value> {
        if project_id.is_some_and(|id| !text(id, 256)) {
            return Err(INVALID.into());
        }
        let supplied = args
            .as_object_mut()
            .ok_or(INVALID)?
            .remove("request_digest");
        let request_digest = match supplied {
            Some(Value::String(s)) if s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()) => {
                s
            }
            None => digest(actor, &serde_json::to_vec(&args).safe()?),
            _ => return Err(INVALID.into()),
        };
        let input: Stage = serde_json::from_value(args).map_err(|_| INVALID)?;
        if !text(actor, 256) || !text(&input.request_id, 256) {
            return Err(INVALID.into());
        }
        let key = digest(actor, input.request_id.as_bytes());
        let id = input.manifest.id.clone();
        self.transaction(true, |db| {
            if let Some(result) = receipt(db, &key, &request_digest)? {
                return Ok(result);
            }
            let mut e = match lookup(db, &id)? {
                Some(e) => e,
                None if input.expected_revision != 0 => return Err(DENIED.into()),
                None => {
                    let (live, total): (usize, usize) = db
                        .query_row("SELECT count(payload),count(*) FROM entries", [], |r| {
                            Ok((r.get(0)?, r.get(1)?))
                        })
                        .safe()?;
                    if live >= 128 || total >= 4096 {
                        return Err(FULL.into());
                    }
                    Entry::new(actor, &input.manifest)
                }
            };
            if e.item.revision != input.expected_revision {
                return Err(STALE.into());
            }
            let release = insert_code(db, &e, input)?;
            e.stage(actor, project_id, release);
            save(db, &mut e, "stage")?;
            let result = e.value(true)?;
            let (data, checksum) = pack(
                &key,
                &Receipt {
                    request_digest,
                    result: result.clone(),
                },
            )?;
            db.execute(
                "INSERT INTO receipts VALUES (?1,?2,?3,?4)",
                params![key, id, data, checksum],
            )
            .safe()?;
            db.execute(
                "DELETE FROM receipts WHERE rowid IN
                 (SELECT rowid FROM receipts ORDER BY rowid DESC LIMIT -1 OFFSET 512)",
                [],
            )
            .safe()?;
            Ok(result)
        })
    }

    pub(crate) fn manage(&mut self, request: Value) -> Result<Value> {
        if matches!(request["op"].as_str(), Some("runtime_error" | "live_ready")) {
            return self.live_result(request);
        }
        let op = Manage::parse(request)?;
        self.transaction(true, |db| {
            let mut e = entry(db, &op.id)?;
            if e.item.revision != op.expected_revision {
                return Err(STALE.into());
            }
            if op.op == "remove" {
                return remove(db, &op.id);
            }
            let release = if matches!(op.op.as_str(), "activate" | "rollback") {
                Some(code(db, &op.id, op.version.ok_or(INVALID)?)?.release)
            } else {
                None
            };
            let operation = op.op.clone();
            e.apply(op, release)?;
            save(db, &mut e, &operation)?;
            e.value(false)
        })
    }

    fn live_result(&mut self, request: Value) -> Result<Value> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Signal {
            op: String,
            id: String,
            version: u64,
            expected_generation: u64,
        }
        let signal: Signal = serde_json::from_value(request).map_err(|_| INVALID)?;
        self.transaction(true, |db| {
            let mut e = entry(db, &signal.id)?;
            if !e.item.enabled
                || e.item.generation != signal.expected_generation
                || e.item.active.as_ref().map(|r| r.version) != Some(signal.version)
            {
                return Err(STALE.into());
            }
            if signal.op == "live_ready" {
                // Readiness is private. Keep public CAS revisions and any
                // concurrent staged successor intact.
                if e.ready() {
                    persist(db, &e)?;
                }
            } else if e.runtime_error(|fallback| {
                code(db, &signal.id, fallback.version).is_ok_and(|saved| saved.release == *fallback)
            }) {
                save(db, &mut e, "runtime_error")?;
            }
            e.value(false)
        })
    }
}
