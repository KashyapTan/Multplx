//! A single, guarded submission to the primary terminal selected in Chat.
//! Submission proves an observed terminal echo, never a model response.
use super::{
    BackendName, BackendTarget, DirectoryLock, Duration, Path, PathBuf, ProcessIdentity,
    SubmitGuard, SubmitRequest, SystemProcessProbe, TmuxBackend, Value, ancestry_contains,
    answer_input::Screen, fs, json, owns_foreground, read_owned, same_directory,
};
use multplx_backend::harness_launch::primary_observation;
use multplx_core::composer::ComposerState;
use serde::Deserialize;
use std::{
    cell::Cell,
    os::unix::fs::{FileTypeExt, MetadataExt},
    sync::LazyLock,
};

const CHANGED: &str = "the selected primary session changed or could not be verified";
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Request {
    provider: String,
    session_id: String,
    generation: String,
    text: String,
}

impl Request {
    fn receipt(&self, status: &str) -> Value {
        json!({"schema":"mx-workspace-primary-send.v1", "provider":self.provider,
               "session_id":self.session_id, "generation":self.generation, "status":status})
    }
    fn ordinary_text(&self) -> bool {
        static UNSAFE: LazyLock<regex::Regex> = LazyLock::new(|| {
            regex::Regex::new(
                r"(?i)^[!/@#?]|\p{C}|\p{Zl}|\p{Zp}|\[pasted (text|image)|multplx_op:|\[mx-from-",
            )
            .unwrap()
        });
        !self.text.is_empty()
            && self.text.len() <= 512
            && self.text.trim() == self.text
            && !UNSAFE.is_match(&self.text)
    }
}

#[derive(PartialEq)]
struct Binding {
    route: Value,
    activity: Value,
    owner: ProcessIdentity,
}

impl Binding {
    fn records(root: &Path, request: &Request) -> Option<(Value, Value)> {
        let state = root.join("state");
        let route: Value = serde_json::from_str(
            &read_owned(&state.join("workspace-connection.json"), 16_384).ok()?,
        )
        .ok()?;
        let path = state.join(format!(".chat-activity-{}.json", request.provider));
        let activity: Value = serde_json::from_str(&read_owned(&path, 8192).ok()?).ok()?;
        Some((route, activity))
    }

    fn read(root: &Path, request: &Request, probe: &SystemProcessProbe) -> Option<Self> {
        let state = root.join("state");
        let (route, activity) = Self::records(root, request)?;
        let owner = &route["owner"];
        let pid = u32::try_from(owner["pid"].as_u64()?).ok()?;
        let started = owner["started"].as_str()?;
        if pid <= 1
            || started.is_empty()
            || request.generation != format!("{pid}:{started}")
            || route["schema"] != "mx-workspace-connection.v1"
            || route["harness"] != request.provider
            || route["home"] != root.to_str()?
            || route["state"] != state.to_str()?
            || activity["schema"] != "mx-chat-activity.v1"
            || activity["owner"] != *owner
            || activity["provider"] != request.provider
            || activity["home"] != route["home"]
            || activity["sessionID"] != request.session_id
            || read_owned(&state.join(".lock"), 32).ok()?.trim() != pid.to_string()
        {
            return None;
        }
        if request.provider == "claude" {
            let path = Path::new(activity["transcriptPath"].as_str()?);
            if !path.is_absolute()
                || path.file_name()? != format!("{}.jsonl", request.session_id).as_str()
            {
                return None;
            }
        }
        let owner = probe.launch_identity(pid).ok()?;
        let primary = primary_observation(root, &state);
        (primary["identity_verified"] == true && primary["provider"] == request.provider).then_some(
            Self {
                route,
                activity,
                owner,
            },
        )
    }
}

fn terminal(
    binding: &Binding,
    probe: &SystemProcessProbe,
) -> Option<(PathBuf, BackendTarget, u32)> {
    let route = &binding.route;
    let socket = PathBuf::from(route["tmux_socket"].as_str()?);
    let meta = fs::symlink_metadata(&socket).ok()?;
    let pane = route["pane"].as_str()?;
    let session = route["target"].as_str()?;
    if !socket.is_absolute()
        || !meta.file_type().is_socket()
        || meta.uid() != rustix::process::geteuid().as_raw()
        || session.is_empty()
        || !pane.strip_prefix('%')?.bytes().all(|b| b.is_ascii_digit())
        || pane.len() < 2
    {
        return None;
    }
    let pane = BackendTarget::new(BackendName::Tmux, pane, None).ok()?;
    let pid = TmuxBackend::system()
        .on_socket(&socket)
        .primary_pane_pid(&pane, session)
        .ok()?;
    ancestry_contains(binding.owner.pid, pid, probe).then_some((socket, pane, pid))
}

pub(super) fn send(root: &Path, request: &Request) -> Result<Value, String> {
    if !same_directory(root)
        || !same_directory(&root.join("state"))
        || std::env::var_os("MX_TASK_ID").is_some()
        || std::env::var_os("MX_REPORT_STATE_OVERRIDE").is_some()
        || std::env::var_os("MX_HOME").is_some_and(|home| Path::new(&home) != root)
        || std::env::var_os("MX_STATE_OVERRIDE")
            .is_some_and(|state| Path::new(&state) != root.join("state"))
        || !matches!(request.provider.as_str(), "claude" | "cursor")
        || request.session_id.is_empty()
        || request.session_id.len() > 128
        || !request
            .session_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
    {
        return Err(CHANGED.into());
    }
    let probe = SystemProcessProbe::default();
    let binding = Binding::read(root, request, &probe).ok_or(CHANGED)?;
    let manual = || request.receipt("manual");
    if binding.route["backend"] != "tmux" || !request.ordinary_text() {
        return Ok(manual());
    }
    let _lock = DirectoryLock::try_acquire(root.join("state/.primary-submit.lock"), &probe)
        .map_err(|_| "the primary terminal is already in use")?;
    let endpoint = terminal(&binding, &probe)
        .ok_or("the recorded primary pane no longer matches this conversation")?;
    let (socket, pane, _) = &endpoint;
    let backend = || TmuxBackend::system().on_socket(socket);
    let valid = || {
        Binding::read(root, request, &probe).as_ref() == Some(&binding)
            && terminal(&binding, &probe).as_ref() == Some(&endpoint)
            && owns_foreground(&binding.owner, &request.provider, &probe)
    };
    // A SessionStart hook can rotate the activity file even while the same
    // provider process is alive. Re-read it after each terminal capture.
    let screen = || {
        let frame = backend().input_screen(pane).ok()?;
        let (route, activity) = Binding::records(root, request)?;
        (route == binding.route && activity == binding.activity).then(|| Screen::from(frame))
    };
    let matches = |frame: &Screen, staged| frame.primary(&request.provider, &request.text, staged);
    let echoes = |frame: &Screen| frame.echoes(&request.provider, &request.text);
    if !valid() {
        return Err(CHANGED.into());
    }
    let Some(initial) = screen().filter(|frame| matches(frame, false)) else {
        return Ok(manual());
    };
    let baseline = echoes(&initial);
    let attempted = Cell::new(false);
    let result = backend().submit_guarded_paste(
        pane,
        SubmitRequest {
            text: &request.text,
            retries: 1,
            settle: Duration::from_millis(300),
            enter_delay: Duration::from_millis(250),
        },
        SubmitGuard {
            before_paste: &|| {
                let ready = valid()
                    && screen()
                        .is_some_and(|frame| matches(&frame, false) && echoes(&frame) == baseline);
                attempted.set(ready);
                ready
            },
            before_enter: &|| valid() && screen().is_some_and(|frame| matches(&frame, true)),
        },
    );
    if !attempted.get() {
        return if valid() {
            Ok(manual())
        } else {
            Err(CHANGED.into())
        };
    }
    // No retries or cleanup keystrokes. A failed paste may already have put
    // bytes in the user's draft, and Enter may already have been consumed.
    if matches!(result, Ok(ComposerState::Empty))
        && valid()
        && screen().is_some_and(|frame| echoes(&frame) > baseline && !matches(&frame, true))
    {
        return Ok(request.receipt("submitted"));
    }
    Ok(request.receipt("uncertain"))
}
