//! Shared provider script. Every identifier, schema, lookup key and evidence
//! receipt comes from the provider's actual protocol exchange with the host.
use super::*;

pub(super) fn run(stage: &str, mut rpc: impl FnMut(&str, Value) -> (bool, Value)) -> String {
    let mut call = |name: &str, args: Value| {
        let (success, result) = rpc(name, args);
        assert!(success, "{name} failed: {result}");
        result
    };

    if let Some((id, role, text)) = match stage {
        "start" => Some(("scope", "coordinator", "assignment coordinate")),
        "coordinate" => Some(("leaf", "researcher", "assignment first")),
        "limited" => Some(("limited", "researcher", "library inventory")),
        _ => None,
    } {
        if stage == "coordinate" {
            // Full Access alone cannot make unassigned integrations visible.
            let view = call("mx_list_capabilities", json!({}));
            assert_eq!(view["permission"], "Full Access");
            assert_eq!(view["servers"], json!([]));
            assert_eq!(view["skills"], json!([]));
        }
        call(
            "mx_delegate",
            json!({"items":[{"id":id,"name":id,"role":role,"text":text}]}),
        );
        return format!("Delegated to {id}");
    }

    let view = call("mx_list_capabilities", json!({}));
    assert_eq!(view["permission"], "Full Access");
    let remote = &named(&view["servers"], "remote")["id"];
    let catalog = call("mx_list_mcp_tools", json!({"id":remote}));
    let request = |id: &Value, catalog: &Value, tool: &str, key: &str| {
        let schema = &named(&catalog["tools"], tool)["schema_digest"];
        json!({"id":id,"tool":tool,"schema_digest":schema,
            "arguments":json!({"key":key}).to_string()})
    };

    if stage == "review" {
        // A current server listing does not authorize another schema.
        // The bad request must fail before review or external execution.
        let mut stale = request(remote, &catalog, "confirm", "stale");
        stale["schema_digest"] = json!("0".repeat(64));
        let (success, result) = rpc("mx_call_mcp", stale);
        assert!(!success && result["code"] == "stale_tool", "{result}");
        for tool in ["confirm", "classify"] {
            let args = request(remote, &catalog, tool, "review-only");
            let (success, result) = rpc("mx_call_mcp", args);
            assert!(!success && result["code"] == "denied", "{result}");
        }
        return "Both calls declined".into();
    }

    assert!(matches!(stage, "first" | "resumed"));
    let skill = &named(&view["skills"], "guide-codex")["id"];
    let body = call("mx_read_skill", json!({"id":skill}));
    let reference = call(
        "mx_read_skill",
        json!({"id":skill,"reference":body["references"][0]}),
    );
    let key = format!("{stage}-{}", reference["text"].as_str().unwrap().trim());
    let local = &named(&view["servers"], "lookup-codex")["id"];
    let tools = call("mx_list_mcp_tools", json!({"id":local}));
    let result = call("mx_call_mcp", request(local, &tools, "lookup", &key));
    let mut report = result["content"][0]["text"].as_str().unwrap().to_owned();
    for suffix in ["one", "two"] {
        let args = request(remote, &catalog, "lookup", &format!("{key}-{suffix}"));
        let result = call("mx_call_mcp", args);
        report.push(' ');
        report.push_str(result["content"][0]["text"].as_str().unwrap());
    }
    if stage == "resumed" {
        let evidence = call(
            "mx_record_evidence",
            json!({"summary":"Checked both transports","artifact":report}),
        );
        call(
            "mx_report_status",
            json!({"status":"done","text":"Checked both transports",
                "evidence_id":evidence["evidence_id"]}),
        );
    }
    report
}
