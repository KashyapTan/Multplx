use super::{Scan, records::Session};
use regex::bytes::Regex;
use rustix::fs::{AtFlags, Dev, Dir, FileType, Mode, OFlags, fstat, openat, statat};
use rustix::process::geteuid;
use std::{
    cell::Cell,
    ffi::OsStr,
    fs::File,
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom},
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Component, Path, PathBuf},
    rc::Rc,
    sync::LazyLock,
    time::{Duration, Instant},
};

#[cfg(test)]
mod tests;

const MAX_HOMES: usize = 16;
const MAX_ENTRIES: usize = 32_768;
const MAX_EVENTS: usize = 250_000;
const MAX_LINE: u64 = 2 * 1024 * 1024;
const MAX_BYTES: u64 = 6 * 1024 * 1024 * 1024;
const READ: OFlags = OFlags::RDONLY
    .union(OFlags::CLOEXEC)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::NONBLOCK)
    .union(OFlags::NOCTTY);

// Avoid parsing multi-megabyte prompt and tool output bodies in Codex logs.
// Match the outer record kind and first payload key only on the fast path.
// Unknown layouts still go through the regular parser.
static IRRELEVANT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
    r#"^\{"timestamp":"[^"]+","type":"(?:event_msg|response_item)","payload":\{"type":"(?:message|agent_message|agent_reasoning|user_message|function_call_output|custom_tool_call_output|reasoning|additional_tools)""#
).unwrap()
});

// The host supplies identities from discovery. Keep the matching directory
// open until all its reads finish. No paths or scan state survive this call.
struct Home {
    dir: File,
    device: Dev,
}

pub(super) fn directory(path: &Path) -> io::Result<File> {
    // Resolve only the fixed Darwin aliases, never a link in a user directory.
    #[cfg(target_os = "macos")]
    let normalized = ["/var", "/tmp"].iter().find_map(|prefix| {
        let tail = path.strip_prefix(prefix).ok()?;
        let actual = Path::new("/private").join(&prefix[1..]);
        let link = std::fs::read_link(prefix).ok()?;
        (Path::new("/").join(link) == actual).then(|| actual.join(tail))
    });
    #[cfg(target_os = "macos")]
    let path = normalized.as_deref().unwrap_or(path);

    let mut dir = File::open(if path.is_absolute() { "/" } else { "." })?;
    for part in path.components() {
        match part {
            Component::Normal(name) => {
                dir = openat(&dir, name, READ | OFlags::DIRECTORY, Mode::empty())?.into();
            }
            Component::RootDir | Component::CurDir => {}
            _ => return Err(io::ErrorKind::InvalidInput.into()),
        }
    }
    Ok(dir)
}

impl Home {
    fn open(path: &Path, expected: Option<(u64, u64)>) -> io::Result<Self> {
        if expected.is_some() && !path.is_absolute() {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let dir = directory(path)?;
        let meta = dir.metadata()?;
        if meta.uid() != geteuid().as_raw()
            || meta.mode() & 0o022 != 0
            || expected.is_some_and(|pin| pin != (meta.dev(), meta.ino()))
        {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        Ok(Self {
            device: fstat(&dir)?.st_dev,
            dir,
        })
    }

    fn child(&self, path: &Path) -> io::Result<File> {
        let mut dir = self.dir.try_clone()?;
        for part in path.components() {
            let Component::Normal(name) = part else {
                return Err(io::ErrorKind::InvalidInput.into());
            };
            dir = openat(&dir, name, READ | OFlags::DIRECTORY, Mode::empty())?.into();
            let m = fstat(&dir)?;
            if m.st_dev != self.device || m.st_uid != geteuid().as_raw() || m.st_mode & 0o022 != 0 {
                return Err(io::ErrorKind::PermissionDenied.into());
            }
        }
        Ok(dir)
    }
}

struct Log {
    home: Rc<Home>,
    path: PathBuf,
    modified: i64,
    inode: u64,
}

impl Log {
    fn open(&self) -> io::Result<File> {
        let dir = self
            .home
            .child(self.path.parent().ok_or(io::ErrorKind::InvalidInput)?)?;
        regular(
            &dir,
            self.path.file_name().ok_or(io::ErrorKind::InvalidInput)?,
            Some(self.inode),
        )
    }
}

fn regular(dir: &File, name: &OsStr, expected: Option<u64>) -> io::Result<File> {
    let before = statat(dir, name, AtFlags::SYMLINK_NOFOLLOW)?;
    if FileType::from_raw_mode(before.st_mode) != FileType::RegularFile
        || before.st_dev != fstat(dir)?.st_dev
        || expected.is_some_and(|ino| ino != before.st_ino)
    {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let file = File::from(openat(dir, name, READ, Mode::empty())?);
    let after = fstat(&file)?;
    if FileType::from_raw_mode(after.st_mode) != FileType::RegularFile
        || (before.st_dev, before.st_ino) != (after.st_dev, after.st_ino)
        || after.st_nlink != 1
        || after.st_uid != geteuid().as_raw()
        || after.st_mode & 0o022 != 0
    {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(file)
}

struct Files {
    entries: usize,
    files: Vec<Log>,
    deadline: Instant,
    remaining: u64,
    raw: Cell<u64>,
}

// Check raw I/O separately from decoded bytes. A zstd stream can consume
// many skippable frames without emitting even one line to the parser.
struct Input<'a> {
    file: File,
    raw: &'a Cell<u64>,
    deadline: Instant,
}

impl Read for Input<'_> {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        let remaining = self.raw.get();
        if Instant::now() >= self.deadline || remaining == 0 {
            return Err(io::ErrorKind::TimedOut.into());
        }
        let n = remaining.min(bytes.len() as u64) as usize;
        let n = self.file.read(&mut bytes[..n])?;
        self.raw.set(remaining - n as u64);
        Ok(n)
    }
}

impl Scan {
    pub(super) fn read(&mut self, home: &Path) {
        self.read_roots([(home, None)]);
    }

    pub(super) fn read_homes(&mut self, homes: &[(PathBuf, u64, u64)]) {
        self.read_roots(
            homes
                .iter()
                .map(|(path, dev, ino)| (path.as_path(), Some((*dev, *ino)))),
        );
    }

    fn read_roots<'a>(&mut self, homes: impl IntoIterator<Item = (&'a Path, Option<(u64, u64)>)>) {
        let mut files = Files {
            entries: 0,
            files: vec![],
            deadline: Instant::now() + Duration::from_secs(if self.id == "codex" { 8 } else { 4 }),
            remaining: MAX_BYTES,
            raw: Cell::new(MAX_BYTES),
        };
        let mut visited = std::collections::HashSet::new();
        for (index, (path, pin)) in homes.into_iter().enumerate() {
            if index >= MAX_HOMES || !self.within_budget(&files) {
                self.partial = true;
                break;
            }
            let home = match Home::open(path, pin) {
                Ok(home) => Rc::new(home),
                Err(e) => {
                    self.partial |= pin.is_some() || e.kind() != io::ErrorKind::NotFound;
                    continue;
                }
            };
            if pin.is_some_and(|id| !visited.insert(id)) {
                continue;
            }
            if self.id == "cursor" {
                // Cursor exports lack event IDs. Never add overlapping files.
                match regular(&home.dir, OsStr::new("usage.csv"), None) {
                    Ok(file) => {
                        self.partial |= self.csv(file, files.deadline).is_err();
                        return;
                    }
                    Err(e) => self.partial |= e.kind() != io::ErrorKind::NotFound,
                }
                continue;
            }
            for dir in match self.id {
                "codex" => &["sessions", "archived_sessions"][..],
                "claude" => &["projects"],
                "pi" => &["sessions"],
                _ => return,
            } {
                self.collect(&home, Path::new(dir), 0, &mut files);
            }
        }
        files
            .files
            .sort_unstable_by(|a, b| (b.modified, &b.path).cmp(&(a.modified, &a.path)));
        // Device reports deliberately exclude account limit snapshots.
        // For the CLI, peek at limits only. Never aggregate partial tails.
        if self.id == "codex" && self.workspace.is_none() {
            for log in files
                .files
                .iter()
                .filter(|log| log.path.extension().is_some_and(|e| e == "jsonl"))
                .take(8)
            {
                if self.within_budget(&files) {
                    let _ = self.peek_limits(log, &files);
                }
            }
        }
        for log in std::mem::take(&mut files.files) {
            if files.raw.get() == 0 || !self.within_budget(&files) {
                self.partial = true;
                break;
            }
            if self.log(&log, &mut files).is_err() {
                self.partial = true;
            }
        }
    }

    fn peek_limits(&mut self, log: &Log, files: &Files) -> io::Result<()> {
        const TAIL: u64 = 256 * 1024;
        let mut file = log.open()?;
        file.seek(SeekFrom::Start(file.metadata()?.len().saturating_sub(TAIL)))?;
        let mut tail = Vec::new();
        Input {
            file,
            raw: &files.raw,
            deadline: files.deadline,
        }
        .take(TAIL)
        .read_to_end(&mut tail)?;
        for line in tail.split(|b| *b == b'\n') {
            if line.starts_with(b"{") && !IRRELEVANT.is_match(line) {
                self.recent_limit(line);
            }
        }
        Ok(())
    }

    fn within_budget(&mut self, files: &Files) -> bool {
        if files.remaining == 0
            || self.events.len() >= MAX_EVENTS
            || self.codex_counters.len() >= MAX_EVENTS
            || self.records.len() >= MAX_EVENTS
            || Instant::now() >= files.deadline
        {
            self.partial = true;
            return false;
        }
        true
    }

    fn collect(&mut self, home: &Rc<Home>, path: &Path, depth: u8, files: &mut Files) {
        if depth > 8 {
            self.partial = true;
            return;
        }
        let dir = match home.child(path) {
            Ok(dir) => dir,
            Err(e) => {
                self.partial |= depth > 0 || e.kind() != io::ErrorKind::NotFound;
                return;
            }
        };
        let Ok(entries) = Dir::read_from(&dir) else {
            self.partial = true;
            return;
        };
        // Codex date directories sort lexically by year, month and day.
        let mut subdirs = Vec::new();
        for entry in entries {
            if files.entries >= MAX_ENTRIES || !self.within_budget(files) {
                self.partial = true;
                break;
            }
            files.entries += 1;
            let Ok(entry) = entry else {
                self.partial = true;
                continue;
            };
            let name = OsStr::from_bytes(entry.file_name().to_bytes());
            if name.as_bytes().starts_with(b".") {
                continue;
            }
            let Ok(meta) = statat(&dir, name, AtFlags::SYMLINK_NOFOLLOW) else {
                self.partial = true;
                continue;
            };
            let kind = FileType::from_raw_mode(meta.st_mode);
            if kind == FileType::Directory {
                subdirs.push(path.join(name));
            } else if kind == FileType::Symlink {
                self.partial = true;
            } else if name.as_bytes().ends_with(b".jsonl")
                || name.as_bytes().ends_with(b".jsonl.zst")
            {
                if kind != FileType::RegularFile || meta.st_nlink != 1 || meta.st_dev != home.device
                {
                    self.partial = true;
                } else if meta.st_mtime >= self.start.unix_timestamp() {
                    files.files.push(Log {
                        home: Rc::clone(home),
                        path: path.join(name),
                        modified: meta.st_mtime,
                        inode: meta.st_ino,
                    });
                }
            }
        }
        subdirs.sort_unstable();
        for path in subdirs.into_iter().rev() {
            if files.entries >= MAX_ENTRIES || !self.within_budget(files) {
                self.partial = true;
                break;
            }
            self.collect(home, &path, depth + 1, files);
        }
    }

    fn log(&mut self, log: &Log, files: &mut Files) -> io::Result<()> {
        let file = Input {
            file: log.open()?,
            raw: &files.raw,
            deadline: files.deadline,
        };
        let input: Box<dyn Read + '_> = if log.path.extension().is_some_and(|ext| ext == "zst") {
            let mut decoder = zstd::Decoder::new(file)?;
            decoder.window_log_max(27)?;
            Box::new(decoder)
        } else {
            Box::new(file)
        };
        let mut input = BufReader::with_capacity(64 * 1024, input);
        let mut session = Session::default();
        let mut line = Vec::new();
        let mut skipping = false;
        while self.within_budget(files) {
            line.clear();
            let n = (&mut input)
                .take(MAX_LINE.min(files.remaining))
                .read_until(b'\n', &mut line)?;
            if n == 0 {
                break;
            }
            files.remaining -= n as u64;
            if skipping || n as u64 == MAX_LINE && !line.ends_with(b"\n") {
                self.partial = true;
                skipping = !line.ends_with(b"\n");
                continue;
            }
            if self.id == "codex" && IRRELEVANT.is_match(&line) {
                continue;
            }
            if session.parse(self, &line).is_none() {
                self.partial = true;
            }
        }
        Ok(())
    }

    pub(super) fn selected_cursor(&mut self, path: &Path) -> io::Result<()> {
        if !path.is_absolute()
            || !path
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("csv"))
        {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let dir = directory(path.parent().ok_or(io::ErrorKind::InvalidInput)?)?;
        self.csv(
            regular(
                &dir,
                path.file_name().ok_or(io::ErrorKind::InvalidInput)?,
                None,
            )?,
            Instant::now() + Duration::from_secs(4),
        )
    }

    fn csv(&mut self, file: File, deadline: Instant) -> io::Result<()> {
        // A single export avoids overlapping date ranges without event IDs.
        const CAP: u64 = 16 * 1024 * 1024;
        if file.metadata()?.len() > CAP {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let mut bytes = Vec::new();
        Input {
            file,
            raw: &Cell::new(CAP + 1),
            deadline,
        }
        .take(CAP + 1)
        .read_to_end(&mut bytes)?;
        if bytes.len() as u64 > CAP
            || bytes
                .split(|b| *b == b'\n')
                .any(|line| line.len() > 64 * 1024)
        {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let mut reader = csv::Reader::from_reader(bytes.as_slice());
        let header = reader.headers()?.clone();
        if header.len() > 100 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let mut valid = false;
        for (index, row) in reader.records().enumerate() {
            if index >= MAX_EVENTS || Instant::now() >= deadline {
                self.partial = true;
                break;
            }
            if row
                .ok()
                .and_then(|r| self.cursor(&header, &r, index))
                .is_some()
            {
                valid = true;
            } else {
                self.partial = true;
            }
        }
        if !valid {
            return Err(io::ErrorKind::InvalidData.into());
        }
        self.valid_export = true;
        Ok(())
    }
}
