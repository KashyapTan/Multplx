//! Exercise the real host, provider adapters and tool channels. Only the
//! provider process is scripted. Never inject activity, media or exit proof.
use super::*;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use sha2::{Digest, Sha256};

#[path = "results/recovery.rs"]
mod recovery;

fn events(lab: &Lab, name: &str) -> Vec<Value> {
    lab.events()
        .into_iter()
        .filter(|e| e["event"] == name)
        .map(|e| e["data"].clone())
        .collect()
}

fn session(lab: &Lab, provider: &str, permission: &str) -> Host {
    let mut host = if provider == "codex" {
        lab.mark("native-plugin");
        lab.adopt()
    } else {
        accounts::adopt(lab, provider)
    };
    let s = accounts::verified(&mut host, lab, provider);
    let mut choice = accounts::select(&s, provider);
    choice["permission"] = json!(permission);
    host.accept(choice.clone());
    if provider == "claude" {
        // Discovery alone is insufficient. The account's exact native
        // connector also needs an explicit assignment to this role.
        host.main(json!({"op":"refresh_usage","provider":provider,
            "account":choice["account"],"discovery":true}));
        let library = extensions::read(&mut host, json!({"kind":"library_list"}));
        let row = library["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["name"] == "fixture-connector" && row["native"]["provider"] == provider)
            .unwrap();
        assert_eq!(row["kind"], "connector");
        host.main(
            json!({"op":"settings","action":{"kind":"native_apply","choices":[{
                "id":row["id"],"revision":row["revision"],"providers":[provider],
                "roles":["orchestrator"],"enabled":true
            }]}}),
        );
    }
    assert_eq!(
        agent(&host.read("snapshot"), "main")["preferences"]["permission"],
        permission
    );
    assert!(lab.inputs().is_empty());
    host
}

fn messages(snapshot: &Value) -> &[Value] {
    agent(snapshot, "main")["messages"].as_array().unwrap()
}

fn tool<'a>(snapshot: &'a Value, id: &str, status: &str) -> &'a Value {
    activity(snapshot, id, status, "")
}

fn activity<'a>(snapshot: &'a Value, id: &str, status: &str, outcome: &str) -> &'a Value {
    let main = agent(snapshot, "main");
    let key = format!(
        "{}:tool:{id}",
        main["target"]["execution_id"].as_str().unwrap()
    );
    let mut rows = messages(snapshot).iter().filter(|row| row["id"] == key);
    let row = rows
        .next()
        .unwrap_or_else(|| panic!("missing activity {key}: {main}"));
    assert!(rows.next().is_none(), "duplicate activity {key}");
    assert_eq!(row["role"], "system");
    assert_eq!(row["status"], status);
    let label = match main["provider"].as_str().unwrap() {
        "codex" => "Integration tool",
        "claude" => "Workspace tool",
        "cursor" => "Tool call",
        _ => unreachable!(),
    };
    assert_eq!(row["text"], format!("{label}{outcome}"));
    row
}

fn reply(host: &mut Host, prompt: &str) -> Value {
    host.queue(prompt);
    let snapshot = host.idle();
    let answer = format!("Received: {prompt}");
    assert!(
        messages(&snapshot)
            .iter()
            .any(|row| row["role"] == "assistant"
                && row["status"] == "completed"
                && row["text"] == answer),
        "missing {answer}: {}",
        agent(&snapshot, "main")
    );
    assert_eq!(snapshot["questions"], json!([]));
    compact(&snapshot);
    snapshot
}

fn compact(snapshot: &Value) {
    let wire = snapshot.to_string();
    assert!(
        wire.len() < 128 * 1024,
        "expanded snapshot: {} bytes",
        wire.len()
    );
    for private in [
        "iVBORw0KGgo",
        "private-cell,125,87",
        "WlpaWlpaWlpa",
        "private-navigation",
        "private-output",
    ] {
        assert!(
            !wire.contains(private),
            "provider payload in public snapshot"
        );
    }
}

fn shown(snapshot: &Value) -> Vec<Value> {
    messages(snapshot)
        .iter()
        .filter(|row| row["role"] == "assistant")
        .flat_map(|row| row["images"].as_array().into_iter().flatten().cloned())
        .collect()
}

fn original(host: &mut Host, target: &Value, image: &Value) {
    let size = image["size"].as_u64().unwrap();
    let mut offset = 0;
    let mut hash = Sha256::new();
    while offset < size {
        let response = host.ask(json!({"op":"read_chat_image","target":target,
            "image_id":image["id"],"offset":offset}));
        assert_eq!(response["type"], "chat_image");
        assert_eq!(response["image_id"], image["id"]);
        assert_eq!(response["offset"], offset);
        assert_eq!(response["size"], size);
        assert_eq!(response["sha256"], image["sha256"]);
        let bytes = STANDARD.decode(response["data"].as_str().unwrap()).unwrap();
        assert!((1..=384 * 1024).contains(&bytes.len()));
        if offset == 0 {
            assert!(bytes.starts_with(b"\x89PNG\r\n\x1a\n"));
        }
        offset += bytes.len() as u64;
        hash.update(bytes);
    }
    assert_eq!(offset, size);
    assert_eq!(format!("{:x}", hash.finalize()), image["sha256"]);
}

fn large_results(provider: &str) {
    let lab = Lab::new();
    let mut host = session(&lab, provider, "full_access");
    let first = reply(&mut host, "controlled image results");
    let target = main_target(&first);
    let preview = &tool(&first, "navigation", "completed")["images"];
    let output = &tool(&first, "output", "completed")["images"];
    assert_eq!(preview.as_array().unwrap().len(), 1);
    assert_eq!(output.as_array().unwrap().len(), 2);
    assert_eq!(shown(&first), *output.as_array().unwrap());
    let sizes = events(&lab, "image-bytes");
    let hashes = events(&lab, "image-hashes");
    assert_eq!((sizes.len(), hashes.len()), (1, 1));
    assert!(sizes[0][1].as_u64().unwrap() > 1024 * 1024);
    for (i, image) in [&preview[0], &output[0], &output[1]]
        .into_iter()
        .enumerate()
    {
        assert!(image["id"].is_string());
        assert_eq!(image["size"], sizes[0][i]);
        assert_eq!(image["sha256"], hashes[0][i]);
        assert_eq!(image["mime"], "image/png");
        assert_eq!(image["saved"], false);
        original(&mut host, target, image);
    }
    assert_ne!(preview[0]["id"], output[0]["id"]);
    assert_ne!(preview[0]["id"], output[1]["id"]);
    assert_ne!(output[0]["id"], output[1]["id"]);
    if provider == "codex" {
        assert_eq!(events(&lab, "native-decision"), ["accept", "accept"]);
        let registrations = events(&lab, "native-status");
        assert!((1..=2).contains(&registrations.len()));
        assert!(registrations.iter().all(|id| id == "generic@local"));
    } else if provider == "claude" {
        assert_eq!(events(&lab, "native-decision"), ["allow", "allow"]);
    }
    host.main(json!({"op":"save_chat_image","image_id":output[0]["id"]}));
    let saved = host.read("snapshot");
    let retained = shown(&saved);
    assert_eq!(retained[0]["id"], output[0]["id"]);
    assert_eq!(retained[0]["saved"], true);
    assert_eq!(retained[1], output[1]);
    assert_eq!(agent(&saved, "main")["saved_images"], json!([retained[0]]));

    let data = reply(&mut host, "controlled dataset");
    assert!(tool(&data, "dataset", "completed")["images"].is_null());
    let malformed = reply(&mut host, "controlled invalid preview");
    let missing = activity(
        &malformed,
        "invalid-preview",
        "completed",
        " · Image unavailable",
    );
    assert!(missing["images"].is_null());
    assert_eq!(shown(&malformed), retained);
    let next = reply(&mut host, "after results");
    assert!(target["session_id"].is_string());
    for continued in [&data, &malformed, &next] {
        assert_eq!(main_target(continued)["session_id"], target["session_id"]);
    }
    assert_eq!(shown(&next), retained);
    host.quit();
    lab.no_children();

    let mut host = lab.launch();
    let restored = host.read("hello");
    compact(&restored);
    assert_ne!(main_target(&restored)["owner_id"], target["owner_id"]);
    assert_eq!(messages(&restored), messages(&next));
    assert_eq!(shown(&restored), retained);
    for image in &retained {
        original(&mut host, main_target(&restored), image);
    }
    let fresh = sessions::create(&mut host, &restored);
    for (op, mut request) in [
        ("read_chat_image", json!({"offset":0})),
        ("save_chat_image", json!({})),
    ] {
        request["op"] = json!(op);
        request["target"] = main_target(&fresh).clone();
        request["image_id"] = retained[0]["id"].clone();
        assert_ne!(host.reject(request)["code"], "invalid_request");
    }
    host.quit();
    lab.no_children();
    assert_eq!(
        lab.inputs(),
        [
            "controlled image results",
            "controlled dataset",
            "controlled invalid preview",
            "after results"
        ]
    );
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn codex_large_results() {
    large_results("codex");
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn claude_large_results() {
    large_results("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn cursor_large_results() {
    large_results("cursor");
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn native_consent_remains_mandatory() {
    for (provider, prompt, event, denial) in [
        (
            "codex",
            "Codex requires your input",
            "native-decision",
            "decline",
        ),
        (
            "claude",
            "mcp__fixture-connector__lookup",
            "native-decision",
            "deny",
        ),
        ("cursor", "Sample lookup", "permission", "deny"),
    ] {
        let lab = Lab::new();
        let mut host = session(&lab, provider, "full_access");
        host.queue("controlled native consent");
        accounts::decide(&mut host, "main", prompt, false);
        let done = host.idle();
        if provider == "codex" {
            tool(&done, "lookup", "declined");
        } else if provider == "claude" {
            tool(&done, "consent", "failed");
        }
        assert_eq!(events(&lab, event), [denial]);
        assert_eq!(lab.inputs(), ["controlled native consent"]);
        if provider == "claude" {
            // A native interactive card cannot be replaced by a yes/no prompt.
            let done = reply(&mut host, "controlled native interaction");
            tool(&done, "interaction", "failed");
            assert!(messages(&done).iter().any(|row| {
                row["role"] == "system"
                    && row["text"]
                        .as_str()
                        .is_some_and(|s| s.contains("Open Claude Code"))
            }));
            assert_eq!(events(&lab, event), ["deny", "deny"]);
            assert_eq!(
                lab.inputs(),
                ["controlled native consent", "controlled native interaction"]
            );
        }
        host.quit();
        lab.no_children();
    }
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn read_only_denies_an_ordinary_native_operation() {
    let lab = Lab::new();
    let mut host = session(&lab, "codex", "read_only");
    let done = reply(&mut host, "controlled native lookup");
    tool(&done, "lookup", "declined");
    assert_eq!(events(&lab, "native-decision"), ["decline"]);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn local_output_combines_explicit_results_and_markdown_without_duplicates() {
    let lab = Lab::new();
    lab.mark("local-images");
    let mut host = lab.connected();
    host.queue("controlled local output");
    let snapshot = host.idle();
    let hashes = events(&lab, "local-image");
    assert_eq!(hashes.len(), 3);
    let images = shown(&snapshot);
    assert_eq!(images.len(), 2);
    assert_eq!(images[0]["sha256"], hashes[0]);
    assert_eq!(images[1]["sha256"], hashes[1]);
    assert_ne!(images[0]["id"], images[1]["id"]);
    for image in &images {
        original(&mut host, main_target(&snapshot), image);
    }
    // Preserve the assistant's exact source, including the ordinary link
    // and fenced example. Neither should authorize a third file import.
    let text = "![Shown](sample.png)\n![New](render.png)\n[Open](context.png)\n```md\n![Ignored](context.png)\n```";
    assert!(
        messages(&snapshot)
            .iter()
            .any(|row| row["role"] == "assistant" && row["text"] == text)
    );
    assert!(!snapshot.to_string().contains(hashes[2].as_str().unwrap()));
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn scoped_native_calls_follow_the_grant_of_each_assignment() {
    let lab = Lab::new();
    let mut host = session(&lab, "codex", "full_access");
    let item = |id: &str, role: &str| {
        json!({
            "id":id,"name":id,"role":role,"provider":"codex","model":"fixture",
            "text":"controlled native lookup"
        })
    };
    host.main(
        json!({"op":"batch","items":[item("scope","coordinator"),item("reader","researcher")]}),
    );
    let complete = host.until(|s| {
        ["scope", "reader"].iter().all(|id| {
            find(s, id).is_some_and(|row| {
                row["state"] == "idle"
                    && row["preferences"]["permission"] == "full_access"
                    && row["messages"].as_array().unwrap().iter().any(|m| {
                        m["role"] == "assistant"
                            && m["text"] == "Received: controlled native lookup"
                    })
            })
        })
    });
    assert_eq!(complete["questions"], json!([]));
    assert_eq!(events(&lab, "native-decision"), ["accept", "accept"]);
    assert_eq!(
        events(&lab, "native-status"),
        ["generic@local", "generic@local"]
    );

    // The same operation in a newly restricted project worker needs a
    // separate decision. Do not inherit the parent's or a sibling's answer.
    host.main(json!({"op":"settings","action":{"kind":"save_permissions",
        "expected":"full_access","permission":"workspace_edit"}}));
    host.main(json!({"op":"add_project","path":project(&lab)}));
    let mut worker = item("editor", "implementer");
    worker["project_id"] = host.read("snapshot")["projects"][0]["id"].clone();
    host.main(json!({"op":"batch","items":[worker]}));
    accounts::decide(&mut host, "editor", "Workspace Edit", false);
    let done = host.until(|s| agent(s, "editor")["state"] == "idle");
    assert_eq!(
        agent(&done, "editor")["preferences"]["permission"],
        "workspace_edit"
    );
    assert_eq!(
        events(&lab, "native-decision"),
        ["accept", "accept", "decline"]
    );
    assert_eq!(lab.inputs(), ["controlled native lookup"; 3]);
    host.quit();
    lab.no_children();
}
