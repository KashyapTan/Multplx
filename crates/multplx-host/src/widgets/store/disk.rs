//! SQLite must open a pathname. Pin and verify the home and its private children
//! before handing SQLite a fixed, no-follow path. Never open then close a second
//! descriptor for an existing database (that could drop POSIX transaction locks).
use super::{Result, Safe, UNAVAILABLE, WidgetStore, digest};
use crate::{attachments::child_directory, store::private_directory_handle};
use rusqlite::{Connection, OpenFlags, config::DbConfig, limits::Limit};
use rustix::fs::{AtFlags, Mode, OFlags, RenameFlags, openat, renameat_with, unlinkat};
use std::{
    fs::{self, File, Metadata},
    io::ErrorKind,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    time::Duration,
};

const DATABASE: &str = "catalog.sqlite3";
const INITIAL: &str = ".catalog-new";
const APPLICATION: u32 = 0x4D585731;
const MAX_BYTES: u64 = 256 * 1024 * 1024;

const SCHEMA: &str = "
    CREATE TABLE catalog (singleton INTEGER PRIMARY KEY CHECK(singleton=1),
        home TEXT NOT NULL, revision INTEGER NOT NULL) STRICT;
    CREATE TABLE entries (id TEXT PRIMARY KEY, payload TEXT, checksum TEXT) STRICT;
    CREATE TABLE history (id TEXT, revision INTEGER, operation TEXT NOT NULL,
        recorded INTEGER DEFAULT(unixepoch()), payload TEXT NOT NULL, checksum TEXT NOT NULL,
        PRIMARY KEY(id,revision)) STRICT;
    CREATE TABLE releases (id TEXT, version INTEGER, payload TEXT NOT NULL, checksum TEXT NOT NULL,
        PRIMARY KEY(id,version)) STRICT;
    CREATE TABLE documents (id TEXT PRIMARY KEY, payload TEXT NOT NULL, checksum TEXT NOT NULL) STRICT;
    CREATE TABLE receipts (request TEXT PRIMARY KEY, id TEXT NOT NULL,
        payload TEXT NOT NULL, checksum TEXT NOT NULL) STRICT;
    PRAGMA user_version=2;
";

type Identity = (u64, u64);

fn identity(meta: Metadata) -> Identity {
    (meta.dev(), meta.ino())
}

pub(super) struct Location {
    home: PathBuf,
    directory: File,
    root: Identity,
    database: Identity,
}

fn folder(home: &Path, create: bool) -> Result<Option<File>> {
    let mut dir = private_directory_handle(home, false).safe()?;
    let mut path = home.to_owned();
    for name in ["artifacts", "widgets"] {
        path.push(name);
        if !create && missing(&path)? {
            return Ok(None);
        }
        dir = child_directory(&dir, name, create).safe()?;
    }
    Ok(Some(dir))
}

fn missing(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(false),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(true),
        Err(_) => Err(UNAVAILABLE.into()),
    }
}

fn checked_file(path: &Path) -> Result<Option<Metadata>> {
    let m = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(UNAVAILABLE.into()),
    };
    if !m.is_file()
        || m.nlink() != 1
        || m.uid() != rustix::process::geteuid().as_raw()
        || m.mode() & 0o7777 != 0o600
        || m.len() > MAX_BYTES
    {
        return Err(UNAVAILABLE.into());
    }
    Ok(Some(m))
}

fn database(path: &Path) -> Result<Option<Identity>> {
    // DELETE journals are the only valid sidecar. A private hot journal is
    // left for SQLite to recover inside its normal locking protocol.
    for name in ["catalog.sqlite3-wal", "catalog.sqlite3-shm"] {
        if !missing(&path.join(name))? {
            return Err(UNAVAILABLE.into());
        }
    }
    let db = path.join(DATABASE);
    let journal = path.join("catalog.sqlite3-journal");
    let Some(m) = checked_file(&db)? else {
        return if missing(&journal)? {
            Ok(None)
        } else {
            Err(UNAVAILABLE.into())
        };
    };
    if m.len() < 512 {
        return Err(UNAVAILABLE.into());
    }
    checked_file(&journal)?;
    Ok(Some(identity(m)))
}

impl Location {
    pub(super) fn verify(&self) -> Result<()> {
        let current = folder(&self.home, false)?.ok_or(UNAVAILABLE)?;
        if identity(fs::symlink_metadata(&self.home).safe()?) != self.root
            || identity(current.metadata().safe()?) != identity(self.directory.metadata().safe()?)
            || database(&self.home.join("artifacts/widgets"))? != Some(self.database)
        {
            return Err(UNAVAILABLE.into());
        }
        Ok(())
    }
}

fn connect(path: &Path) -> Result<Connection> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_NOFOLLOW
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .safe()?;
    conn.busy_timeout(Duration::from_millis(400)).safe()?;
    conn.set_limit(Limit::SQLITE_LIMIT_LENGTH, 1024 * 1024)
        .safe()?;
    conn.set_limit(Limit::SQLITE_LIMIT_ATTACHED, 0).safe()?;
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_DEFENSIVE, true)
        .safe()?;
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_TRUSTED_SCHEMA, false)
        .safe()?;
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_ENABLE_TRIGGER, false)
        .safe()?;
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_ENABLE_VIEW, false)
        .safe()?;
    conn.execute_batch(
        "PRAGMA temp_store=MEMORY; PRAGMA synchronous=FULL; PRAGMA secure_delete=ON;",
    )
    .safe()?;
    Ok(conn)
}

// Publish a complete schema atomically. Interrupted initialization can only
// leave a private staging file, never an empty published catalog.
fn initialize(dir: &File, path: &Path, binding: &str) -> Result<()> {
    let tmp = path.join(INITIAL);
    for name in [
        ".catalog-new-journal",
        ".catalog-new-wal",
        ".catalog-new-shm",
    ] {
        if !missing(&path.join(name))? {
            return Err(UNAVAILABLE.into());
        }
    }
    if checked_file(&tmp)?.is_some() {
        unlinkat(dir, INITIAL, AtFlags::empty()).safe()?;
    }
    let file = File::from(
        openat(
            dir,
            INITIAL,
            OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::RDWR,
            Mode::RUSR | Mode::WUSR,
        )
        .safe()?,
    );
    if identity(checked_file(&tmp)?.ok_or(UNAVAILABLE)?) != identity(file.metadata().safe()?) {
        return Err(UNAVAILABLE.into());
    }
    let conn = connect(&tmp)?;
    conn.pragma_update(None, "journal_mode", "MEMORY").safe()?;
    conn.pragma_update(None, "application_id", APPLICATION)
        .safe()?;
    conn.execute_batch(SCHEMA).safe()?;
    conn.execute("INSERT INTO catalog VALUES (1,?1,0)", [binding])
        .safe()?;
    drop(conn);
    file.sync_all().safe()?;
    renameat_with(dir, INITIAL, dir, DATABASE, RenameFlags::NOREPLACE).safe()?;
    dir.sync_all().safe()
}

impl WidgetStore {
    pub(crate) fn open(home: &Path) -> Result<Self> {
        Self::connect_home(home, true)?.ok_or_else(|| UNAVAILABLE.into())
    }
    pub(crate) fn open_existing(home: &Path) -> Result<Option<Self>> {
        Self::connect_home(home, false)
    }
    fn connect_home(home: &Path, create: bool) -> Result<Option<Self>> {
        let Some(directory) = folder(home, create)? else {
            return Ok(None);
        };
        let home = home.canonicalize().safe()?;
        let root = private_directory_handle(&home, false).safe()?;
        let binding = digest(
            &root.metadata().safe()?.ino().to_string(),
            home.as_os_str().as_encoded_bytes(),
        );
        let path = home.join("artifacts/widgets");
        if identity(directory.metadata().safe()?)
            != identity(
                folder(&home, false)?
                    .ok_or(UNAVAILABLE)?
                    .metadata()
                    .safe()?,
            )
        {
            return Err(UNAVAILABLE.into());
        }
        if database(&path)?.is_none() {
            if !create {
                return Ok(None);
            }
            directory.try_lock().safe()?;
            if database(&path)?.is_none() {
                initialize(&directory, &path, &binding)?;
            }
            directory.unlock().safe()?;
        }
        let location = Location {
            root: identity(root.metadata().safe()?),
            home,
            directory,
            database: database(&path)?.ok_or(UNAVAILABLE)?,
        };
        let db = connect(&path.join(DATABASE))?;
        location.verify()?;
        let application: u32 = db
            .pragma_query_value(None, "application_id", |r| r.get(0))
            .safe()?;
        let schema: u32 = db
            .pragma_query_value(None, "user_version", |r| r.get(0))
            .safe()?;
        let journal: String = db
            .pragma_query_value(None, "journal_mode", |r| r.get(0))
            .safe()?;
        if application != APPLICATION || !matches!(schema, 1 | 2) || journal != "delete" {
            return Err(UNAVAILABLE.into());
        }
        let owner: String = db
            .query_row("SELECT home FROM catalog WHERE singleton=1", [], |r| {
                r.get(0)
            })
            .safe()?;
        if owner != binding {
            return Err(UNAVAILABLE.into());
        }
        db.pragma_update(None, "max_page_count", 65536).safe()?;
        let mut store = Self { db, location };
        if schema == 1 {
            store.transaction(true, super::migrate)?;
        }
        Ok(Some(store))
    }
}
