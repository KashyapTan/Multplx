//! Observe exact native input on CLI routes without a verified control socket.
use super::*;
use multplx_domain::maintainer_override::sha256_text;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};

const ROUTE: &str = ".codex-idle-transcript.json";
const MAX_HEADER_BYTES: u64 = 64 * 1024;
const MAX_SCAN_BYTES: u64 = 8 * 1024 * 1024;
const DEGRADED: &str = "no verified Codex control socket or same-thread transcript; use one bounded foreground checkpoint recovery";

#[derive(Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Transcript {
    path: PathBuf,
    device: u64,
    inode: u64,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Binding {
    target: Target,
    transcript: Transcript,
}

#[derive(Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Evidence {
    start: u64,
    digest: String,
}

fn open(path: &Path) -> Result<(fs::File, fs::Metadata), String> {
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags((rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32)
        .open(path)
        .map_err(|error| error.to_string())?;
    let metadata = file.metadata().map_err(|error| error.to_string())?;
    if !metadata.is_file() || metadata.uid() != rustix::process::geteuid().as_raw() {
        return Err("Codex transcript must be an owned regular file".into());
    }
    Ok((file, metadata))
}

fn identify(target: &Target, path: &str) -> Result<Transcript, String> {
    let candidate = Path::new(path);
    if !candidate.is_absolute() {
        return Err("native transcript path must be absolute".into());
    }
    let path = fs::canonicalize(candidate).map_err(|error| error.to_string())?;
    if !path.starts_with(target.codex_home.join("sessions")) {
        return Err("native transcript is outside the bound CODEX_HOME sessions".into());
    }
    let (file, metadata) = open(&path)?;
    let mut header = Vec::new();
    BufReader::new(file)
        .take(MAX_HEADER_BYTES)
        .read_until(b'\n', &mut header)
        .map_err(|error| error.to_string())?;
    if header.last() != Some(&b'\n') {
        return Err("native transcript header is missing or too large".into());
    }
    let header: serde_json::Value =
        serde_json::from_slice(&header).map_err(|error| error.to_string())?;
    if header["type"] != "session_meta" || header["payload"]["id"].as_str() != Some(&target.thread)
    {
        return Err("native transcript header does not identify the exact Codex thread".into());
    }
    Ok(Transcript {
        path,
        device: metadata.dev(),
        inode: metadata.ino(),
    })
}

pub(super) fn establish(
    state: &Path,
    target: &Target,
    payload: &serde_json::Value,
) -> Result<(), String> {
    let Some(path) = payload["transcript_path"].as_str() else {
        return read(state, target)?.open().map(|_| ());
    };
    let transcript = identify(target, path).map_err(|error| format!("{DEGRADED}: {error}"))?;
    if let Ok(current) = read(state, target) {
        if current != transcript {
            return Err(format!(
                "{DEGRADED}: the native transcript identity changed"
            ));
        }
        return Ok(());
    }
    write_json(
        &state.join(ROUTE),
        &Binding {
            target: target.clone(),
            transcript,
        },
    )
}

pub(super) fn read(state: &Path, target: &Target) -> Result<Transcript, String> {
    let bytes = multplx_core::filesystem::read_bounded_regular(state.join(ROUTE), 64 * 1024)
        .map_err(|_| DEGRADED)?;
    let binding: Binding = serde_json::from_slice(&bytes).map_err(|_| DEGRADED)?;
    if &binding.target != target {
        return Err(DEGRADED.into());
    }
    Ok(binding.transcript)
}

pub(super) fn nonce() -> Result<String, String> {
    let mut bytes = [0_u8; 16];
    fs::File::open("/dev/urandom")
        .and_then(|mut random| random.read_exact(&mut bytes))
        .map_err(|error| format!("could not create a Codex wake proof: {error}"))?;
    Ok(format!("{:032x}", u128::from_be_bytes(bytes)))
}

impl Transcript {
    fn open(&self) -> Result<(fs::File, u64), String> {
        let (file, metadata) = open(&self.path)?;
        if metadata.dev() != self.device || metadata.ino() != self.inode {
            return Err("bound Codex transcript was replaced".into());
        }
        Ok((file, metadata.len()))
    }

    pub(super) fn start(&self, message: &str) -> Result<Evidence, String> {
        Ok(Evidence {
            start: self.open()?.1,
            digest: sha256_text(message),
        })
    }

    pub(super) fn consumed(&self, target: &Target, evidence: &Evidence) -> Result<bool, String> {
        let (mut file, end) = self.open()?;
        if end < evidence.start {
            return Err("bound Codex transcript was truncated".into());
        }
        file.seek(SeekFrom::Start(evidence.start))
            .map_err(|error| error.to_string())?;
        let mut stream = BufReader::new(file).take(MAX_SCAN_BYTES);
        let mut line = Vec::new();
        while stream
            .read_until(b'\n', &mut line)
            .map_err(|error| error.to_string())?
            != 0
        {
            if line.last() != Some(&b'\n') {
                break;
            }
            if let Ok(row) = serde_json::from_slice::<serde_json::Value>(&line)
                && native_input(&row, target)
                    .is_some_and(|text| sha256_text(text) == evidence.digest)
            {
                return Ok(true);
            }
            line.clear();
        }
        if stream.limit() == 0 {
            return Err(
                "exact Codex consumption was not observed within the transcript bound".into(),
            );
        }
        Ok(false)
    }
}

fn native_input<'a>(row: &'a serde_json::Value, target: &Target) -> Option<&'a str> {
    let payload = &row["payload"];
    let item = &payload["item"];
    let [content] = item["content"].as_array()?.as_slice() else {
        return None;
    };
    (row["type"] == "event_msg"
        && payload["type"] == "item_completed"
        && payload["thread_id"].as_str() == Some(&target.thread)
        && item["type"] == "UserMessage"
        && content["type"] == "text")
        .then(|| content["text"].as_str())
        .flatten()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn user(thread: &str, text: &str) -> serde_json::Value {
        serde_json::json!({
            "type": "event_msg",
            "payload": {
                "type": "item_completed",
                "thread_id": thread,
                "item": {
                    "type": "UserMessage",
                    "content": [{"type":"text", "text":text}],
                }
            }
        })
    }

    #[test]
    fn retirement_observes_only_a_complete_exact_native_input_after_submission() {
        use std::io::Write;
        let temp = tempfile::tempdir().unwrap();
        let home = fs::canonicalize(temp.path()).unwrap();
        let target = super::super::tests::target(&home);
        let sessions = home.join("sessions");
        fs::create_dir(&sessions).unwrap();
        let path = sessions.join("current.jsonl");
        let header = serde_json::json!({"type":"session_meta","payload":{"id":target.thread}});
        let exact = user(&target.thread, "isolated submission");
        fs::write(&path, format!("{header}\n{exact}\n")).unwrap();
        establish(&home, &target, &serde_json::json!({"transcript_path":path})).unwrap();
        let transcript = read(&home, &target).unwrap();
        let evidence = transcript.start("isolated submission").unwrap();
        assert!(!transcript.consumed(&target, &evidence).unwrap());

        let mut log = fs::OpenOptions::new().append(true).open(&path).unwrap();
        let mut tool = exact.clone();
        tool["payload"]["item"]["type"] = "ToolResult".into();
        writeln!(
            log,
            "{tool}\n{}\n{}",
            user("different-thread", "isolated submission"),
            user(&target.thread, "a different submission")
        )
        .unwrap();
        assert!(!transcript.consumed(&target, &evidence).unwrap());
        writeln!(log, "{exact}").unwrap();
        assert!(transcript.consumed(&target, &evidence).unwrap());
        let later = transcript.start("later input").unwrap();
        let later_row = user(&target.thread, "later input");
        write!(log, "{later_row}").unwrap();
        assert!(!transcript.consumed(&target, &later).unwrap());
        writeln!(log).unwrap();
        assert!(transcript.consumed(&target, &later).unwrap());

        fs::rename(&path, sessions.join("old.jsonl")).unwrap();
        fs::write(&path, format!("{header}\n{later_row}\n")).unwrap();
        assert!(
            transcript
                .consumed(&target, &later)
                .unwrap_err()
                .contains("replaced")
        );
        assert!(
            establish(&home, &target, &serde_json::json!({"transcript_path":path}))
                .unwrap_err()
                .contains("identity changed")
        );
        let mut other = target.clone();
        other.thread = "123e4567-e89b-12d3-a456-426614174005".into();
        assert!(read(&home, &other).is_err());
        assert!(
            establish(&home, &other, &serde_json::json!({"transcript_path":path}))
                .unwrap_err()
                .contains("exact Codex thread")
        );
    }
}
