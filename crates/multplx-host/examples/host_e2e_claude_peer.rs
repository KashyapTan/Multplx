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
    let args: Vec<_> = env::args().skip(1).collect();
    let home = PathBuf::from(env::var_os("HOME").unwrap());
    let borrowed = env::var_os("CLAUDE_CONFIG_DIR").is_none();
    let profile = if borrowed {
        assert!(home.ends_with("cli-profile"));
        home.join(".claude")
    } else {
        assert_eq!(env::var_os("CLAUDE_CONFIG_DIR").unwrap(), home);
        home
    };
    let signed_out = trace.controls.join("signed-out");
    let expired = trace.controls.join("expired");
    let wrong_plan = trace.controls.join("unsupported-plan");
    if args
        == [
            "--safe-mode",
            "--setting-sources",
            "",
            "auth",
            "status",
            "--json",
        ]
    {
        account::expect_probe_eof();
        trace.record("status", json!({"borrowed":borrowed,"email":trace.email()}));
        if signed_out.exists() {
            println!(
                "{}",
                json!({"loggedIn":false,"authMethod":"none","configDirectory":profile})
            );
            process::exit(1);
        }
        let mut result = json!({"loggedIn":true,"configDirectory":profile,"apiProvider":"firstParty",
            "authMethod":"claude.ai","email":trace.email(),"orgId":"org001","orgName":"fixture","subscriptionType":if wrong_plan.exists(){"team"}else{"max"}});
        if expired.exists() {
            result["storedClaudeAiLogin"] = json!(true);
            result["loginExpiresAt"] = json!("2023-01-01T00:00:00Z");
        }
        println!("{result}");
        return;
    }
    if args
        == [
            "--safe-mode",
            "--setting-sources",
            "",
            "auth",
            "login",
            "--claudeai",
        ]
    {
        assert!(!borrowed);
        account::expect_probe_eof();
        trace.record("login", json!(true));
        if wrong_plan.exists() {
            if trace.controls.join("pause-login").exists() {
                std::thread::sleep(std::time::Duration::from_secs(30));
            }
            if !trace.controls.join("keep-plan").exists() {
                fs::remove_file(wrong_plan).unwrap();
                fs::write(trace.controls.join("changed-account"), []).unwrap();
            }
        } else {
            fs::remove_file(if expired.exists() {
                expired
            } else {
                signed_out
            })
            .unwrap();
        }
        return;
    }
    assert_eq!(&args[..2], ["--safe-mode", "-p"]);
    let arg = |name: &str| {
        args.windows(2)
            .find(|p| p[0] == name)
            .map(|p| p[1].as_str())
    };
    assert_eq!(arg("--setting-sources"), Some(""));
    let settings: Value = serde_json::from_str(arg("--settings").unwrap()).unwrap();
    let mode = arg("--permission-mode").unwrap();
    assert!(matches!(mode, "default" | "bypassPermissions"));
    let full_access = mode == "bypassPermissions";
    let tools = arg("--tools").unwrap();
    if full_access {
        assert!(tools.split(',').any(|t| t == "Bash"));
        assert_eq!(settings["permissions"]["ask"], json!([]));
    }
    let resume = arg("--resume");
    trace.session = resume
        .or_else(|| arg("--session-id"))
        .unwrap_or_default()
        .into();
    trace.record(
        if resume.is_some() { "resume" } else { "open" },
        json!(borrowed),
    );
    if trace.session.is_empty() {
        assert!(!full_access && tools.is_empty());
    }
    let mut mcp = false;
    let mut inventory = vec![];
    while let Some(v) = read() {
        let req = &v["request"];
        if v["type"] == "user" {
            assert_eq!(v["session_id"], trace.session);
            assert_eq!(v["client_composed"], true);
            trace.turn = v["uuid"].as_str().unwrap().to_owned();
            let text = v["message"]["content"].as_str().unwrap();
            trace.record("selection", json!([arg("--model"), arg("--effort")]));
            trace.record("full_access", json!(full_access));
            trace.record("input", json!(text));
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
                "permissionMode":mode,"tools":tools.split(',').collect::<Vec<_>>(),"mcp_servers":servers,"claude_code_version":"2.1.332",
                "capabilities":["interrupt_receipt_v1","msg_lifecycle_v1"]}),
            );
            if text == "wait" {
                continue;
            }
            let mut sequence = 1;
            let answer = library::run(text, |name, args| {
                assert!(mcp);
                sequence += 1;
                let result = use_tool(&trace, name, args, !full_access, sequence);
                (
                    result["isError"] == false,
                    serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap(),
                )
            })
            .unwrap_or_else(|| format!("Received: {text}"));
            if let Some((name, args)) = tool(text) {
                assert!(mcp);
                let result = use_tool(&trace, name, args, !full_access, 2);
                assert_eq!(result["isError"], false, "{result}");
            } else if text == "permission" {
                use_tool(&trace, "Read", json!({"file_path":"fixture.txt"}), true, 2);
            }
            assistant(&trace, "reply", json!({"type":"text","text":answer}));
            finish(&trace, false);
            continue;
        }
        assert_eq!(v["type"], "control_request");
        let response = match req["subtype"].as_str().unwrap() {
            "initialize" => {
                mcp = req["sdkMcpServers"] == json!(["multplx"]);
                json!({"claude_code_version":"2.1.332","current_permission_mode":mode,"session_state":"idle",
                    "capabilities":["get_usage_detached_v1"],
                    "account":{"apiProvider":"firstParty","tokenSource":"claude.ai","email":trace.email(),
                    "organization":"fixture","subscriptionType":"max"},
                    "models":[{"value":"fixture","resolvedModel":MODEL,"supportedEffortLevels":["low","medium","high"]}]})
            }
            "get_settings" => {
                let mut response = json!({"applied":{"model":MODEL,"effort":arg("--effort"),"outsideFileToolReadsBlocked":!full_access,
                "outsideFileToolWritesBlocked":!full_access},"effective":settings,"sources":[{"source":"flagSettings","settings":settings}]});
                if borrowed && profile.join("remote-settings.json").exists() {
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
                    library::check_tools(&listed["result"]["tools"]);
                    inventory = listed["result"]["tools"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|tool| json!({"name":tool["name"]}))
                        .collect();
                }
                json!({"subscription_type":"max","rate_limits_available":true,"rate_limits":{"extra_usage":{"is_enabled":false}},"behaviors":null})
            }
            "mcp_status" => {
                assert!(mcp && !inventory.is_empty());
                json!({"mcpServers":[{"name":"multplx","source":"sdk","transport":"sdk","status":"connected","tools":inventory}]})
            }
            "interrupt" => {
                trace.record("interrupt", json!(true));
                finish(&trace, true);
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

fn lifecycle(trace: &Trace, state: &str) {
    frame(
        trace,
        json!({"type":"command_lifecycle","command_uuid":trace.turn,"state":state}),
    );
}

fn finish(trace: &Trace, interrupted: bool) {
    trace.record("terminal", json!(interrupted));
    frame(
        trace,
        json!({"type":"result","terminal_reason":if interrupted {"aborted_streaming"} else {"completed"},
        "subtype":"success","is_error":false,"stop_reason":"end_turn","queued_turn_count":0,
        "usage":{"input_tokens":20,"output_tokens":3},"user_message_uuid":trace.turn,"user_message_uuids":[trace.turn]}),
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

fn use_tool(trace: &Trace, name: &str, args: Value, ask: bool, sequence: u32) -> Value {
    let id = format!("tool-{}-{sequence}", trace.turn);
    let tool_name = if name == "Read" {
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
        if name != "Read" {
            assert_eq!(approval["behavior"], "allow");
            assert_eq!(approval["updatedInput"], args);
        }
    }
    let result = if name != "Read" {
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
        json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":id}]}}),
    );
    result
}
