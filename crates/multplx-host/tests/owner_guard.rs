//! Real private pipes and controlled child processes only.
use std::path::Path;

use std::io::{self, BufRead, ErrorKind, Read, Write};
use std::process::{self, Command, Stdio};
use std::sync::{Arc, atomic::AtomicBool};
use std::time::{Duration, Instant};
use std::{env, fs, thread};

use multplx_core::process::SystemProcessProbe;
use multplx_host::owner::Guard;
use sha2::{Digest, Sha256};

const MAX: usize = 1 << 20;
const TIMEOUT: Duration = Duration::from_secs(3);

fn binary() -> &'static Path {
    Path::new(env!("CARGO_BIN_EXE_multplx-host"))
}
fn cat() -> Command {
    let mut cmd = Command::new("/bin/cat");
    cmd.current_dir("/").env_clear();
    cmd
}

#[test]
fn ready_gate_and_park() {
    let mut guard = Guard::spawn_with(binary(), cat()).unwrap();
    assert_eq!(
        guard.send(b"first").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    guard.ready().unwrap();
    guard.send(b"second").unwrap();
    assert_eq!(
        guard.recv(Duration::from_secs(1)).unwrap().unwrap(),
        b"second"
    );
    let status = guard.park().unwrap();
    assert_eq!(status.process, *guard.proof());
    assert_eq!(status.code, Some(0));
    assert!(status.output_closed);
    assert_eq!(guard.stop().unwrap(), status);
}

fn peer(role: &str, dir: &Path) -> Command {
    peer_at(&env::current_exe().unwrap(), role, dir)
}

fn peer_at(image: &Path, role: &str, dir: &Path) -> Command {
    let mut cmd = Command::new(image);
    cmd.args(["--exact", "owner_loss", "--nocapture", "--quiet"])
        .env_clear()
        .env("MULTPLX_GUARD_TEST_ROLE", role)
        .current_dir(dir);
    cmd
}

fn opened(role: &str, dir: &Path) -> Guard {
    let mut guard = Guard::spawn_with(binary(), peer(role, dir)).unwrap();
    guard.ready().unwrap();
    await_peer(&mut guard);
    guard
}

fn await_peer(guard: &mut Guard) {
    // Discard only the Rust test harness prologue in this fixture.
    for _ in 0..6 {
        if guard.recv(TIMEOUT).unwrap().unwrap() == b"peer-ready" {
            return;
        }
    }
    panic!("test peer never acknowledged startup")
}

fn wait_file(path: &Path) {
    let start = Instant::now();
    while !path.is_file() {
        assert!(start.elapsed() < TIMEOUT, "missing {}", path.display());
        thread::sleep(Duration::from_millis(10));
    }
}

// Invoke this test recursively as several controlled peers. No external
// language interpreter, terminal, shell or provider enters the process tree.
#[test]
fn owner_loss() {
    match env::var("MULTPLX_GUARD_TEST_ROLE").as_deref() {
        Ok("host") => {
            let _guard = opened("eof", &env::current_dir().unwrap());
            process::exit(23); // Abrupt host exit, bypassing all Drops.
        }
        Ok("stubborn") => {
            signal_hook::flag::register(
                signal_hook::consts::SIGTERM,
                Arc::new(AtomicBool::new(false)),
            )
            .unwrap();
            println!("peer-ready");
            thread::sleep(Duration::from_secs(10));
        }
        Ok("eof" | "orphan") => {
            assert!(env::var_os("LLVM_PROFILE_FILE").is_none());
            assert!(env::var_os("MULTPLX_GUARD_ONLY").is_none());
            if env::var("MULTPLX_GUARD_TEST_ROLE").unwrap() == "orphan" {
                // Keep only provider stdout alive after the direct child
                // exits. The guard must never signal this separate session.
                let mut escaped = peer("escaped", &env::current_dir().unwrap());
                drop(escaped.stdin(Stdio::null()).spawn().unwrap());
                wait_file(Path::new("escaped-live"));
            }
            println!("peer-ready");
            let mut input = vec![];
            io::stdin().read_to_end(&mut input).unwrap();
            fs::write("eof", &input).unwrap();
            println!("late-report");
        }
        Ok("escaped") => {
            rustix::process::setsid().unwrap();
            fs::write("escaped-live", b"").unwrap();
            wait_file(Path::new("release"));
            fs::write("escaped-done", b"").unwrap();
        }
        Ok("echo") => {
            // The host must not read the provider pipe until its ready gate
            // opens. The pre-ready swap test observes this file instead.
            fs::write("echo-ready", b"").unwrap();
            println!("peer-ready");
            io::copy(&mut io::stdin(), &mut io::stdout()).unwrap();
        }
        Ok("catalog-tail") => {
            let asset = "x".repeat(1024);
            let mut push = String::from(r#"{"method":"app/list/updated","params":{"data":["#);
            for i in 0..5600 {
                if i > 0 {
                    push.push(',');
                }
                push.push_str(&format!(r#"{{"id":"app-{i}","icon":"{asset}"}}"#));
            }
            push.push_str("]}}");
            println!("peer-ready");
            let mut request = String::new();
            io::stdin().read_line(&mut request).unwrap();
            assert_eq!(request.trim(), r#"{"id":4,"method":"app/list"}"#);
            println!(r#"{{"id":4,"result":{{"data":[]}}}}"#);
            println!("{push}");
            fs::write("tail-written", []).unwrap();
        }
        Ok("huge") => {
            println!("peer-ready");
            io::stdout().write_all(&vec![b'x'; MAX + 1]).unwrap();
        }
        Ok("split") => {
            println!("peer-ready");
            print!("first");
            io::stdout().flush().unwrap();
            let mut line = String::new();
            io::stdin().read_line(&mut line).unwrap();
            println!("-last");
        }
        _ => {
            let dir = tempfile::tempdir().unwrap();
            let status = peer("host", dir.path())
                .stdout(Stdio::null())
                .status()
                .unwrap();
            assert_eq!(status.code(), Some(23));
            wait_file(&dir.path().join("eof"));
            assert_eq!(fs::read(dir.path().join("eof")).unwrap(), b"");
            return;
        }
    }
    process::exit(0)
}

fn direct_guard(dir: &Path) -> process::Child {
    let mut command = Command::new(binary());
    command
        .arg("--execution-guard")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env_clear()
        .env("MULTPLX_GUARD_ONLY", "sentinel")
        .current_dir(dir);
    // Only this test starts a guard directly. Keep measurement out of the
    // launch specification and the provider's environment.
    if cfg!(debug_assertions)
        && option_env!("CARGO_LLVM_COV") == Some("1")
        && let Some(path) = env::var_os("LLVM_PROFILE_FILE")
    {
        command.env("LLVM_PROFILE_FILE", path);
    }
    let mut guard = command.spawn().unwrap();
    let peer = env::current_exe().unwrap();
    let spec = serde_json::json!({
        "executable":peer, "launch_id":"a".repeat(64),
        "digest":format!("{:x}", Sha256::digest(fs::read(&peer).unwrap())),
        "cwd":dir, "args":["--exact","owner_loss","--nocapture","--quiet"],
        "env":[["MULTPLX_GUARD_TEST_ROLE","eof"]]
    });
    writeln!(guard.stdin.as_mut().unwrap(), "{spec}").unwrap();
    // Wait for the peer before closing stdin so startup time cannot consume
    // the guard's shutdown grace period.
    assert!(
        io::BufReader::new(guard.stdout.as_mut().unwrap())
            .lines()
            .take(6)
            .any(|line| line.unwrap() == "peer-ready")
    );
    guard
}

#[test]
fn direct_guard_isolates_the_peer_and_rejects_unscoped_stop_frames() {
    let dir = tempfile::tempdir().unwrap();
    let mut guard = direct_guard(dir.path());
    let input = guard.stdin.as_mut().unwrap();
    writeln!(input, "!").unwrap();
    writeln!(input, "+ordinary").unwrap();
    writeln!(input, "-untrusted").unwrap();
    let interrupt = r#"{"id":1,"method":"turn/interrupt","params":{"threadId":"s","turnId":"t"}}"#;
    writeln!(input, "-{interrupt}").unwrap();
    let output = guard.wait_with_output().unwrap();
    assert!(output.status.success());
    let receipts: Vec<serde_json::Value> = serde_json::Deserializer::from_slice(&output.stderr)
        .into_iter()
        .collect::<Result<_, _>>()
        .unwrap();
    assert_eq!(receipts.len(), 6);
    let proof = &receipts[0]["Bound"];
    assert_eq!(proof["launch_id"], "a".repeat(64));
    assert_eq!(
        &receipts[1..5],
        ["Accepted", "Accepted", "Changed", "Accepted"]
    );
    assert_eq!(receipts[5]["Exited"]["process"], *proof);
    assert_eq!(receipts[5]["Exited"]["code"], 0);
    assert_eq!(
        fs::read_to_string(dir.path().join("eof")).unwrap(),
        format!("ordinary\n{interrupt}\n")
    );
}

#[test]
fn guard_death_does_not_fabricate_an_exit_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let mut guard = direct_guard(dir.path());
    let mut receipts = io::BufReader::new(guard.stderr.take().unwrap()).lines();
    assert!(receipts.next().unwrap().unwrap().contains("Bound"));
    guard.kill().unwrap();
    assert!(!guard.wait().unwrap().success());
    assert!(receipts.next().is_none());
    wait_file(&dir.path().join("eof"));
}

#[test]
fn catalog_tail_is_drained_while_waiting_for_verified_exit() {
    let dir = tempfile::tempdir().unwrap();
    let mut guard = opened("catalog-tail", dir.path());
    guard.send(br#"{"id":4,"method":"app/list"}"#).unwrap();
    assert_eq!(
        guard.recv(TIMEOUT).unwrap().unwrap(),
        br#"{"id":4,"result":{"data":[]}}"#
    );
    // The final reply has been delivered. The subsequent directory push
    // exceeds pipe capacity and must never be routed as another response.
    let proof = guard.stop().unwrap();
    assert!(proof.output_closed);
    assert_eq!(proof.process, *guard.proof());
    assert_eq!(proof.code, Some(0));
    assert!(dir.path().join("tail-written").exists());
    assert_eq!(guard.stop().unwrap(), proof);
}

#[test]
fn escaped_output_does_not_delay_exit_or_inherit_control() {
    let dir = tempfile::tempdir().unwrap();
    let mut guard = opened("orphan", dir.path());
    let proof = guard.stop().unwrap();
    assert_eq!(proof.code, Some(0));
    assert!(!proof.output_closed);
    assert!(dir.path().join("eof").exists());
    fs::write(dir.path().join("release"), b"").unwrap();
    wait_file(&dir.path().join("escaped-done"));
}

#[test]
fn stalled_reader_does_not_block_a_sibling_or_stop() {
    let dir = tempfile::tempdir().unwrap();
    let mut stalled = opened("stubborn", dir.path());
    let mut sibling = Guard::spawn_with(binary(), cat()).unwrap();
    sibling.ready().unwrap();
    let stalled = thread::spawn(move || {
        assert!(stalled.send(&vec![b'x'; MAX]).is_err());
        assert!(stalled.send(b"never replay").is_err());
        let exit = stalled.stop().unwrap();
        assert!(exit.escalated);
        assert_eq!(exit.signal, Some(signal_hook::consts::SIGKILL));
    });
    sibling.send(b"still alive").unwrap();
    assert_eq!(sibling.recv(TIMEOUT).unwrap().unwrap(), b"still alive");
    stalled.join().unwrap();
    sibling.send(b"after stop").unwrap();
    assert_eq!(sibling.recv(TIMEOUT).unwrap().unwrap(), b"after stop");
    assert_eq!(sibling.stop().unwrap().code, Some(0));
}

#[test]
fn close_preserves_late_report_and_exact_wait_status() {
    let dir = tempfile::tempdir().unwrap();
    let mut guard = opened("eof", dir.path());
    assert!(guard.try_exit().unwrap().is_none());
    guard.send(b"one").unwrap();
    guard.close_stdin().unwrap();
    assert!(guard.close_stdin().is_err());
    assert!(guard.send(b"two").is_err());
    assert_eq!(guard.recv(TIMEOUT).unwrap().unwrap(), b"late-report");
    assert_eq!(
        guard.recv(TIMEOUT).unwrap_err().kind(),
        ErrorKind::UnexpectedEof
    );
    assert_eq!(fs::read(dir.path().join("eof")).unwrap(), b"one\n");
    let proof = guard.try_exit().unwrap().unwrap();
    assert_eq!(proof.code, Some(0));
    assert_eq!(guard.stop().unwrap(), proof);
}

#[test]
fn slow_split_and_oversized_reports_are_bounded() {
    let dir = tempfile::tempdir().unwrap();
    let mut guard = opened("split", dir.path());
    assert_eq!(guard.recv(Duration::from_millis(30)).unwrap(), None);
    guard.send(b"release").unwrap();
    assert_eq!(guard.recv(TIMEOUT).unwrap().unwrap(), b"first-last");
    guard.stop().unwrap();
    let mut huge = opened("huge", dir.path());
    assert_eq!(
        huge.recv(TIMEOUT).unwrap_err().kind(),
        ErrorKind::FileTooLarge
    );
    assert!(huge.send(b"bad").is_err());
    huge.stop().unwrap();
}

#[test]
fn verified_digest_lifetimes_and_full_duplex_frames() {
    let digest = format!("{:x}", Sha256::digest(fs::read("/bin/cat").unwrap()));
    assert!(Guard::spawn_verified(binary(), cat(), "deadbeef").is_err());
    let mut guard = Guard::spawn_verified(binary(), cat(), &digest).unwrap();
    let proof = guard.proof();
    let kernel = SystemProcessProbe::default();
    assert_eq!(
        proof.guard_lifetime,
        kernel.launch_identity(proof.guard_pid).unwrap().marker
    );
    assert_eq!(
        proof.child_lifetime,
        kernel.launch_identity(proof.child_pid).unwrap().marker
    );
    assert_eq!(proof.launch_id.len(), 64);
    assert!(guard.recv(Duration::ZERO).is_err());
    assert!(guard.close_stdin().is_err());
    guard.ready().unwrap();
    assert!(guard.ready().is_err());
    assert!(guard.send(b"first\nsecond").is_err());
    assert!(guard.send(&[0xff]).is_err());
    assert!(guard.send(&vec![b'x'; MAX + 1]).is_err());
    let bytes = vec![b'x'; MAX];
    guard.send(&bytes).unwrap();
    assert_eq!(guard.recv(TIMEOUT).unwrap().unwrap().len(), MAX);
    guard.stop().unwrap();
    assert!(guard.send(b"stale").is_err());
}

// Use the controlled Rust peer even when launched through an alias named
// "provider". A multicall system utility can dispatch on argv[0], or share
// an inode with the intended replacement.
fn aliased_peer(dir: &Path) -> (Guard, std::path::PathBuf) {
    let image = dir.join("provider");
    std::os::unix::fs::symlink(env::current_exe().unwrap(), &image).unwrap();
    let guard = Guard::spawn_with(binary(), peer_at(&image, "echo", dir)).unwrap();
    assert_eq!(guard.proof().executable, image);
    wait_file(&dir.join("echo-ready"));
    (guard, image)
}

fn replace_link(image: &Path, target: &Path) {
    use std::os::unix::fs::{MetadataExt, symlink};
    let first = fs::metadata(image).unwrap();
    let next = fs::metadata(target).unwrap();
    assert_ne!((first.dev(), first.ino()), (next.dev(), next.ino()));
    fs::remove_file(image).unwrap();
    symlink(target, image).unwrap();
}

#[test]
fn changing_the_installation_before_ready_fences_the_gate() {
    let dir = tempfile::tempdir().unwrap();
    let (mut guard, image) = aliased_peer(dir.path());
    let initial = guard.proof().clone();
    replace_link(&image, binary());
    assert_eq!(
        guard.ready().unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    replace_link(&image, &env::current_exe().unwrap());
    assert_eq!(
        guard.ready().unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert_eq!(
        guard.send(b"never").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert!(guard.try_exit().unwrap().is_none());
    let exit = guard.stop().unwrap();
    assert_eq!(exit.process, initial);
    assert_eq!(exit.code, Some(0));
    assert!(!exit.escalated);
}

#[test]
fn changing_the_installation_fences_input_without_signalling_the_owned_peer() {
    let dir = tempfile::tempdir().unwrap();
    let (mut guard, image) = aliased_peer(dir.path());
    let initial = guard.proof().clone();
    guard.ready().unwrap();
    await_peer(&mut guard);
    guard.send(b"previous").unwrap();
    replace_link(&image, binary());
    assert_eq!(
        guard.send(b"after").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert_eq!(guard.recv(TIMEOUT).unwrap().unwrap(), b"previous");
    assert!(guard.recv(Duration::from_millis(20)).unwrap().is_none());
    assert!(guard.try_exit().unwrap().is_none());
    replace_link(&image, &env::current_exe().unwrap());
    assert_eq!(
        guard.send(b"reverted").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert!(guard.recv(Duration::from_millis(20)).unwrap().is_none());
    let exit = guard.stop().unwrap();
    assert_eq!(exit.process, initial);
    assert_eq!(exit.code, Some(0));
    assert!(!exit.escalated);
}

#[test]
fn moved_binary_can_only_interrupt_and_confirm_the_same_thread() {
    let dir = tempfile::tempdir().unwrap();
    let image = dir.path().join("provider");
    fs::copy(env::current_exe().unwrap(), &image).unwrap();
    let cmd = peer_at(&image, "echo", dir.path());
    let digest = format!("{:x}", Sha256::digest(fs::read(&image).unwrap()));
    let mut guard = Guard::spawn_verified(binary(), cmd, &digest).unwrap();
    guard.ready().unwrap();
    await_peer(&mut guard);
    guard.send(b"before").unwrap();
    assert_eq!(guard.recv(TIMEOUT).unwrap().unwrap(), b"before");
    let initial = guard.proof().clone();
    fs::rename(&image, dir.path().join("moved")).unwrap();
    // Equal contents at the old path still do not own the original pipe.
    fs::copy(env::current_exe().unwrap(), &image).unwrap();
    let interrupt = br#"{"id":1,"method":"turn/interrupt","params":{"threadId":"s","turnId":"t"}}"#;
    let read = br#"{"id":2,"method":"thread/read","params":{"threadId":"s"}}"#;
    let queue = br#"{"id":3,"method":"thread/queue/list","params":{"threadId":"s"}}"#;
    let background =
        br#"{"id":4,"method":"thread/backgroundTerminals/list","params":{"threadId":"s"}}"#;
    assert!(guard.send(interrupt).is_err());
    assert!(guard.send_stop(read).is_err());
    assert!(
        guard
            .send_stop(br#"{"id":1,"method":"turn/start","params":{"threadId":"s","turnId":"t"}}"#)
            .is_err()
    );
    assert!(guard.send_stop(br#"{"id":1,"method":"turn/interrupt","params":{"threadId":"s","turnId":"t","input":"unsafe"}}"#).is_err());
    guard.send_stop(interrupt).unwrap();
    assert!(guard.send_stop(interrupt).is_err());
    assert!(guard.send_stop(queue).is_err());
    assert!(
        guard
            .send_stop(br#"{"id":2,"method":"thread/read","params":{"threadId":"wrong"}}"#)
            .is_err()
    );
    guard.send_stop(read).unwrap();
    guard.send_stop(queue).unwrap();
    guard.send_stop(background).unwrap();
    assert!(guard.send_stop(read).is_err());
    assert!(guard.send(b"new effect").is_err());
    for frame in [interrupt.as_slice(), read, queue, background] {
        assert_eq!(guard.recv(TIMEOUT).unwrap().unwrap(), frame);
    }
    assert!(guard.recv(Duration::from_millis(20)).unwrap().is_none());
    let exit = guard.stop().unwrap();
    assert_eq!(exit.process, initial);
    assert_eq!(exit.code, Some(0));
}

#[test]
fn same_inode_retarget_of_multicall_alias_fences_input() {
    exercise_alias_swap(false);
}

#[test]
fn same_inode_retarget_of_ubuntu_hardlinked_utilities_fences_input() {
    exercise_alias_swap(true);
}

fn exercise_alias_swap(hardlinked: bool) {
    use std::os::unix::fs::{MetadataExt, symlink};
    let dir = tempfile::tempdir().unwrap();
    let image = dir.path().join("provider");
    let peer = env::current_exe().unwrap();
    // Ubuntu 26.04 packages the two utility names as symlinks to
    // different hard links of one executable. Use only the Rust peer.
    let coreutils = dir.path().join("coreutils");
    if hardlinked {
        fs::copy(&peer, &coreutils).unwrap();
    }
    for name in ["cat", "echo"] {
        let alias = dir.path().join(name);
        if hardlinked {
            let target = dir.path().join(format!("rust-{name}"));
            fs::hard_link(&coreutils, &target).unwrap();
            symlink(target, alias).unwrap();
        } else {
            symlink(&peer, alias).unwrap();
        }
    }
    symlink("cat", &image).unwrap();
    let mut guard = Guard::spawn_with(binary(), peer_at(&image, "echo", dir.path())).unwrap();
    guard.ready().unwrap();
    await_peer(&mut guard);
    guard.send(b"previous").unwrap();
    let original = image.canonicalize().unwrap();
    let before = fs::metadata(&image).unwrap();
    fs::remove_file(&image).unwrap();
    symlink("echo", &image).unwrap();
    let after = fs::metadata(&image).unwrap();
    assert_eq!((before.dev(), before.ino()), (after.dev(), after.ino()));
    assert_eq!(image.canonicalize().unwrap() != original, hardlinked);
    assert_eq!(
        guard.send(b"after").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert_eq!(guard.recv(TIMEOUT).unwrap().unwrap(), b"previous");
    fs::remove_file(&image).unwrap();
    symlink("cat", &image).unwrap();
    assert_eq!(
        guard.send(b"restored").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert!(guard.recv(Duration::from_millis(20)).unwrap().is_none());
    assert!(guard.try_exit().unwrap().is_none());
    let exit = guard.stop().unwrap();
    assert_eq!(exit.code, Some(0));
    assert!(!exit.escalated);
}

#[test]
fn same_inode_retarget_of_canonical_installation_fences_input() {
    use std::os::unix::fs::{MetadataExt, symlink};
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let bin = root.join("bin");
    let moved = root.join("old-bin");
    fs::create_dir(&bin).unwrap();
    let image = bin.join("provider");
    fs::copy(env::current_exe().unwrap(), &image).unwrap();
    assert_eq!(image.canonicalize().unwrap(), image);
    let before = fs::metadata(&image).unwrap();
    let digest = format!("{:x}", Sha256::digest(fs::read(&image).unwrap()));
    let cmd = peer_at(&image, "echo", &root);
    let mut guard = Guard::spawn_verified(binary(), cmd, &digest).unwrap();
    guard.ready().unwrap();
    await_peer(&mut guard);
    guard.send(b"previous").unwrap();
    // No change to the executable. Only its parent route is replaced.
    fs::rename(&bin, &moved).unwrap();
    symlink(&moved, &bin).unwrap();
    let after = fs::metadata(&image).unwrap();
    assert_eq!((before.dev(), before.ino()), (after.dev(), after.ino()));
    assert_ne!(image.canonicalize().unwrap(), image);
    assert_eq!(
        guard.send(b"after").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert_eq!(guard.recv(TIMEOUT).unwrap().unwrap(), b"previous");
    fs::remove_file(&bin).unwrap();
    fs::rename(&moved, &bin).unwrap();
    assert_eq!(
        guard.send(b"restored").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert!(guard.recv(Duration::from_millis(20)).unwrap().is_none());
    assert!(guard.try_exit().unwrap().is_none());
    let exit = guard.stop().unwrap();
    assert_eq!(exit.code, Some(0));
    assert!(!exit.escalated);
}

#[test]
fn missing_installation_requires_new_verified_launch_after_restoration() {
    let dir = tempfile::tempdir().unwrap();
    let image = dir.path().join("provider");
    let moved = dir.path().join("previous");
    fs::copy(env::current_exe().unwrap(), &image).unwrap();
    let digest = format!("{:x}", Sha256::digest(fs::read(&image).unwrap()));
    let start = || {
        let cmd = peer_at(&image, "echo", dir.path());
        let mut guard = Guard::spawn_verified(binary(), cmd, &digest).unwrap();
        guard.ready().unwrap();
        await_peer(&mut guard);
        guard
    };
    let mut guard = start();
    let first = guard.proof().clone();
    guard.send(b"ordinary").unwrap();
    assert_eq!(guard.recv(TIMEOUT).unwrap().unwrap(), b"ordinary");
    fs::rename(&image, &moved).unwrap();
    assert_eq!(
        guard.send(b"missing").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    fs::rename(&moved, &image).unwrap();
    assert_eq!(
        guard.send(b"restored").unwrap_err().kind(),
        ErrorKind::PermissionDenied
    );
    assert!(guard.recv(Duration::from_millis(20)).unwrap().is_none());
    let exit = guard.stop().unwrap();
    assert_eq!(exit.process, first);
    assert_eq!(exit.code, Some(0));
    let mut next = start();
    assert_ne!(next.proof().launch_id, first.launch_id);
    next.send(b"new request").unwrap();
    assert_eq!(next.recv(TIMEOUT).unwrap().unwrap(), b"new request");
    assert_eq!(next.stop().unwrap().code, Some(0));
}
