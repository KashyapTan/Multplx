use super::*;
use crate::protocol::{HistoryProvider::*, PersonalText, SettingsAction::*};
use std::fs;

const CODEX: &str = r#"{"type":"session_meta","payload":{"id":"abc","cwd":"/work/invoices","base_instructions":"internal"}}
{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"internal"}]}}
{"type":"event_msg","payload":{"type":"user_message","message":"Find my invoice"}}
{"type":"event_msg","payload":{"type":"agent_reasoning","text":"internal"}}
{"type":"response_item","payload":{"type":"function_call_output","output":"internal"}}
{"type":"event_msg","payload":{"type":"agent_message","message":"Invoice in Reykjavík"}}
{"type":"event_msg","payload":{"type":"user_message","message":"Authorization: Bearer internal"}}
"#;

#[test]
fn only_displays_human_and_assistant_messages() {
    let claude = r#"{"type":"user","isMeta":true,"cwd":"internal","sessionId":"hidden","message":{"role":"user","content":"internal"}}
{"type":"user","sessionId":"c","cwd":"/work/invoices","message":{"role":"user","content":"Find my invoice"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"internal"},{"type":"tool_use","name":"internal"},{"type":"text","text":"Invoice in Reykjavík"}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"internal"}]}}
{"type":"user","isSidechain":true,"message":{"content":"internal"}}
{"type":"user","message":{"content":"<local-command-stdout>internal"}}
{"type":"user","message":{"content":"sk-internal"}}
"#;
    let cursor = r#"{"type":"tool_call","cwd":"internal","session_id":"hidden"}
{"role":"user","message":{"content":[{"type":"text","text":"Find my invoice"}]}}
{"role":"assistant","message":{"content":[{"type":"text","text":"Invoice in Reykjavík"},{"type":"tool_call","text":"internal"}]}}
{"type":"tool_call","message":{"role":"assistant","content":"internal"}}
{"type":"assistant","session_id":"b","message":{"role":"assistant","content":[{"type":"text","text":"password=internal"}]}}
{"type":"result","result":"internal"}
"#;
    for (provider, source) in [(Codex, CODEX), (Claude, claude), (Cursor, cursor)] {
        let chat = parse::transcript(provider, source.as_bytes()).unwrap();
        assert_eq!(chat.messages.len(), 3);
        assert!(chat.messages[0].user);
        assert!(!chat.messages[1].user);
        assert_eq!(chat.messages[0].text, "Find my invoice");
        assert_eq!(chat.messages[1].text, "Invoice in Reykjavík");
        assert_eq!(chat.messages[2].text, "[Possible secret hidden]");
        assert!(!json!(chat).to_string().contains("internal"));
    }
}

#[test]
fn selection_drift_and_unsafe_sources_never_save() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap().join("workspace");
    crate::store::private_directory(&root).unwrap();
    let src = root.join("rollout.jsonl");
    fs::write(&src, CODEX).unwrap();
    let path = src.to_str().unwrap().to_owned();
    let review = HistoryReview {
        provider: Codex,
        path: path.clone(),
    };
    let call = |a: &SettingsAction| {
        super::super::execute(&root, &root.join("artifacts/providers"), &[], a)
    };
    let list = HistoryList {
        query: PersonalText(String::new()),
    };
    assert!(review.is_read() && list.is_read());
    assert_eq!(call(&list).unwrap()["rows"], json!([]));
    let preview = call(&review).unwrap();
    assert_eq!(preview["chat"]["project"], "/work/invoices");
    assert!(!root.join("artifacts").exists());
    let digest = preview["digest"].as_str().unwrap().to_string();
    let save = HistoryImport {
        provider: Codex,
        path: path.clone(),
        digest: digest.clone(),
    };
    assert!(!save.is_read());
    fs::write(&src, CODEX.replace("invoice", "changed")).unwrap();
    assert_eq!(call(&save).unwrap_err(), CHANGED);
    assert_eq!(call(&list).unwrap()["rows"], json!([]));
    fs::write(&src, CODEX).unwrap();
    let link = root.join("link.jsonl");
    std::os::unix::fs::symlink(&src, &link).unwrap();
    assert!(source(Codex, &link).is_err());
    fs::remove_file(&link).unwrap();
    fs::hard_link(&src, &link).unwrap();
    assert!(call(&save).is_err());
    fs::remove_file(&link).unwrap();
    call(&save).unwrap();
    call(&save).unwrap();
    assert_eq!(fs::read_to_string(&src).unwrap(), CODEX);
    fs::remove_file(&src).unwrap();
    assert_eq!(call(&list).unwrap()["rows"].as_array().unwrap().len(), 1);
    let results = |q: &str| {
        call(&HistoryList {
            query: PersonalText(q.into()),
        })
        .unwrap()
    };
    assert_eq!(results("REYKJAVÍK")["rows"][0]["digest"], digest);
    assert_eq!(results("internal")["rows"], json!([]));
    let read = HistoryRead {
        digest: digest.clone(),
    };
    assert!(read.is_read());
    assert_eq!(call(&read).unwrap(), preview["chat"]);
    let archived = root.join("artifacts/settings/history").join(&digest);
    assert_eq!(fs::metadata(&archived).unwrap().mode() & 0o777, 0o600);
    assert!(!fs::read_to_string(&archived).unwrap().contains("internal"));
    let remove = HistoryRemove { digest };
    assert!(!remove.is_read());
    call(&remove).unwrap();
    assert!(!archived.exists());
    assert_eq!(call(&list).unwrap()["rows"], json!([]));
    assert!(call(&read).is_err());
    assert!(
        call(&HistoryRemove {
            digest: "../config".into()
        })
        .is_err()
    );
}

#[test]
fn unsupported_ambiguous_and_oversize_inputs_fail_closed() {
    assert!(parse::transcript(Claude, CODEX.as_bytes()).is_err());
    assert!(parse::transcript(Cursor, b"unsupported").is_err());
    let mixed = format!("{}{}", CODEX, CODEX.replace("abc", "def"));
    assert!(parse::transcript(Codex, mixed.as_bytes()).is_err());
    let too_long = CODEX.replace("Find my invoice", &"a".repeat(MAX_CHAT as usize));
    assert!(parse::transcript(Codex, too_long.as_bytes()).is_err());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let large = root.join("too-big.jsonl");
    File::create(&large)
        .unwrap()
        .set_len(MAX_SOURCE + 1)
        .unwrap();
    assert!(source(Codex, &large).is_err());
    let dir = private_directory_handle(&root.join("history"), true).unwrap();
    let id = hash(b"[]");
    fs::write(root.join("history").join(&id), b"changed").unwrap();
    assert!(read(&dir, &id).is_err());
    assert!(save(&dir, &id, b"[]").is_err());
}
