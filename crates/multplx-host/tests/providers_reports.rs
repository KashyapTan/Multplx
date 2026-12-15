//! Disposable, input-free auth probe peers. Never use a user's CLI profile.
use multplx_host::owner::Guard;
use std::{io::ErrorKind, path::Path, process::Command, time::Duration};
const GUARD: &str = env!("CARGO_BIN_EXE_multplx-host");

fn report(script: &str) -> Guard {
    let mut command = Command::new("/bin/sh");
    command.current_dir("/").env_clear().args(["-c", script]);
    Guard::spawn_with(Path::new(GUARD), command).unwrap()
}

#[test]
fn account_reports_accept_eof_without_relaxing_stream_framing() {
    for end in ["", "\n"] {
        let output = format!("{{\n  \"ok\": true\n}}{end}");
        let command = format!("sleep 0.1; printf '%s' '{output}'; printf private >&2; exit 1");
        let (exit, bytes) = report(&command)
            .finish_probe(Duration::from_secs(3), || false)
            .unwrap();
        assert_eq!(exit.code, Some(1));
        assert_eq!(bytes, output.as_bytes());
    }
}

#[test]
fn invalid_or_cancelled_reports_never_return_partial_bytes() {
    for (script, timeout, cancel, kind) in [
        (
            "sleep 0.1; /usr/bin/head -c 65537 /dev/zero",
            3000,
            false,
            ErrorKind::InvalidData,
        ),
        ("sleep 0.3", 20, false, ErrorKind::TimedOut),
        ("sleep 0.3", 3000, true, ErrorKind::Interrupted),
    ] {
        let response = report(script).finish_probe(Duration::from_millis(timeout), || cancel);
        assert_eq!(response.err().unwrap().kind(), kind);
    }
}
