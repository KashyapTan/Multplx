use super::{Scan, records::Session};
use regex::bytes::Regex;
use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::LazyLock,
    time::{Duration, Instant, SystemTime},
};

const MAX_ENTRIES: usize = 32_768;
const MAX_EVENTS: usize = 250_000;
const MAX_LINE: u64 = 2 * 1024 * 1024;
const MAX_BYTES: u64 = 6 * 1024 * 1024 * 1024;

// Avoid parsing multi-megabyte prompt and tool output bodies in Codex logs.
// Match the outer record kind and first payload key only on the fast path.
// Unknown layouts still go through the regular parser.
static IRRELEVANT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
    r#"^\{"timestamp":"[^"]+","type":"(?:event_msg|response_item)","payload":\{"type":"(?:message|agent_message|agent_reasoning|user_message|function_call_output|custom_tool_call_output|reasoning|additional_tools)""#
).unwrap()
});

struct Files {
    entries: usize,
    files: Vec<(SystemTime, PathBuf)>,
    deadline: Instant,
    remaining: u64,
}

impl Scan {
    pub(super) fn read(&mut self, home: &Path) {
        if self.id == "cursor" {
            match regular(&home.join("usage.csv")) {
                Ok(file) => self.partial = self.csv(file).is_err() || self.partial,
                Err(e) => self.partial = e.kind() != io::ErrorKind::NotFound,
            }
            return;
        }
        let mut files = Files {
            entries: 0,
            files: vec![],
            deadline: Instant::now() + Duration::from_secs(if self.id == "codex" { 8 } else { 4 }),
            remaining: MAX_BYTES,
        };
        for dir in match self.id {
            "codex" => &["sessions", "archived_sessions"][..],
            "claude" => &["projects"],
            _ => &["sessions"],
        } {
            self.collect(&home.join(dir), 0, &mut files);
        }
        files.files.sort_unstable_by(|a, b| b.cmp(a));
        // A single very long active file can otherwise consume the scan budget
        // before we reach its newest limit snapshot. Never aggregate these tails.
        if self.id == "codex" {
            for (_, path) in files
                .files
                .iter()
                .filter(|(_, p)| p.extension().is_some_and(|e| e == "jsonl"))
                .take(8)
            {
                if self.within_budget(&files) {
                    let _ = self.peek_limits(path);
                }
            }
        }
        for (_, path) in std::mem::take(&mut files.files) {
            if !self.within_budget(&files) {
                break;
            }
            if self.log(&path, &mut files).is_err() {
                self.partial = true;
            }
        }
    }

    fn peek_limits(&mut self, path: &Path) -> io::Result<()> {
        const TAIL: u64 = 256 * 1024;
        let mut file = regular(path)?;
        file.seek(SeekFrom::Start(file.metadata()?.len().saturating_sub(TAIL)))?;
        let mut tail = Vec::new();
        file.take(TAIL).read_to_end(&mut tail)?;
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
            || Instant::now() >= files.deadline
        {
            self.partial = true;
            return false;
        }
        true
    }

    fn collect(&mut self, dir: &Path, depth: u8, files: &mut Files) {
        if depth > 8 || dir.is_symlink() {
            self.partial = true;
            return;
        }
        let entries = match fs::read_dir(dir) {
            Ok(entries) => entries,
            Err(e) => {
                self.partial |= e.kind() != io::ErrorKind::NotFound;
                return;
            }
        };
        // Codex date directories sort lexically by year, month and day.
        // Give them priority even when the directory budget runs out later.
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
            let Ok(kind) = entry.file_type() else {
                self.partial = true;
                continue;
            };
            let path = entry.path();
            if kind.is_dir() {
                subdirs.push(path);
            } else if kind.is_file()
                && entry
                    .file_name()
                    .to_str()
                    .is_some_and(|n| n.ends_with(".jsonl") || n.ends_with(".jsonl.zst"))
            {
                let Ok(modified) = entry.metadata().and_then(|m| m.modified()) else {
                    self.partial = true;
                    continue;
                };
                if modified >= self.start {
                    files.files.push((modified, path));
                }
            }
        }
        subdirs.sort_unstable();
        for path in subdirs.into_iter().rev() {
            if files.entries >= MAX_ENTRIES || !self.within_budget(files) {
                self.partial = true;
                break;
            }
            self.collect(&path, depth + 1, files);
        }
    }

    fn log(&mut self, path: &Path, files: &mut Files) -> io::Result<()> {
        let file = regular(path)?;
        let input: Box<dyn Read> = if path.extension().is_some_and(|ext| ext == "zst") {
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
        self.csv(regular(path)?)
    }

    fn csv(&mut self, file: File) -> io::Result<()> {
        // A single export avoids overlapping date ranges without event IDs.
        const CAP: u64 = 16 * 1024 * 1024;
        if file.metadata()?.len() > CAP {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let mut bytes = Vec::new();
        file.take(CAP + 1).read_to_end(&mut bytes)?;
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
            if index >= MAX_EVENTS {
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

fn regular(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags((rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(file)
}
