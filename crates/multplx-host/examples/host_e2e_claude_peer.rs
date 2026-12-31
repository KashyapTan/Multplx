//! One synthetic Claude status, login, or stream-json process per guarded launch.
#[path = "host_e2e/account.rs"]
mod account;

#[path = "host_e2e/library.rs"]
mod library;

use account::{Trace, read, tool};
use serde_json::{Value, json};
use std::{env, fs, path::PathBuf, process};

const MODEL: &str = "claude-sonnet-4-6";

fn main() {
    let mut trace = Trace::new("claude");
    library::check_environment(&trace.controls, "claude");
    let args: Vec<_> = env::args().skip(1).collect();
    let home = PathBuf::from(env::var_os("HOME").unwrap());
    assert!(env::var_os("CLAUDE_CONFIG_DIR").is_none());
    assert!(home.ends_with("cli-profile"));
    let profile = home.join(".claude");
    let signed_out = trace.controls.join("signed-out");
    let expired = trace.controls.join("expired");
    let enterprise = trace.controls.join("enterprise").exists();
    let plan = if enterprise {
        "enterprise"
    } else if trace.controls.join("team").exists() {
        "team"
    } else {
        "max"
    };
    if args == ["auth", "status", "--json"] {
        account::expect_probe_eof();
        trace.record("status", json!({"borrowed":true,"email":trace.email()}));
        if signed_out.exists() {
            println!(
                "{}",
                json!({"loggedIn":false,"authMethod":"none","configDirectory":profile})
            );
            process::exit(1);
        }
        let mut result = json!({"loggedIn":true,"configDirectory":profile,"apiProvider":"firstParty",
            "authMethod":"claude.ai","email":trace.email(),"orgId":"org001","orgName":"fixture","subscriptionType":plan});
        if expired.exists() {
            result["storedClaudeAiLogin"] = json!(true);
            result["loginExpiresAt"] = json!("2023-01-01T00:00:00Z");
        }
        println!("{result}");
        return;
    }
    if args == ["auth", "login"] {
        account::expect_probe_eof();
        trace.record("login", json!(true));
        if trace.controls.join("pause-login").exists() {
            std::thread::sleep(std::time::Duration::from_secs(30));
        }
        if !trace.controls.join("keep-signed-out").exists() {
            fs::remove_file(if expired.exists() {
                expired
            } else {
                signed_out
            })
            .unwrap();
        }
        return;
    }
    assert_eq!(args[0], "-p");
    assert!(!args.iter().any(|s| matches!(
        s.as_str(),
        "--safe-mode" | "--disable-slash-commands" | "--strict-mcp-config"
    )));
    let arg = |name: &str| {
        args.windows(2)
            .find(|p| p[0] == name)
            .map(|p| p[1].as_str())
    };

    let settings: Value = serde_json::from_str(arg("--settings").unwrap()).unwrap();
    let mode = arg("--permission-mode").unwrap();
    assert!(matches!(mode, "default" | "bypassPermissions"));
    let full_access = mode == "bypassPermissions";
    let prediction = trace.controls.join("predict-only").exists();
    if prediction {
        assert!(args.iter().any(|a| a == "--no-session-persistence"));
        assert!(!full_access && arg("--tools") == Some("") && arg("--resume").is_none());
    }
    assert_eq!(
        arg("--setting-sources"),
        (prediction || !full_access && !args.iter().any(|a| a == "--no-session-persistence"))
            .then_some("user")
    );
    for key in [
        "disableAllHooks",
        "disableClaudeAiConnectors",
        "autoMemoryEnabled",
    ] {
        assert!(settings.get(key).is_none());
    }
    let tools = arg("--tools").unwrap();
    if full_access {
        assert!(tools.split(',').any(|t| t == "Bash"));
        assert_eq!(settings["permissions"]["ask"], json!(["mcp__*"]));
    }
    let resume = arg("--resume");
    trace.session = resume
        .or_else(|| arg("--session-id"))
        .unwrap_or_default()
        .into();
    trace.record(
        if resume.is_some() { "resume" } else { "open" },
        json!(true),
    );
    if trace.session.is_empty() {
        assert!(!full_access && tools.is_empty());
    }
    let mut mcp = false;
    let mut waiting = false;
    let mut inventory = vec![];
    while let Some(v) = read() {
        let req = &v["request"];
        if v["type"] == "user" {
            assert_eq!(v["session_id"], trace.session);
            if waiting {
                assert_eq!(v["client_composed"], true);
                assert_eq!(v["priority"], "next");
                assert_eq!(v["origin"], json!({"kind":"human"}));
                let uuid = v["uuid"].as_str().unwrap();
                assert_ne!(trace.turn, uuid);
                let text = v["message"]["content"].as_str().unwrap();
                trace.record("turn/steer", json!(text));
                frame(
                    &trace,
                    json!({"type":"command_lifecycle","command_uuid":uuid,"state":"queued"}),
                );
                frame(
                    &trace,
                    json!({"type":"user","uuid":uuid,"isReplay":true,"message":v["message"]}),
                );
                frame(
                    &trace,
                    json!({"type":"command_lifecycle","command_uuid":uuid,"state":"started"}),
                );
                assistant(
                    &trace,
                    "reply",
                    json!({"type":"text","text":format!("Received: {text}")}),
                );
                frame(
                    &trace,
                    json!({"type":"command_lifecycle","command_uuid":uuid,"state":"completed"}),
                );
                finish(&trace, false, Some(uuid));
                waiting = false;
                continue;
            }
            trace.turn = v["uuid"].as_str().unwrap().to_owned();
            let text = v["message"]["content"].as_str().unwrap();
            let invoked = text == "/example check" && tools.split(',').any(|t| t == "Skill");
            let compact = text == "/compact" && v["client_composed"] == false;
            assert_eq!(v["client_composed"], !(invoked || compact));
            trace.record("selection", json!([arg("--model"), arg("--effort")]));
            trace.record("full_access", json!(full_access));
            if compact {
                assert!(
                    resume.is_some() && !mcp && !trace.controls.join("compact-shadowed").exists()
                );
                trace.record("compact", json!(true));
            } else {
                trace.record("input", json!(text));
            }
            lifecycle(&trace, "queued");
            lifecycle(&trace, "started");
            let servers = if mcp {
                json!([{"name":"multplx","source":"sdk","status":"connected"}])
            } else {
                json!([])
            };
            frame(
                &trace,
                json!({"type":"system","subtype":"init","model":MODEL,"cwd":env::current_dir().unwrap(),
                "user_message_uuids":[trace.turn],"permissionMode":mode,"tools":tools.split(',').filter(|s| !s.is_empty()).collect::<Vec<_>>(),"mcp_servers":servers,"claude_code_version":"2.1.332",
                "capabilities":["interrupt_receipt_v1","msg_lifecycle_v1","interrupt_cancel_queued_v1"]}),
            );
            if compact {
                compact_session(&trace);
                continue;
            }
            if text == "wait" {
                if trace.controls.join("observe-checkout").exists() {
                    trace.record("checkout", json!(env::current_dir().unwrap()));
                }
                waiting = true;
                continue;
            }
            if text == "quota after submission" {
                trace.record("quota", json!(true));
                frame(
                    &trace,
                    json!({"type":"rate_limit_event","rate_limit_info":{"status":"rejected"}}),
                );
                continue;
            }
            for (id, blocks) in
                library::images::results(text, |name, data| trace.record(name, data))
            {
                native_result(&trace, id, Some(blocks));
            }
            if text == "controlled native consent" {
                native_result(&trace, "consent", Some(vec![]));
            }
            if text == "controlled native interaction" {
                native_result(&trace, "interaction", Some(vec![]));
            }
            if text == "controlled lost tool" {
                native_result(&trace, "lost-call", None);
            }
            let mut sequence = 1;
            let answer = library::run(text, |name, args| {
                assert!(mcp);
                sequence += 1;
                // Exercise the SDK's ordinary permission callback even when
                // the effective mode permits automatic execution.
                let ask = !full_access || text.starts_with("assignment ");
                let result = use_tool(&trace, name, args, ask, sequence);
                if result.is_null() {
                    // The SDK can reject a foreign handle before tools/call.
                    assert_eq!(text, "controlled reference denied unrelated");
                    return (false, Value::Null);
                }
                (
                    result["isError"] == false,
                    serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap(),
                )
            })
            .unwrap_or_else(|| {
                if text.contains("Predict the next message")
                    && text.contains("completed_answer")
                    && text.contains("invoice testing")
                {
                    "How should we test the invoice totals?".to_string()
                } else {
                    format!("Received: {text}")
                }
            });
            if text == "/example check" {
                use_tool(
                    &trace,
                    "mcp__fixture-connector__lookup",
                    json!({"query":"test"}),
                    true,
                    2,
                );
            } else if let Some((name, args)) = tool(text) {
                assert!(mcp);
                let result = use_tool(&trace, name, args, !full_access, 2);
                assert_eq!(result["isError"], false, "{result}");
            } else if text == "permission" {
                use_tool(&trace, "Read", json!({"file_path":"fixture.txt"}), true, 2);
            }
            assistant(&trace, "reply", json!({"type":"text","text":answer}));
            let fixture = text.contains("suggestion fixture") || text == "Measure Claude usage.";
            let enabled = args.iter().any(|arg| arg == "--prompt-suggestions");
            if fixture {
                trace.record("suggestions_enabled", json!(enabled));
            }
            let before = text == "suggestion fixture before";
            if enabled && before {
                suggest(&trace);
            }
            if text == "Measure Claude usage." {
                measured_turn(&trace);
            } else {
                finish(&trace, false, None);
            }
            if enabled && fixture && !before && text != "suggestion fixture absent" {
                let delay = if text == "suggestion fixture late" {
                    3000
                } else {
                    120
                };
                std::thread::sleep(std::time::Duration::from_millis(delay));
                suggest(&trace);
            }
            continue;
        }
        assert_eq!(v["type"], "control_request");
        let response = match req["subtype"].as_str().unwrap() {
            "initialize" => {
                mcp = req["sdkMcpServers"] == json!(["multplx"]);
                json!({"claude_code_version":"2.1.332","current_permission_mode":mode,"session_state":"idle",
                    "capabilities":["get_usage_detached_v1"],
                    "account":{"apiProvider":"firstParty","tokenSource":"claude.ai","email":trace.email(),
                    "organization":"fixture","orgId":"org001","subscriptionType": if enterprise {"Claude Enterprise"} else {plan}},
                    "commands":[{"name":"example","builtin":false},
                        {"name":"compact","builtin":!trace.controls.join("compact-shadowed").exists()}],
                    "models":[{"value":"fixture","resolvedModel":MODEL,"supportedEffortLevels":["low","medium","high"]}]})
            }
            "get_settings" => {
                let mut response = json!({"applied":{"model":MODEL,"effort":arg("--effort"),"outsideFileToolReadsBlocked":!full_access,
                "outsideFileToolWritesBlocked":!full_access},"effective":settings,"sources":[{"source":"flagSettings","settings":settings}]});
                if profile.join("remote-settings.json").exists() {
                    let policy: Value = serde_json::from_slice(
                        &fs::read(profile.join("remote-settings.json")).unwrap(),
                    )
                    .unwrap();
                    for (key, value) in policy.as_object().unwrap() {
                        response["effective"][key] = value.clone();
                    }
                    response["sources"]
                        .as_array_mut()
                        .unwrap()
                        .push(json!({"source":"policySettings","settings":policy}));
                }
                response
            }
            "get_hooks_listing" if enterprise => {
                json!({"safeMode":{"managedHooksStillApply":true},"policy":{"policyHookCount":1},
                    "hooks":[{"event":"PreToolUse","source":"policySettings"}],"events":["PreToolUse"]})
            }
            "get_hooks_listing" => {
                json!({"safeMode":{"managedHooksStillApply":false},"policy":{"allDisabled":true,"policyHookCount":0},"hooks":[],"events":[]})
            }
            "get_usage" => {
                assert_eq!(req["skip_behaviors"], true);
                if mcp {
                    rpc(
                        &trace,
                        "hello",
                        json!({"id":0,"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-11-25"}}),
                    );
                    rpc(
                        &trace,
                        "ready",
                        json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
                    );
                    let listed = rpc(
                        &trace,
                        "listed",
                        json!({"id":1,"jsonrpc":"2.0","method":"tools/list","params":{}}),
                    );
                    if library::side_inventory(&listed["result"]["tools"]) {
                        trace.record("side-inventory", json!(env::current_dir().unwrap()));
                    }
                    inventory = listed["result"]["tools"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|tool| json!({"name":tool["name"]}))
                        .collect();
                }
                json!({"subscription_type":plan,"rate_limits_available":true,
                    "rate_limits":{"five_hour":null,"seven_day":null,
                    "extra_usage":{"is_enabled":enterprise,"currency":"USD","user_disabled":false,
                     "limits":{"spending_limit":"100.00"},"spend":{"consumed":"15.00","remaining":"85.00"},"scope":"team",
                     "spend_limit_reached":trace.controls.join("claude-spend-denied").exists()}},"behaviors":null})
            }
            "mcp_status" => {
                let mut servers = vec![
                    json!({"name":"fixture-connector","source":"claude.ai","transport":"claudeai-proxy",
                        "status":"connected","tools":[{"name":"lookup"}]}),
                    json!({"name":"fixture-service","source":"user","transport":"http",
                        "status":"connected","tools":[{"name":"list"}]}),
                ];
                if mcp {
                    assert!(!inventory.is_empty());
                    servers.push(json!({"name":"multplx","source":"sdk","transport":"sdk","status":"connected","tools":inventory}));
                }
                json!({"mcpServers":servers})
            }
            "interrupt" => {
                trace.record("interrupt", json!(true));
                finish(&trace, true, None);
                json!({"still_queued":[]})
            }
            other => panic!("unexpected request {other}"),
        };
        println!(
            "{}",
            json!({"type":"control_response","response":{"request_id":v["request_id"],"subtype":"success","response":response}})
        );
    }
}

fn frame(trace: &Trace, mut value: Value) {
    value["session_id"] = json!(trace.session);
    println!("{value}");
}

fn suggest(trace: &Trace) {
    frame(
        trace,
        json!({"type":"prompt_suggestion","suggestion":"Review the pending changes",
        "uuid":format!("hint-{}", trace.turn)}),
    );
    trace.record("prompt_suggestion", Value::Null);
}

fn lifecycle(trace: &Trace, state: &str) {
    frame(
        trace,
        json!({"type":"command_lifecycle","command_uuid":trace.turn,"state":state}),
    );
}

fn compact_session(trace: &Trace) {
    frame(
        trace,
        json!({"type":"system","subtype":"compact_boundary",
        "compact_metadata":{"trigger":"manual","pre_tokens":2800,"post_tokens":467}}),
    );
    frame(
        trace,
        json!({"type":"user","isSynthetic":true,"message":{"role":"user","content":"private summary"}}),
    );
    frame(
        trace,
        json!({"type":"user","isReplay":true,"uuid":trace.turn,"message":{"role":"user","content":"command replay"}}),
    );
    frame(
        trace,
        json!({"type":"result","subtype":"success","is_error":false,
        "num_turns":0,"local_command":"compact","queued_turn_count":0,"stop_reason":null,
        "usage":{"input_tokens":0,"output_tokens":0},
        "model_usage_since_last_result":{(MODEL):{"contextWindow":200000,
            "inputTokens":5000,"outputTokens":600,"cacheReadInputTokens":0,"cacheCreationInputTokens":0}},
        "user_message_uuid":trace.turn,"user_message_uuids":[trace.turn]}),
    );
    lifecycle(trace, "completed");
}

// A complete SDK usage delta without a reported price. Keep the usual
// partial 20/3 cases separate to exercise the host's unpriced fallback.
fn measured_turn(trace: &Trace) {
    trace.record("terminal", json!(false));
    let usage = json!({"input_tokens":1000,"output_tokens":500,
        "cache_read_input_tokens":6000,"cache_creation_input_tokens":3000,
        "cache_creation":{"ephemeral_5m_input_tokens":2000,"ephemeral_1h_input_tokens":1000}});
    let delta = json!({(MODEL):{"inputTokens":1000,"outputTokens":500,
        "cacheReadInputTokens":6000,"cacheCreationInputTokens":3000,
        "cacheCreationEphemeral5mInputTokens":2000,"cacheCreationEphemeral1hInputTokens":1000,
        "contextWindow":200000,"maxOutputTokens":32000,"canonicalModel":MODEL,"provider":"firstParty"}});
    frame(
        trace,
        json!({"type":"result","terminal_reason":"completed","subtype":"success",
        "is_error":false,"num_turns":1,"stop_reason":"end_turn","queued_turn_count":0,
        "usage":usage,"model_usage_since_last_result":delta,
        "user_message_uuid":trace.turn,"user_message_uuids":[trace.turn]}),
    );
    lifecycle(trace, "completed");
}

fn finish(trace: &Trace, interrupted: bool, steer: Option<&str>) {
    let ids: Vec<_> = std::iter::once(trace.turn.as_str()).chain(steer).collect();
    trace.record("terminal", json!(interrupted));
    frame(
        trace,
        json!({"type":"result","terminal_reason":if interrupted {"aborted_streaming"} else {"completed"},
        "subtype":"success","is_error":false,"stop_reason":"end_turn","queued_turn_count":0,
        "usage":{"input_tokens":20,"output_tokens":3},"user_message_uuid":trace.turn,"user_message_uuids":ids}),
    );
    lifecycle(
        trace,
        if interrupted {
            "cancelled"
        } else {
            "completed"
        },
    );
}

fn assistant(trace: &Trace, id: &str, block: Value) {
    frame(
        trace,
        json!({"type":"assistant","message":{"id":format!("{}-{id}",trace.turn),"model":MODEL,"content":[block]}}),
    );
}

fn control(trace: &Trace, id: &str, request: Value) -> Value {
    frame(
        trace,
        json!({"type":"control_request","request_id":id,"request":request}),
    );
    let result = read().unwrap();
    assert_eq!(result["type"], "control_response");
    let response = &result["response"];
    assert_eq!(response["request_id"], id);
    assert_eq!(response["subtype"], "success");
    response["response"].clone()
}

fn rpc(trace: &Trace, id: &str, message: Value) -> Value {
    control(
        trace,
        id,
        json!({"subtype":"mcp_message","server_name":"multplx","message":message}),
    )["mcp_response"]
        .clone()
}

fn native_result(trace: &Trace, id: &str, blocks: Option<Vec<Value>>) {
    let name = "mcp__fixture-connector__lookup";
    let args = json!({"query":id});
    assistant(
        trace,
        id,
        json!({"type":"tool_use","name":name,"id":id,"input":args}),
    );
    let mut request = json!({
        "subtype":"can_use_tool","tool_name":name,"tool_use_id":id,"input":args,
        "mcp_server":{"name":"fixture-connector","source":"claude.ai"},
        "display_name":"Lookup","decision_reason_type":"rule",
        "decision_reason_rule_source":"flagSettings","server_policy_ask_only":false,
        "ask_only_false_cause":"other"
    });
    if id == "consent" {
        request["decision_reason"] = json!("Independent provider check");
    } else if id == "interaction" {
        request["requires_user_interaction"] = json!(true);
    }
    let approved = control(trace, &format!("approve-{id}"), request);
    let denied = approved["behavior"] == "deny";
    if matches!(id, "consent" | "interaction") {
        assert!(denied);
    } else {
        assert_eq!(approved, json!({"behavior":"allow","updatedInput":args}));
    }
    trace.record("native-decision", approved["behavior"].clone());
    let Some(blocks) = blocks else {
        trace.lose_tool(id);
    };
    let content = blocks
        .into_iter()
        .map(|block| {
            if block["type"] == "image" {
                json!({"type":"image","source":{"type":"base64",
                "media_type":block["mimeType"],"data":block["data"]}})
            } else {
                block
            }
        })
        .collect::<Vec<_>>();
    frame(
        trace,
        json!({"type":"user","message":{"role":"user","content":[
            {"type":"tool_result","tool_use_id":id,"is_error":denied,"content":content}
        ]}}),
    );
}

fn use_tool(trace: &Trace, name: &str, args: Value, ask: bool, sequence: u32) -> Value {
    let id = format!("tool-{}-{sequence}", trace.turn);
    let sdk = name.starts_with("mx_");
    let mut denied = false;
    let tool_name = if !sdk {
        name.to_owned()
    } else {
        format!("mcp__multplx__{name}")
    };
    assistant(
        trace,
        &id,
        json!({"type":"tool_use","name":tool_name,"id":id,"input":args}),
    );
    if ask {
        let approval = control(
            trace,
            &format!("approve-{id}"),
            json!({"subtype":"can_use_tool","tool_name":tool_name,
        "tool_use_id":id,"input":args}),
        );
        trace.record("permission", approval["behavior"].clone());
        denied = approval["behavior"] == "deny";
        if sdk && !denied {
            assert_eq!(approval["behavior"], "allow");
            assert_eq!(approval["updatedInput"], args);
        }
    }
    let result = if sdk && !denied {
        let reply = rpc(
            trace,
            &format!("call-{id}"),
            json!({"jsonrpc":"2.0","method":"tools/call","id":sequence,"params":{
            "name":name,"arguments":args,"_meta":{"claudecode/toolUseId":id}}}),
        );
        trace.record("call", json!(name));
        reply["result"].clone()
    } else {
        Value::Null
    };
    frame(
        trace,
        json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":id,"is_error":denied}]}}),
    );
    result
}
