//! Only compiled peers and disposable account profiles. A profile document
//! is user context, never part of an app contract or a durable host message.
use super::*;
use std::os::unix::fs::PermissionsExt;

const TEXT: &str = "PERSONAL-FIXTURE\nRésumé — 文\n";
fn read(h: &mut Host, source: &str) -> Value {
    let target = main_target(&h.read("snapshot")).clone();
    h.ask(json!({"op":"settings","target":target,"action":{"kind":"personal_instructions","auth_source":source}}))
}
fn document(h: &mut Host, source: &str) -> Value {
    let reply = read(h, source);
    assert_eq!(reply["type"], "settings", "{reply}");
    let value = &reply["value"];
    assert_eq!(value["auth_source"], source);
    assert_eq!(value["limit_bytes"], 65536);
    value.clone()
}
fn save(h: &mut Host, initial: &Value, text: &str) -> Value {
    json!({"op":"settings","target":main_target(&h.read("snapshot")),
        "action":{"kind":"save_personal_instructions","auth_source":initial["auth_source"],
            "expected":initial["revision"],"text":text}})
}

fn approve_guidance(h: &mut Host) {
    h.main(json!({"op":"connect","provider":"codex","auth_source":"cli","inherit_personal_instructions":true,
        "approve_codex_hooks":true,"approve_codex_workspace":true}));
}

pub(super) fn path(lab: &Lab, source: &str) -> PathBuf {
    let root = lab.path.join("Workspace/artifacts/providers/codex");
    root.join(if source == "cli" {
        "cli-profile"
    } else {
        "profile"
    })
    .join("AGENTS.md")
}

#[test]
#[ignore = "run host_e2e.sh with controlled profiles"]
fn shared_guidance_is_opt_in_and_remains_user_context_on_resume() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    let file = path(&lab, "cli");
    fs::DirBuilder::new()
        .mode(0o700)
        .create(file.parent().unwrap())
        .unwrap();
    fs::write(&file, TEXT).unwrap();
    assert_eq!(read(&mut h, "cli")["code"], "unavailable");
    let before = h.read("snapshot");
    let denied=h.reject(json!({"op":"connect","provider":"codex","auth_source":"cli","target":main_target(&before)}));
    assert_eq!(denied["code"], "invalid_state");
    assert!(lab.events().is_empty());
    approve_guidance(&mut h);
    h.select_model();
    assert_eq!(
        codex(&h.read("snapshot"))["personal_instructions_approved"],
        true
    );
    let doc = document(&mut h, "cli");
    assert_eq!(doc["text"], TEXT);
    assert_eq!(read(&mut h, "private")["code"], "unavailable");
    lab.mark("require-personal-source");
    h.queue("first");
    let initial = h.idle();
    h.quit();

    let mut h = lab.launch();
    let hello = h.read("hello");
    assert_eq!(codex(&hello)["personal_instructions_approved"], true);
    let old = save(&mut h, &doc, "stale");
    assert_eq!(h.reject(old)["code"], "conflict");
    let doc = document(&mut h, "cli");
    let action = save(&mut h, &doc, "PERSONAL-FIXTURE changed");
    h.accept(action);
    assert_eq!(
        fs::read_to_string(&file).unwrap(),
        "PERSONAL-FIXTURE changed"
    );
    lab.mark("assert-guidance-resume");
    h.queue("second");
    let second = h.idle();
    assert_eq!(
        main_target(&second)["session_id"],
        main_target(&initial)["session_id"]
    );
    assert!(!second.to_string().contains("PERSONAL-FIXTURE"));
    assert_eq!(lab.inputs(), ["first", "second"]);
    fs::remove_file(lab.controls.join("assert-guidance-resume")).unwrap();
    h.main(batch("worker"));
    let done = h.until(|s| {
        find(s, "leaf").is_some_and(|leaf| {
            leaf["state"] == "idle" && leaf["messages"].to_string().contains("Received: worker")
        })
    });
    assert!(!done.to_string().contains("PERSONAL-FIXTURE"));
    assert_eq!(lab.inputs(), ["first", "second", "worker"]);
    lab.mark("foreign-guidance");
    h.queue("held");
    let held = h.until(|s| agent(s, "main")["paused"] == true);
    assert_eq!(agent(&held, "main")["queue"][0]["text"], "held");
    assert_eq!(lab.inputs(), ["first", "second", "worker"]);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh with controlled profiles"]
fn cli_editor_is_bound_idempotent_and_never_writes_while_busy() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    approve_guidance(&mut h);
    h.select_model();
    let file = path(&lab, "cli");
    let absent = document(&mut h, "cli");
    assert_eq!(absent["exists"], false);
    assert_eq!(absent["text"], "");
    assert_eq!(absent["editable"], true);
    assert!(!file.exists());
    let mut action = save(&mut h, &absent, TEXT);
    action["id"] = json!("once");
    let saved = h.accept(action.clone());
    assert_eq!(saved["status"], "saved");
    assert!(!saved.to_string().contains("PERSONAL-FIXTURE"));
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(document(&mut h, "cli")["text"], TEXT);
    assert_eq!(
        codex(&h.read("snapshot"))["personal_instructions_approved"],
        true
    );
    fs::write(&file, "external").unwrap();
    assert_eq!(h.accept(action.clone()), saved);
    assert_eq!(fs::read_to_string(&file).unwrap(), "external");
    action["id"] = json!("later");
    assert_eq!(h.reject(action)["code"], "conflict");
    h.queue("wait");
    h.busy();
    let busy = document(&mut h, "cli");
    assert_eq!(busy["editable"], false);
    let write = save(&mut h, &busy, "no");
    assert_eq!(h.reject(write)["code"], "busy");
    lab.mark("finish-wait");
    h.idle();
    let initial = document(&mut h, "cli");
    let clear = save(&mut h, &initial, "");
    h.accept(clear);
    assert_eq!(fs::read_to_string(&file).unwrap(), "");
    fs::set_permissions(&file, fs::Permissions::from_mode(0o400)).unwrap();
    let readonly = document(&mut h, "cli");
    assert_eq!(readonly["editable"], false);
    let denied = save(&mut h, &readonly, "forbidden");
    assert_eq!(h.reject(denied)["code"], "unsafe");
    fs::write(file.with_file_name("AGENTS.override.md"), "do not return").unwrap();
    let denied = read(&mut h, "cli");
    assert_eq!(denied["code"], "unsafe");
    assert!(!denied.to_string().contains("do not return"));
    // The single-document editor refuses overrides. An approved CLI can
    // still report the native override as user context without exposing it.
    lab.mark("native-override-guidance");
    h.queue("override");
    let done = h.idle();
    assert!(!done.to_string().contains("do not return"));
    assert_eq!(lab.inputs(), ["wait", "override"]);
    h.quit();
}

#[test]
#[ignore = "run host_e2e.sh with controlled profiles"]
fn preexisting_cli_works_without_a_file_and_requires_consent_for_new_guidance() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    h.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    h.select_model();
    h.quit();

    let mut h = lab.launch();
    let hello = h.read("hello");
    let account = &codex(&hello)["account"];
    assert_eq!(codex(&hello)["state"], "connected");
    assert!(codex(&hello)["personal_instructions_approved"].is_null());
    assert_eq!(read(&mut h, "cli")["code"], "unavailable");
    h.queue("first");
    let idle = h.idle();
    let file = path(&lab, "cli");
    fs::write(&file, TEXT).unwrap();
    let count = lab.events().len();
    h.queue("kept");
    let blocked = h.until(|s| agent(s, "main")["paused"] == true);
    assert_eq!(agent(&blocked, "main")["queue"][0]["text"], "kept");
    assert_eq!(codex(&blocked)["state"], "verification_required");
    assert_eq!(count, lab.events().len());
    h.main(json!({"op":"disconnect","provider":"codex","account":account}));
    assert_eq!(read(&mut h, "cli")["code"], "unavailable");
    approve_guidance(&mut h);
    let restored = h.until(|s| codex(s)["state"] == "connected");
    assert_eq!(codex(&restored)["account"], *account);
    assert_eq!(agent(&restored, "main")["paused"], true);
    assert_eq!(lab.inputs(), ["first"]);
    h.main(json!({"op":"resume","account":account}));
    let done = h.idle();
    assert_eq!(
        main_target(&done)["session_id"],
        main_target(&idle)["session_id"]
    );
    assert_eq!(lab.inputs(), ["first", "kept"]);
    h.quit();
}

#[test]
#[ignore = "run host_e2e.sh with controlled profiles"]
fn private_documents_stay_inaccessible_and_reconnecting_invalidates_edits() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    let private = path(&lab, "private");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(private.parent().unwrap())
        .unwrap();
    fs::write(&private, "retained private instructions").unwrap();
    for source in ["cli", "private"] {
        assert_eq!(read(&mut h, source)["code"], "unavailable");
    }
    assert!(lab.events().is_empty());
    approve_guidance(&mut h);
    h.select_model();
    let initial = document(&mut h, "cli");
    assert!(!initial["exists"].as_bool().unwrap());
    let mut impostor = initial.clone();
    impostor["auth_source"] = json!("private");
    let forbidden = save(&mut h, &impostor, "must not write");
    assert_eq!(h.reject(forbidden)["code"], "unavailable");
    let action = save(&mut h, &initial, TEXT);
    h.accept(action);
    let old = document(&mut h, "cli");
    let current = h.read("snapshot");
    h.main(json!({"op":"disconnect","provider":"codex","account":codex(&current)["account"]}));
    let detached = save(&mut h, &old, "must not write");
    assert_eq!(h.reject(detached)["code"], "unavailable");
    approve_guidance(&mut h);
    h.until(|s| codex(s)["state"] == "connected");
    let stale = save(&mut h, &old, "replaced");
    assert_eq!(h.reject(stale)["code"], "conflict");
    let current = document(&mut h, "cli");
    assert_eq!(current["text"], TEXT);
    let action = save(&mut h, &current, TEXT);
    h.accept(action);
    assert_eq!(
        codex(&h.read("snapshot"))["personal_instructions_approved"],
        true
    );
    let image = fs::read_to_string(lab.path.join("Workspace/host.state")).unwrap();
    assert!(!image.contains("PERSONAL-FIXTURE"));
    assert!(!image.contains("retained private instructions"));
    assert_eq!(
        fs::read_to_string(private).unwrap(),
        "retained private instructions"
    );
    assert!(lab.inputs().is_empty());
    h.quit();
}
