//! Disposable, input-free auth probe peers. Never use a user's CLI profile.
use multplx_host::owner::Guard;
use sha2::{Digest, Sha256};
use std::{fs, io::ErrorKind, path::Path, process::Command, time::Duration};
const GUARD: &str = env!("CARGO_BIN_EXE_multplx-host");

fn report(script: &str) -> Guard {
    let program = "/bin/sh";
    let digest = format!("{:x}", Sha256::digest(fs::read(program).unwrap()));
    let script = format!(r#"if IFS= read -r line || test -n "$line"; then exit 2; fi; {script}"#);
    let mut command = Command::new(program);
    command.current_dir("/").env_clear().args(["-c", &script]);
    Guard::spawn_verified_probe(Path::new(GUARD), command, &digest).unwrap()
}

#[test]
fn verified_probe_closes_input_without_interactive_authority() {
    let mut probe = report("printf bound");
    let process = probe.proof().clone();
    for result in [
        probe.ready(),
        probe.send(b"unexpected"),
        probe.send_stop(b"unexpected"),
        probe.close_stdin(),
    ] {
        assert_eq!(result.unwrap_err().kind(), ErrorKind::PermissionDenied);
    }
    let (exit, bytes) = probe
        .finish_probe(Duration::from_secs(3), || false)
        .unwrap();
    assert_eq!(exit.process, process);
    assert_eq!(exit.code, Some(0));
    assert!(exit.output_closed && !exit.escalated);
    assert_eq!(bytes, b"bound");
}

#[test]
fn account_reports_accept_eof_without_relaxing_stream_framing() {
    for end in ["", "\n"] {
        let output = format!("{{\n  \"ok\": true\n}}{end}");
        let command = format!("printf '%s' '{output}'; printf private >&2; exit 1");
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
            "/usr/bin/head -c 65537 /dev/zero",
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
