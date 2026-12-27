//! Synthetic provider peers only work in a controlled, disposable adoption.
//! No API requests, token files, inherited profiles or simulated host events.
use serde_json::{Value, json};
use std::{
    env,
    fs::{File, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    process,
};

pub struct Trace {
    pub controls: PathBuf,
    pub session: String,
    pub turn: String,
    _lease: File,
}

impl Trace {
    pub fn new(provider: &str) -> Self {
        let exe = env::current_exe().unwrap();
        let home = exe.ancestors().find(|p| p.ends_with("Workspace")).unwrap();
        let pool = home.join("artifacts/providers").join(provider);
        assert!(exe.starts_with(&pool));
        assert!(PathBuf::from(env::var_os("HOME").unwrap()).starts_with(home));
        let controls = home.parent().unwrap().join(".host-e2e");
        let meta = controls.symlink_metadata().unwrap();
        assert!(meta.is_dir() && meta.permissions().mode() & 0o077 == 0);
        let lease = File::create_new(controls.join(format!("live-{}", process::id()))).unwrap();
        lease.lock().unwrap();
        Self {
            controls,
            session: String::new(),
            turn: String::new(),
            _lease: lease,
        }
    }

    pub fn record(&self, event: &str, data: Value) {
        let mut log = OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.controls.join("events"))
            .unwrap();
        log.lock().unwrap();
        writeln!(
            log,
            "{}",
            json!({"event":event,"pid":process::id(),"session":self.session,
            "turn":self.turn,"data":data})
        )
        .unwrap();
    }

    pub fn email(&self) -> &'static str {
        if self.controls.join("changed-account").exists() {
            "changed@example.invalid"
        } else {
            "fixture@example.invalid"
        }
    }

    pub fn lose_tool(&self, id: &str) -> ! {
        self.record("tool-pending", json!(id));
        self.record("peer-loss", Value::Null);
        process::exit(1)
    }
}

/// A one-shot probe must receive EOF and no prompt. The guard only closes
/// this pipe after it has bound the still-running peer's process identity.
pub fn expect_probe_eof() {
    assert_eq!(
        io::stdin().read(&mut [0u8]).unwrap(),
        0,
        "unexpected probe input"
    );
}

pub fn read() -> Option<Value> {
    let mut line = String::new();
    (io::stdin().read_line(&mut line).unwrap() != 0).then(|| serde_json::from_str(&line).unwrap())
}

pub fn tool(text: &str) -> Option<(&'static str, Value)> {
    let delegate = |id: &str, role: &str, text: &str| {
        (
            "mx_delegate",
            json!({"items":[{"id":id,"name":id,"role":role,"text":text}]}),
        )
    };
    Some(match text {
        "delegate" => delegate("scope", "coordinator", "coordinate"),
        "coordinate" => delegate("leaf", "researcher", "question"),
        "question" => (
            "mx_ask",
            json!({"text":"Choose a date","choices":["Monday","Tuesday"]}),
        ),
        text if text.starts_with("Decision for ") => {
            let message = text
                .split_once("Reply using correlation ")
                .unwrap()
                .1
                .split_once(".\n")
                .unwrap()
                .0;
            (
                "mx_reply",
                json!({"answer_message_id":message,"text":"Decision understood"}),
            )
        }
        _ => return None,
    })
}
