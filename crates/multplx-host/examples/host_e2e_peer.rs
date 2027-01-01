//! Scripted app-server for the private-host integration tests. No provider,
//! network, shell, credentials or application-state access. Only runs after
//! adoption under a disposable workspace with a private sibling control dir.
//! For a delayed nested handoff, mark omit-defaults, hold-leaf-after-done
//! and deliver-leaf, then release finish-scope before finish-leaf. After the
//! leaf-held record, settle-leaf lets the terminal event reach the host.

#[path = "host_e2e/catalog.rs"]
mod catalog;

#[path = "host_e2e/compact.rs"]
mod compact;

#[path = "host_e2e/suggestions.rs"]
mod suggestions;

#[path = "host_e2e/cli.rs"]
mod cli;

#[path = "host_e2e/library.rs"]
mod library;

#[path = "host_e2e/native.rs"]
mod native;

use serde_json::{Value, json};
use std::{
    env,
    fs::{self, File, OpenOptions},
    io::{self, BufRead, Write},
    os::unix::fs::MetadataExt,
    path::PathBuf,
    process,
    sync::mpsc,
    thread,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

fn reply(id: &Value, result: Value) {
    println!("{}", json!({"id":id, "result":result}));
}

fn notify(method: &str, params: Value) {
    println!("{}", json!({"method":method, "params":params}));
}

struct Peer {
    incoming: mpsc::Receiver<Value>,
    controls: PathBuf,
    cwd: PathBuf,
    writable: bool,
    full: bool,
    loaded: bool,
    prediction_only: bool,
    session: String,
    turn: String,
    text: String,
    login: bool,
    waiting: Option<&'static str>,
    checkout_reader: Option<process::Child>,
    call: Option<String>,
    history: Vec<Value>,
    script: Vec<Value>,
    sample: Option<suggestions::Sample>,
    sample_text: Option<String>,
    late_sample: Option<(std::time::Instant, Value)>,
}

impl Peer {
    fn changed_account(&self) -> bool {
        self.controls.join("preferences-account").exists()
            || (self.loaded && self.controls.join("recheck-account").exists())
    }

    fn record(&self, event: &str, data: Value) {
        let mut log = OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.controls.join("events"))
            .unwrap();
        log.lock().unwrap();
        writeln!(
            log,
            "{}",
            json!({"event":event, "session":self.session,
            "timestamp_ms":SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis(),
            "turn":self.turn, "pid":process::id(), "data":data})
        )
        .unwrap();
    }

    fn thread(&self) -> Value {
        let status = if self.loaded { "idle" } else { "notLoaded" };
        json!({"id":self.session,"status":{"type":status},"modelProvider":"openai",
            "cwd":self.cwd,"turns":[]})
    }

    fn history_path(&self) -> PathBuf {
        assert!(
            self.session
                .strip_prefix("thread")
                .unwrap()
                .parse::<u32>()
                .is_ok()
        );
        self.controls.join(&self.session)
    }

    fn approval(&self) -> Value {
        if self.full {
            json!({"granular":{"mcp_elicitations":true,"request_permissions":false,
                "rules":false,"sandbox_approval":false,"skill_approval":false}})
        } else {
            json!("on-request")
        }
    }

    fn profile(&self) -> (&'static str, Value) {
        if self.full {
            assert!(
                !env::args()
                    .any(|a| a.starts_with("sandbox_mode=") || a.starts_with("approval_policy="))
            );
            return ("", json!({}));
        }
        let name = if self.writable {
            "multplx-workspace-write"
        } else {
            "multplx-read-only"
        };
        let prefix = format!("permissions.{name}.filesystem=");
        let rules = env::args()
            .find_map(|arg| {
                arg.strip_prefix(&prefix)
                    .map(|s| s.replace("\"=\"", "\":\""))
            })
            .unwrap();
        (name, serde_json::from_str(&rules).unwrap())
    }

    fn handle(&mut self, request: Value) {
        let id = &request["id"];
        let p = &request["params"];
        let method = request["method"].as_str().unwrap_or("result");
        if method == "turn/steer" {
            self.record(method, p["input"][0]["text"].clone());
        } else {
            self.record(method, Value::Null);
        }
        let enterprise = self.controls.join("enterprise").exists();
        let workspace = if self.controls.join("switch-org").exists() {
            "org-2"
        } else if enterprise {
            "org-1"
        } else {
            "personal-1"
        };
        let result = match method {
            "initialize" => {
                json!({"userAgent":format!("multplx/{} (fixture)",option_env!("MULTPLX_TEST_CODEX_VERSION").unwrap_or("0.174.0")),
                "codexHome":env::var("CODEX_HOME").unwrap()})
            }
            "initialized" => return,
            "config/read" => {
                self.cwd = PathBuf::from(p["cwd"].as_str().unwrap());
                assert!(self.cwd.is_absolute());
                let (profile, files) = self.profile();
                let mut response = json!({"config":{"agents":{"enabled":false},
                    "projects":{(self.cwd.to_str().unwrap()):{"trust_level":"untrusted"}},
                    "features":{"hooks":false,"apps":false,"plugins":false,"goals":false,
                        "multi_agent":false,"multi_agent_v2":false},
                    "model_provider":"openai","forced_login_method":"chatgpt",
                    "cli_auth_credentials_store":"file","approval_policy":"on-request",
                    "approvals_reviewer":"user","sandbox_mode":null,"default_permissions":profile,"permissions":{
                        (profile):{"network":{"enabled":false},"filesystem":files}},"mcp_servers":{}}});
                if self.full {
                    for key in [
                        "approval_policy",
                        "approvals_reviewer",
                        "default_permissions",
                        "permissions",
                    ] {
                        response["config"][key] = Value::Null;
                    }
                }
                self.cli_config(&mut response["config"]);
                self.native_config(&mut response["config"]);
                if self.controls.join("new-managed-hook").exists() {
                    response["config"]["features"]["hooks"] = json!(true);
                }
                response
            }
            "app/list" if self.controls.join("directory-tail").exists() => {
                assert!(p["cursor"].is_null());
                return self.directory_with_update(id);
            }
            "app/list" if p["cursor"].is_null() => json!({"data":[{"id":"slack","name":"Slack",
                "isEnabled":true,"isAccessible":true,"isAuthenticated":true}],"nextCursor":"second"}),
            "app/list" => {
                assert_eq!(p["cursor"], "second");
                json!({"data":[{"id":"drive","name":"Google Drive","isEnabled":true,"isAccessible":true,"isAuthenticated":true}],"nextCursor":null})
            }
            "app/installed" => {
                if self.controls.join("hold-catalog").exists() {
                    self.record("catalog-held", Value::Null);
                    let start = std::time::Instant::now();
                    while !self.controls.join("release-catalog").exists() {
                        assert!(start.elapsed() < Duration::from_secs(30));
                        thread::sleep(Duration::from_millis(10));
                    }
                }

                json!({"apps":[{"id":"slack","name":"Slack"},{"id":"drive","name":"Google Drive"}]})
            }
            "plugin/installed" | "plugin/list" => {
                json!({"marketplaces":[{"name":"enterprise","plugins":[{"name":"handbook","id":"handbook@enterprise","enabled":true,"installed":true}]}]})
            }
            "skills/list" => {
                json!({"data":[{"cwd":self.cwd,"errors":[],"skills":[{"name":"oncall","path":self.controls.join("oncall/SKILL.md"),"description":"Test guide","enabled":true,"scope":"user"}]}]})
            }
            "mcpServerStatus/list" => self.mcp_page(p),
            "configRequirements/read" if self.controls.join("deny-local").exists() => {
                json!({"requirements":{"allowLocal":false}})
            }
            "account/usage/read" => {
                assert_eq!(p, &json!({}));
                let daily = self.controls.join("daily-usage").exists().then(|| {
                    let now = time::OffsetDateTime::now_utc();
                    let day = |ago| (now - time::Duration::days(ago)).date().to_string();
                    json!([{"startDate":day(0),"tokens":12400},
                        {"startDate":day(4),"tokens":10000},{"startDate":day(17),"tokens":5000}])
                });
                json!({"summary":{},"dailyUsageBuckets":daily})
            }
            "account/rateLimits/read" if self.controls.join("quota-expired").exists() => {
                json!({"accountId":"personal-1","ordinaryUsageAllowed":true,
                    "rateLimits":{"primary":{"usedPercent":1,"resetsAt":1}}})
            }
            "account/rateLimits/read" if self.controls.join("quota-other").exists() => {
                json!({"accountId":"other-account","ordinaryUsageAllowed":true,
                    "rateLimits":{"primary":{"usedPercent":1}}})
            }
            "account/rateLimits/read" if self.controls.join("quota-unknown").exists() => {
                json!({"accountId":"personal-1","rateLimits":{"primary":{"usedPercent":0}}})
            }
            "account/rateLimits/read" if self.controls.join("quota-refresh").exists() => {
                let now = SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_secs();
                json!({"accountId":"personal-1","ordinaryUsageAllowed":false,
                    "rateLimits":{"primary":{"usedPercent":99.25,"windowDurationMins":360,"resetsAt":now+360},
                    "secondary":{"usedPercent":23,"windowDurationMins":7200,"resetsAt":now+7200}}})
            }
            "configRequirements/read"
                if self.full && self.controls.join("deny-full-access").exists() =>
            {
                json!({"requirements":{"allowedSandboxModes":["read-only","workspace-write"]}})
            }
            "configRequirements/read" if self.controls.join("deny-chatgpt").exists() => {
                json!({"requirements":{"allowedLoginMethods":["apiKey"]}})
            }
            "configRequirements/read" if self.controls.join("new-managed-hook").exists() => {
                json!({"requirements":{"allowedLoginMethods":["chatgpt"],
                    "allowManagedHooksOnly":true,"allowLocal":true,"featureRequirements":{"hooks":true},
                    "hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"fixture"}]}]}}})
            }
            "hooks/list" if self.controls.join("new-managed-hook").exists() => {
                json!({"data":[{"cwd":self.cwd,"errors":[],"hooks":[{
                    "source":"mdm","eventName":"preToolUse","enabled":true,
                    "isManaged":true,"trustStatus":"managed","handlerType":"command"}]}]})
            }
            "configRequirements/read" => json!({"requirements":null}),
            "account/read" if self.controls.join("hold-account-read").exists() => return,
            "account/read"
                if self.controls.join("auth-revoked").exists()
                    || self.controls.join("auth-outage").exists() =>
            {
                let message = if self.controls.join("auth-revoked").exists() {
                    "access token has been revoked (fixture-detail)"
                } else {
                    "authentication service HTTP 503 (fixture-detail)"
                };
                println!(
                    "{}",
                    json!({"id":id,"error":{"code":-32603,"message":message}})
                );
                return;
            }
            "account/read" if self.controls.join("signed-out").exists() => {
                json!({"account":null,"requiresOpenaiAuth":true})
            }
            "account/read"
                if self.controls.join("offline").exists()
                    && !self.controls.join("restore").exists()
                    && env::args().any(|arg| {
                        arg.starts_with("model=") || arg.starts_with("default_permissions=")
                    }) =>
            {
                println!(
                    "{}",
                    json!({"id":id,"error":{"code":-32603,"message":"timed out"}})
                );
                return;
            }
            "account/read" => json!({"account":{"type":"chatgpt","email":"user@example.invalid",
                "planType":if enterprise {"ent26"} else {"plus"},
                "workspaceName":if enterprise {"Fixture Enterprise"} else {"Personal"}},
                "userId":if self.changed_account() {"changed-user"} else {"u1"},"requiresOpenaiAuth":true,
                "workspaceRouting":{"chatgptAccountId":workspace}}),
            "accountSession/list" if self.controls.join("ambiguous-session").exists() => {
                json!({"activeSessionId":"active","sessions":[{"sessionId":"active","isActive":true,"userId":"u1","selectedWorkspaceAccountId":workspace},
                    {"sessionId":"another","isActive":true,"userId":"u2","selectedWorkspaceAccountId":workspace}]})
            }
            "accountSession/list" => {
                assert_eq!(p["refreshWorkspaceMetadata"], true);
                let user = if self.changed_account() {
                    "changed-user"
                } else {
                    "u1"
                };
                json!({"activeSessionId":"active","sessions":[{"sessionId":"active","isActive":true,
                    "userId":user,"selectedWorkspaceAccountId":workspace,
                    "workspaces":[{"accountId":workspace,"kind": if enterprise {"workspace"} else {"personal"}}]}]})
            }
            "account/logout" => {
                File::create(self.controls.join("signed-out")).unwrap();
                json!({})
            }
            "account/login/start" if self.controls.join("hold-login-id").exists() => return,
            "account/login/start" => {
                self.login = true;
                json!({"type":"chatgpt","loginId":format!("login-{}",process::id()),
                    "authUrl":"https://auth.openai.com/oauth/authorize?state=fixture-only"})
            }
            "account/login/cancel" => {
                assert!(self.login);
                assert_eq!(p, &json!({"loginId":format!("login-{}",process::id())}));
                self.record("cancel-matched", Value::Null);
                self.login = false;
                if self.controls.join("hold-cancel-ack").exists() {
                    return;
                }
                if self.controls.join("cancel-not-found").exists() {
                    return reply(id, json!({"status":"notFound"}));
                }
                notify(
                    "account/login/completed",
                    json!({"loginId":p["loginId"],"success":self.controls.join("race-cancel").exists()}),
                );
                json!({"status":"canceled"})
            }
            "model/list" if self.controls.join("catalog").exists() => {
                let data: Value =
                    serde_json::from_slice(&fs::read(self.controls.join("catalog")).unwrap())
                        .unwrap();
                json!({"data":data,"nextCursor":null})
            }
            "model/list" if self.controls.join("preferences").exists() => json!({"data":[
                {"model":"fixture","hidden":false,"isDefault":true,"defaultReasoningEffort":"medium","supportedReasoningEfforts":[{"reasoningEffort":"medium"}]},
                {"model":"compact","hidden":false,"isDefault":false,"supportedReasoningEfforts":[{"reasoningEffort":"low"}]}
                ],"nextCursor":null}),
            "model/list" => {
                let mut model = json!({"model":"fixture","hidden":false,"isDefault":true,
                    "inputModalities":["text","image"],
                    "supportedReasoningEfforts":[{"reasoningEffort":"medium"}]});
                if !self.controls.join("missing-model-default").exists() {
                    model["defaultReasoningEffort"] = json!("medium");
                }
                json!({"data":[model],"nextCursor":null})
            }
            "account/rateLimits/read" if enterprise => {
                json!({"accountId":workspace,"ordinaryUsageAllowed":null,"rateLimits":{
                    "primary":null,"secondary":null,"spendControlReached":self.controls.join("spend-denied").exists(),
                    "rateLimitReachedType":self.controls.join("rate-denied").exists().then_some("primary"),
                    "credits":{"hasCredits":true,"unlimited":false},"individualLimit":{"unit":"usd","remainingPercent":68}
                }})
            }
            "account/rateLimits/read" => {
                json!({"ordinaryUsageAllowed":true,"accountId":"personal-1","rateLimits":{"primary":{"usedPercent":10}}})
            }
            "thread/loaded/list" | "thread/backgroundTerminals/list" => {
                json!({"data":[],"nextCursor":null})
            }
            "thread/queue/list" => {
                let cursor = self
                    .controls
                    .join("foreign-queue")
                    .exists()
                    .then_some("unseen-page");
                json!({"data":[],"nextCursor":cursor})
            }
            "thread/turns/list" => {
                assert_eq!(p["itemsView"], "full");
                let limit = usize::try_from(p["limit"].as_u64().unwrap()).unwrap();
                let first = p["cursor"]
                    .as_str()
                    .map(|v| v.parse::<usize>().unwrap())
                    .unwrap_or_default();
                let end = (first + limit).min(self.history.len());
                let cursor = (end < self.history.len()).then(|| end.to_string());
                json!({"data":&self.history[first..end],"nextCursor":cursor})
            }
            "thread/read" if self.controls.join("missing-session").exists() => {
                println!(
                    "{}",
                    json!({"id":id,"error":{"code":-32602,"message":"thread not found"}})
                );
                return;
            }
            "thread/read" => {
                if !self.loaded {
                    self.session = p["threadId"].as_str().unwrap().to_owned();
                    self.history =
                        serde_json::from_slice(&fs::read(self.history_path()).unwrap()).unwrap();
                }
                assert_eq!(p["threadId"], self.session);
                json!({"thread":self.thread()})
            }
            "thread/start" | "thread/resume" => {
                if let Some(servers) = p["config"].get("mcp_servers") {
                    let mut expected = json!({"docs":{"url":"https://example.invalid/mcp"}});
                    if self.controls.join("managed-mixed").exists() {
                        expected["offline"] = json!({"url":"https://offline.invalid/mcp"});
                    }
                    assert_eq!(servers, &expected);
                    self.record("reviewed-server", Value::Null);
                }
                if method == "thread/start" {
                    // The test links the still-locked source process lease here.
                    // Observe custody before the new thread can receive any input.
                    let source = self.controls.join("handoff-source");
                    if source.exists() {
                        let lease = File::open(source).unwrap();
                        self.record(
                            "handoff-checkout",
                            json!({"released":lease.try_lock_shared().is_ok(),"cwd":self.cwd}),
                        );
                    }
                    if library::side_inventory(&p["dynamicTools"]) {
                        self.record("side-inventory", json!(self.cwd));
                        self.record("full_access", json!(self.full));
                    }
                    if self.controls.join("individual-inventory").exists() {
                        let names = p["dynamicTools"]
                            .as_array()
                            .unwrap()
                            .iter()
                            .map(|tool| &tool["name"])
                            .collect::<Vec<_>>();
                        self.record("individual-inventory", json!(names));
                    }
                    if self.controls.join("assigned-apps").exists() {
                        let guidance = p["developerInstructions"].as_str().unwrap();
                        for app in ["Slack", "Google Drive"] {
                            assert!(guidance.contains(app), "assigned native app missing");
                        }
                    }
                }
                if self.controls.join("selected-main").exists() {
                    assert!(
                        self.cwd.starts_with(
                            self.controls
                                .parent()
                                .unwrap()
                                .join("Workspace/artifacts/scratch")
                        )
                    );
                }
                let effort = env::args().find_map(|arg| {
                    serde_json::from_str::<String>(arg.strip_prefix("model_reasoning_effort=")?)
                        .ok()
                });
                let requested = env::args().find_map(|arg| {
                    serde_json::from_str::<String>(arg.strip_prefix("model=")?).ok()
                });
                if self.controls.join("trace-native-effort").exists() {
                    if method == "thread/resume" {
                        let mut fields = p.as_object().unwrap().keys().collect::<Vec<_>>();
                        fields.sort_unstable();
                        self.record("resume-fields", json!(fields));
                    }
                    self.record(
                        "thread-effort",
                        json!([
                            method,
                            requested,
                            effort,
                            p["config"]["model_reasoning_effort"]
                        ]),
                    );
                }
                let restore = method == "thread/resume" && p.get("sandbox").is_none() && self.full;
                if self.full && !restore {
                    assert_eq!(p["sandbox"], "danger-full-access");
                    assert!(p.get("permissions").is_none());
                    assert_eq!(p["approvalPolicy"], self.approval());
                    assert_eq!(p["approvalsReviewer"], "user");
                }
                if method == "thread/resume" {
                    // Saving the current model in the app also sends reviewed
                    // overrides when the ordinary single-model peer resumes.
                    let mut expected = json!({"threadId":self.session,"excludeTurns":true});
                    if self.full && !restore {
                        expected["sandbox"] = json!("danger-full-access");
                    }
                    if (self.full && !restore) || p.get("model").is_some() {
                        expected["approvalPolicy"] = self.approval();
                        expected["approvalsReviewer"] = json!("user");
                    }
                    // The two-model catalog also serves an automatic Main.
                    // No model on argv means it must resume without a model
                    // override or a fabricated default effort. Explicit saves
                    // still have to send the complete reviewed parameters.
                    let override_model = if self.controls.join("preferences").exists() {
                        // A detached prediction pins the model on argv but must
                        // not override the saved thread or start a real turn.
                        self.prediction_only = requested.is_some()
                            && effort.is_none()
                            && *p == json!({"threadId":self.session,"excludeTurns":true});
                        requested.is_some() && !self.prediction_only
                    } else {
                        p.get("model").is_some()
                    };
                    if override_model {
                        let catalog = self.controls.join("catalog");
                        let rows: Value;
                        let (model, effort) = if catalog.exists() {
                            rows = serde_json::from_slice(&fs::read(catalog).unwrap()).unwrap();
                            let model = requested.as_deref().unwrap();
                            let row = rows
                                .as_array()
                                .unwrap()
                                .iter()
                                .find(|r| r["model"] == model)
                                .unwrap();
                            let level = effort
                                .as_deref()
                                .unwrap_or_else(|| row["defaultReasoningEffort"].as_str().unwrap());
                            assert!(
                                row["supportedReasoningEfforts"]
                                    .as_array()
                                    .unwrap()
                                    .iter()
                                    .any(|e| e["reasoningEffort"] == level)
                            );
                            (model, level)
                        } else if requested.as_deref() == Some("compact") {
                            ("compact", "low")
                        } else {
                            ("fixture", "medium")
                        };
                        expected["model"] = json!(model);
                        if !self.full {
                            expected["permissions"] = json!(self.profile().0);
                        }
                        expected["config"] = json!({"model_reasoning_effort":effort});
                        assert_eq!(p, &expected);
                    } else {
                        // A saved role can supply effort without overriding the
                        // resumed thread's model or permission profile.
                        if let Some(level) = &effort {
                            expected["config"] = json!({"model_reasoning_effort":level});
                        }
                        assert_eq!(p, &expected);
                    }
                    assert!(!self.controls.join("foreign-queue").exists());
                    if self.controls.join("lose-upgrade-reply").exists() {
                        process::exit(1);
                    }
                    if self.controls.join("hold-upgrade-reply").exists() {
                        return;
                    }
                    if self.controls.join("mismatch-upgrade-reply").exists() {
                        self.session = "thread999".into();
                    }
                }
                self.loaded = true;
                let (profile, files) = self.profile();
                let roots = files
                    .as_object()
                    .unwrap()
                    .iter()
                    .filter_map(|(key, value)| {
                        (value == "write" && std::path::Path::new(key) != self.cwd).then_some(key)
                    })
                    .collect::<Vec<_>>();
                let sandbox = if self.full {
                    json!({"type":"dangerFullAccess"})
                } else if self.writable {
                    json!({"type":"workspaceWrite","writableRoots":roots,"networkAccess":false,
                        "excludeTmpdirEnvVar":true,"excludeSlashTmp":true})
                } else {
                    json!({"type":"readOnly","networkAccess":false})
                };
                let model = if self.controls.join("hold-ready").exists() {
                    self.record("ready-held", Value::Null);
                    let start = std::time::Instant::now();
                    while !self.controls.join("release-ready").exists() {
                        assert!(start.elapsed() < Duration::from_secs(12));
                        thread::sleep(Duration::from_millis(10));
                    }
                    "fixture"
                } else if self.controls.join("substitute-model").exists() {
                    "unexpected-model"
                } else {
                    requested.as_deref().unwrap_or("fixture")
                };
                let effort = p["config"]["model_reasoning_effort"]
                    .as_str()
                    .or(effort.as_deref());
                let path = PathBuf::from(env::var("CODEX_HOME").unwrap()).join("AGENTS.md");
                let mut sources = Vec::new();
                if self.controls.join("require-personal-source").exists() {
                    assert!(path.is_file());
                }
                if path.is_file() {
                    if method == "thread/start" {
                        let rules = p["developerInstructions"].as_str().unwrap();
                        assert!(rules.contains("Follow this contract first."));
                        assert!(!rules.contains("PERSONAL-FIXTURE"));
                        assert!(
                            p["dynamicTools"]
                                .as_array()
                                .is_some_and(|tools| !tools.is_empty())
                        );
                    }
                    if !fs::read_to_string(&path).unwrap().trim().is_empty() {
                        sources.push(path.clone());
                    }
                }
                if self.controls.join("foreign-guidance").exists() {
                    sources.push(path.with_file_name("foreign").join("AGENTS.md"));
                }
                if self.controls.join("native-override-guidance").exists() {
                    sources.push(path.with_file_name("AGENTS.override.md"));
                }
                let mut thread = self.thread();
                if method == "thread/resume" && p["excludeTurns"] != true {
                    thread["turns"] = json!(self.history);
                }
                json!({"thread":thread,"model":model,"reasoningEffort":effort,"modelProvider":"openai",
                    "cwd":self.cwd,"runtimeWorkspaceRoots":[self.cwd],"instructionSources":sources,
                    "approvalPolicy":self.approval(),"approvalsReviewer":"user",
                    "activePermissionProfile":if self.full {Value::Null} else {json!({"id":profile,"extends":null})},"sandbox":sandbox})
            }
            "turn/start" => {
                assert!(
                    !self.prediction_only,
                    "missing saved model override for a turn"
                );
                if self.full {
                    assert_eq!(p["sandboxPolicy"], json!({"type":"dangerFullAccess"}));
                    assert_eq!(p["approvalPolicy"], self.approval());
                    assert_eq!(p["approvalsReviewer"], "user");
                } else {
                    assert!(p.get("sandboxPolicy").is_none());
                }
                if self.controls.join("assert-guidance-resume").exists() {
                    let current = p["additionalContext"]["multplx"]["value"].as_str().unwrap();
                    assert!(current.contains("Follow this contract first."));
                    assert!(!current.contains("PERSONAL-FIXTURE"));
                }
                if self.controls.join("catalog").exists()
                    || self.controls.join("preferences").exists()
                    || p["effort"].is_string()
                {
                    self.record("selection", json!([p["model"], p["effort"], self.writable]));
                }
                return self.start(id, p);
            }
            "thread/sample" => return self.sample_request(id, p),
            "thread/sample/cancel" => {
                assert!(p["requestId"].is_u64());
                json!({})
            }
            "thread/compact/start" => return self.compact(id, p),
            "turn/steer" => {
                assert!(self.loaded && !self.text.is_empty());
                assert_eq!(p["threadId"], self.session);
                assert_eq!(p["expectedTurnId"], self.turn);
                assert!(p["clientUserMessageId"].is_string());
                assert_eq!(p.as_object().unwrap().len(), 4);
                if self.controls.join("lose-steer-reply").exists() {
                    return;
                }
                if self.controls.join("reject-steer").exists() {
                    println!(
                        "{}",
                        json!({"id": id, "error": {"code": -32600, "message": "no active turn to steer"}})
                    );
                    return;
                }
                // A provider may abandon its partial answer when steered and
                // complete the same turn with a response to the new input.
                if self.text == "print sheet" {
                    self.text = "reply after steer".into();
                }
                json!({"turnId": self.turn})
            }
            "turn/interrupt" => {
                assert_eq!(p["threadId"], self.session);
                assert_eq!(p["turnId"], self.turn);
                if self.text == "ignore-stop" {
                    process::exit(1);
                }
                reply(id, json!({}));
                self.waiting = None;
                self.finish("interrupted");
                return;
            }
            "result" => return self.result(id, &request["result"]),
            _ => panic!("unexpected host request {method}"),
        };
        reply(id, result);
    }

    fn start(&mut self, id: &Value, p: &Value) {
        assert!(self.loaded && self.text.is_empty(), "overlapping turns");
        assert_eq!(p["threadId"], self.session);
        self.text = p["input"][0]["text"].as_str().unwrap().to_owned();
        self.record("input", json!(self.text));
        if self.text == "library checkout" || self.controls.join("observe-side-checkout").exists() {
            self.record("checkout", json!(self.cwd));
        }
        for attachment in p["input"].as_array().unwrap().iter().skip(1) {
            let observed = match attachment["type"].as_str() {
                Some("text") => attachment["text"].clone(),
                Some("image") => attachment["url"].clone(),
                Some("skill") => {
                    assert_eq!(attachment["name"], "oncall");
                    assert_eq!(
                        attachment["path"],
                        json!(self.controls.join("oncall/SKILL.md"))
                    );
                    self.record("native-skill", attachment["name"].clone());
                    continue;
                }
                _ => panic!("unexpected input type"),
            };
            self.record("attachment", observed);
        }
        if self.text == "no-ack" {
            return;
        }
        if self.text == "controlled lost ack" {
            self.record("peer-loss", Value::Null);
            process::exit(1);
        }
        let turn = json!({"id":self.turn,"status":"inProgress"});
        reply(id, json!({"turn":turn}));
        notify("turn/started", json!({"threadId":self.session,"turn":turn}));
        if self.text == "Measure context." {
            self.measure_context(150000);
        } else {
            notify(
                "thread/tokenUsage/updated",
                json!({"threadId":self.session, "turnId":self.turn,
                "tokenUsage":{"total":{"inputTokens":12,"outputTokens":3},
                    "last":{"inputTokens":7,"outputTokens":1,"totalTokens":8},"modelContextWindow":32}}),
            );
        }
        if matches!(
            self.text.as_str(),
            "controlled lost tool" | "controlled held tool"
        ) {
            return self.lost_tool();
        }
        if self.text == "controlled local output" {
            return self.local_images();
        }
        self.native_results();
        let mut sequence = 0;
        if let Some(answer) = library::run(&self.text.clone(), |name, args| {
            sequence += 1;
            self.call_tool(format!("{}-{sequence}", self.turn), name, args);
            let response = self.incoming.recv().unwrap();
            assert_eq!(response["id"], self.call.take().unwrap());
            let result = &response["result"];
            let text = result["contentItems"][0]["text"].as_str().unwrap();
            let success = result["success"] == true;
            let value: Value = serde_json::from_str(text).unwrap();
            if self.text.starts_with("library propose ") && name == "mx_application" {
                // Stderr goes away with the disposable peer. Retain only the
                // stage and a known result code, never a command or message.
                let code = match value["code"].as_str() {
                    _ if success && sequence == 1 => "ok",
                    _ if success && value["status"] == "pending" => "pending",
                    _ if success => "unexpected_status",
                    Some(c @ ("busy" | "invalid_state" | "denied" | "storage" | "duplicate")) => c,
                    _ => "unknown",
                };
                self.record("proposal-rpc", json!([sequence, code]));
            }
            (success, value)
        }) {
            self.text = answer;
            return self.finish("completed");
        }
        if let Ok(bytes) = fs::read(self.controls.join("delegations")) {
            let calls: Value = serde_json::from_slice(&bytes).unwrap();
            if let Some(items) = calls.get(&self.text).and_then(Value::as_array) {
                // Resolve scripted selections from the same public tool view as
                // a provider rewording an assignment. Never read host state.
                if items.iter().any(|i| {
                    i["task_route"].is_object()
                        || i["forward_routes"].is_array()
                        || i["project_id"].is_object()
                }) {
                    self.script = items.clone();
                    return self.call_tool(format!("{}-refs", self.turn), "mx_inspect", json!({}));
                }
                return self.call_tool(
                    format!("{}-script", self.turn),
                    "mx_delegate",
                    json!({"items":items}),
                );
            }
        }
        match self.text.as_str() {
            text if self.controls.join("deliver-leaf").exists()
                && (text.contains("Research complete") || text.contains("Fixture checked")) =>
            {
                self.tool("mx_inspect", json!({}))
            }
            text if text.starts_with("Decision for ") => self.tool(
                "mx_reply",
                json!({
                    "answer_message_id":p["clientUserMessageId"], "text":"Decision understood"
                }),
            ),
            text if text.starts_with("capacity-chain-") => {
                let count = text
                    .strip_prefix("capacity-chain-")
                    .unwrap()
                    .parse::<usize>()
                    .unwrap();
                assert!((1..=20).contains(&count));
                let items: Vec<_> = (0..count)
                    .map(|i| {
                        let mut item = json!({"id":format!("r{i}"),"name":format!("Research {i}"),
                        "text":format!("capacity-item-{i}"),"role":"researcher",
                        "provider":"codex","model":"fixture"});
                        if i > 0 {
                            item["depends_on"] = json!([format!("r{}", i - 1)]);
                        }
                        item
                    })
                    .collect();
                self.tool("mx_delegate", json!({"items":items}));
            }
            text if text.starts_with("capacity-item-") => self.waiting = Some("finish-leaf"),
            text if text.starts_with("capacity-stall-") => self.waiting = Some("finish-wait"),
            "worker status only" if self.controls.join("deferred-commit").exists() => {
                let guidance = &p["additionalContext"]["multplx"]["value"];
                assert!(guidance.as_str().unwrap().contains("completion_guidance"));
                self.tool("mx_inspect", json!({}));
            }
            "search assigned apps" => {
                // Synthetic native results, including the original provider's
                // lifecycle events. No Multplx MCP proxy or live account.
                for app in ["slack", "drive"] {
                    for (method, status) in [
                        ("item/started", "inProgress"),
                        ("item/completed", "completed"),
                    ] {
                        notify(
                            method,
                            json!({"threadId":self.session,"turnId":self.turn,
                          "item":{"id":format!("tool-{app}"),"type":"mcpToolCall",
                          "status":status,"server":"codex_apps","connectorId":app,"tool":format!("{app}_search")}}),
                        );
                    }
                    self.record("native-call", json!(app));
                }
                self.text = "two provider results".into();
                self.finish("completed");
            }
            "thread fixture inspect" => self.tool("mx_inspect", json!({})),
            text if text.starts_with("thread fixture direct ") => {
                let binding = text.strip_prefix("thread fixture direct ").unwrap();
                self.tool(
                    "mx_send",
                    json!({"binding":binding, "text":"Check details"}),
                );
            }
            "print sheet" => {
                let id = self.answer()["id"].clone();
                notify(
                    "item/started",
                    json!({"threadId":self.session,"turnId":self.turn,
                    "item":{"id":id,"type":"agentMessage","text":""}}),
                );
                self.stream(&id, "First line");
                self.waiting = Some("finish-sheet");
            }
            "wait" if self.controls.join("event-only-wait").exists() => {
                self.tool("mx_wait", json!({"trigger":"later-correlation"}))
            }
            "wait" => {
                if self.controls.join("side-checkout-reader").exists() {
                    // Model a tool in its own session, bounded by the
                    // provider's private stdin pipe.
                    let mut reader = process::Command::new(env::current_exe().unwrap())
                        .arg("--side-checkout-reader")
                        .current_dir(&self.cwd)
                        .stdin(process::Stdio::piped())
                        .stdout(process::Stdio::piped())
                        .spawn()
                        .unwrap();
                    let ready = io::BufReader::new(reader.stdout.take().unwrap());
                    assert_eq!(ready.lines().next().unwrap().unwrap(), "ready");
                    self.checkout_reader = Some(reader);
                    self.record("side-reader", json!(self.cwd));
                }
                if self.controls.join("side-progress").exists() {
                    self.stream_answer(&json!({"id":format!("progress-{}",self.turn),
                        "type":"agentMessage","phase":"commentary","text":"Checking the harvest"}));
                }
                self.waiting = Some("finish-wait");
            }
            "fail" => self.finish("failed"),
            "ignore-stop" => (),
            "delegate" => self.delegate("scope", "coordinator", "coordinate"),
            "coordinate" => self.delegate("leaf", "researcher", "investigate"),
            "investigate" => self.waiting = Some("finish-leaf"),
            "question" => self.ask_date(),
            "progress-then-question" => self.update("first", "Checked dependencies"),
            "permission" | "cancel-permission" => {
                let negative = if self.text == "cancel-permission" {
                    "cancel"
                } else {
                    "decline"
                };
                self.command("item/started", "inProgress");
                println!(
                    "{}",
                    json!({"id":"approval","method":"item/commandExecution/requestApproval",
                    "params":{"threadId":self.session,"turnId":self.turn,"itemId":"cmd1",
                    "command":"echo fixture","kind":"command","cwd":self.cwd,
                    "availableDecisions":["accept",negative]}})
                );
            }
            "fixture-pr-created" => {
                // Simulated provider frames only. Never run a command or call GitHub.
                for (id, command, exit, number) in [
                    ("read", "cat PRIVATE", 0, 41),
                    ("failed", "gh pr create --body PRIVATE", 1, 42),
                    ("success", "/bin/zsh -lc 'gh pr create --fill'", 0, 43),
                ] {
                    let mut item = json!({"id":id,"type":"commandExecution","status":"inProgress","command":command});
                    notify(
                        "item/started",
                        json!({"threadId":self.session,"turnId":self.turn,"item":item}),
                    );
                    item["status"] = json!(if exit == 0 { "completed" } else { "failed" });
                    item["exitCode"] = json!(exit);
                    item["aggregatedOutput"] =
                        json!(format!("https://github.com/Team/Project/pull/{number}\n"));
                    notify(
                        "item/completed",
                        json!({"threadId":self.session,"turnId":self.turn,"item":item}),
                    );
                }
                // Let the test inspect discovery before a final answer exists.
                self.waiting = Some("finish-wait");
            }
            "suggestion fixture" | "Measure suggestions." => self.offer_sample(p),
            _ if self.controls.join("prompt-suggestions").exists() => self.offer_sample(p),
            _ => self.finish("completed"),
        }
    }

    fn command(&self, method: &str, status: &str) {
        notify(
            method,
            json!({"threadId":self.session,"turnId":self.turn,"item":{
            "type":"commandExecution","id":"cmd1","command":"echo fixture","status":status}}),
        );
    }

    fn delegate(&mut self, id: &str, role: &str, text: &str) {
        let mut item = json!({"id":id,"name":id,"role":role,"text":text});
        if !self.controls.join("omit-defaults").exists() {
            item["provider"] = json!("codex");
            item["model"] = json!("fixture");
        }
        self.record("delegate", item.clone());
        self.tool("mx_delegate", json!({"items":[item]}));
    }

    fn ask_date(&mut self) {
        self.tool(
            "mx_ask",
            json!({"text":"Choose the release date","choices":["Monday","Tuesday"]}),
        );
    }

    fn update(&mut self, stage: &str, text: &str) {
        self.call_tool(
            format!("{}-progress-{stage}", self.turn),
            "mx_report_status",
            json!({"status":"progress","text":text}),
        );
    }

    fn tool(&mut self, name: &str, arguments: Value) {
        self.call_tool(format!("{}-{name}", self.turn), name, arguments);
    }

    fn call_tool(&mut self, id: String, name: &str, arguments: Value) {
        self.call = Some(id.clone());
        println!(
            "{}",
            json!({"id":id,"method":"item/tool/call","params":{
            "threadId":self.session,"turnId":self.turn,"callId":id,"tool":name,
            "arguments":arguments}})
        );
    }

    fn result(&mut self, id: &Value, result: &Value) {
        if id == "approval" {
            let decision = &result["decision"];
            self.record("permission", decision.clone());
            notify(
                "serverRequest/resolved",
                json!({"threadId":self.session,"requestId":id}),
            );
            self.command(
                "item/completed",
                if decision == "accept" {
                    "completed"
                } else {
                    "declined"
                },
            );
            self.finish(if decision == "cancel" {
                "interrupted"
            } else {
                "completed"
            });
            return;
        }
        let call = self.call.take().unwrap();
        assert_eq!(id, &call);
        self.record("tool-result", result.clone());
        if self.text.starts_with("thread fixture ") {
            // The test checks success and denial on the actual provider wire.
            return self.finish("completed");
        }
        if call.ends_with("-refs") {
            let view: Value =
                serde_json::from_str(result["contentItems"][0]["text"].as_str().unwrap()).unwrap();
            let mut items = std::mem::take(&mut self.script);
            let resolve = |value: &mut Value| {
                let Some(model) = value["model"].as_str() else {
                    return;
                };
                let route = view["task_routes"]
                    .as_array()
                    .and_then(|routes| routes.iter().find(|r| r["model"] == model));
                *value = route.map_or_else(|| json!("missing-ref"), |r| r["ref"].clone());
            };
            for item in &mut items {
                if let Some(project) = item.get_mut("project_id").filter(|p| p.is_object()) {
                    let mut matches = view["projects"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .filter(|p| p["name"] == project["name"]);
                    let id = matches.next().expect("missing test checkout")["id"].clone();
                    assert!(matches.next().is_none(), "ambiguous test checkout");
                    *project = id;
                }
                if let Some(route) = item.get_mut("task_route") {
                    resolve(route);
                }
                if let Some(routes) = item.get_mut("forward_routes").and_then(Value::as_array_mut) {
                    routes.iter_mut().for_each(resolve);
                }
            }
            return self.call_tool(
                format!("{}-script", self.turn),
                "mx_delegate",
                json!({"items":items}),
            );
        }
        if call.ends_with("-script") {
            return self.finish("completed");
        }
        // A user follow-up defers completion for researchers as well as
        // project-backed workers. End the current turn so the queue can drain.
        if call.ends_with("mx_report_status") && result["success"] == false {
            assert_eq!(self.text, "investigate");
            let response: Value =
                serde_json::from_str(result["contentItems"][0]["text"].as_str().unwrap()).unwrap();
            assert_eq!(response["code"], "invalid_state");
            assert!(
                response["message"]
                    .as_str()
                    .unwrap()
                    .starts_with("New input is queued for a later turn.")
            );
            self.record("completion-deferred", Value::Null);
            self.finish("completed");
            return;
        }
        if self.controls.join("deferred-commit").exists() {
            let response: Value =
                serde_json::from_str(result["contentItems"][0]["text"].as_str().unwrap()).unwrap();
            if self.text == "worker status only" && call.ends_with("mx_inspect") {
                assert!(
                    response["completion_guidance"]
                        .as_str()
                        .unwrap()
                        .contains("mx_record_evidence")
                );
                assert_eq!(response["questions"], json!([]));
                assert_eq!(response["agents"][0]["queued"], 0);
                let stale = &response["recent_evidence"][0]["id"];
                assert!(stale.is_string());
                self.call_tool(
                    "stale-report".into(),
                    "mx_report_status",
                    json!({"status":"done","text":"Old evidence","evidence_id":stale}),
                );
                return;
            }
            if call == "stale-report" {
                assert_eq!(result["success"], false);
                assert!(response["message"].as_str().unwrap().contains("this turn"));
                self.record_leaf();
                return;
            }
        }
        if call.ends_with("mx_deliver") {
            // One attempt per incoming notice. Never poll or resend on failure.
            self.record("delivery", result["success"].clone());
            self.finish("completed");
            return;
        }
        assert_eq!(result["success"], true);
        if call.ends_with("mx_wait") {
            let payload: Value =
                serde_json::from_str(result["contentItems"][0]["text"].as_str().unwrap()).unwrap();
            assert_eq!(payload["ready"], false);
            self.record("wait-registered", json!(true));
            self.waiting = Some("finish-wait");
        } else if call.ends_with("-progress-first") {
            self.update("second", "Checked release calendar");
        } else if call.ends_with("-progress-second") {
            self.ask_date();
        } else if call.ends_with("mx_inspect") {
            let payload: Value =
                serde_json::from_str(result["contentItems"][0]["text"].as_str().unwrap()).unwrap();
            let leaf = payload["agents"]
                .as_array()
                .unwrap()
                .iter()
                .find(|agent| agent["task"] == "leaf" && agent["binding"].is_string())
                .unwrap();
            self.tool(
                "mx_deliver",
                json!({"binding":leaf["binding"],"text":"Accepted leaf result"}),
            );
        } else if call.ends_with("mx_report_status")
            && self.controls.join("hold-leaf-after-done").exists()
        {
            self.record("leaf-held", Value::Null);
            self.waiting = Some("settle-leaf");
        } else if call.ends_with("mx_delegate") {
            self.waiting = Some(if self.text == "delegate" {
                "finish-main"
            } else {
                "finish-scope"
            });
        } else if call.ends_with("mx_record_evidence") {
            let payload: Value =
                serde_json::from_str(result["contentItems"][0]["text"].as_str().unwrap()).unwrap();
            let summary = if self.controls.join("deferred-commit").exists() {
                "Fixture checked"
            } else {
                "Research complete"
            };
            self.tool(
                "mx_report_status",
                json!({"status":"done","text":summary,
                "evidence_id":payload["evidence_id"]}),
            );
        } else {
            self.finish("completed");
        }
    }

    fn record_leaf(&mut self) {
        let args = if let Ok(commit) = fs::read_to_string(self.controls.join("deferred-commit")) {
            json!({"summary":"[no-change] This fixture only checks the existing commit","commit":commit,
                "checks":["passed: git rev-parse HEAD"]})
        } else if let Ok(links) = fs::read_to_string(self.controls.join("preview-artifact")) {
            // Use the same verified receipt path as an ordinary researcher.
            json!({"summary":"Release documents","artifact":links})
        } else {
            json!({"summary":"Research complete","artifact":"Verified leaf report"})
        };
        self.tool("mx_record_evidence", args);
    }

    fn progress(&mut self) {
        if self
            .late_sample
            .as_ref()
            .is_some_and(|(due, _)| std::time::Instant::now() >= *due)
        {
            let (_, id) = self.late_sample.take().unwrap();
            self.sample_reply(&id);
        }
        if self.sample.is_some() {
            return self.sample_progress();
        }
        if self.waiting == Some("hold-compact") {
            if !self.controls.join("hold-compact").exists() {
                self.waiting = None;
                self.finish_compact();
            }
            return;
        }
        if self.text == "controlled lost tool"
            || (matches!(self.text.as_str(), "wait" | "controlled held tool")
                && self.controls.join("drop-active").exists())
        {
            // Lose the transport without a terminal event or interrupt ack.
            // Held cases let the client enqueue or edit first.
            self.record("peer-loss", Value::Null);
            process::exit(1);
        }
        if self.login && self.controls.join("finish-login").exists() {
            self.login = false;
            fs::remove_file(self.controls.join("signed-out")).unwrap();
            let update = || {
                notify(
                    "account/updated",
                    json!({"authMode":"chatgpt","planType":"plus"}),
                )
            };
            if self.controls.join("login-update-before").exists() {
                update();
            }
            notify(
                "account/login/completed",
                json!({"loginId":format!("login-{}",process::id()),"success":true}),
            );
            if self.controls.join("login-update-after").exists() {
                update();
            }
        }
        if let Some(marker) = self.waiting
            && self.controls.join(marker).exists()
        {
            self.waiting = None;
            if marker == "finish-leaf" {
                self.record_leaf();
            } else {
                self.finish("completed");
            }
        }
    }

    fn answer(&self) -> Value {
        if self.text == "print sheet" {
            return json!({"id":format!("sheet-{}",self.turn),"type":"agentMessage",
                "text":"First line\nLast line"});
        }
        if self.text == "controlled local output" {
            let text = "![Shown](sample.png)\n![New](render.png)\n[Open](context.png)\n```md\n![Ignored](context.png)\n```";
            return json!({"id":format!("reply-{}",self.turn),"type":"agentMessage",
                "phase":"final_answer","text":text});
        }
        json!({"id":format!("reply-{}",self.turn),"type":"agentMessage","text":format!("Received: {}", self.text)})
    }

    fn finish(&mut self, status: &str) {
        if let Some(mut reader) = self.checkout_reader.take() {
            assert!(reader.wait().unwrap().success());
        }
        let streaming = self.sample.take().is_some();
        let mut items = Vec::new();
        if status == "completed" {
            let item = self.answer();
            if self.text == "print sheet" {
                self.stream(&item["id"], "\nLast line");
                notify(
                    "item/completed",
                    json!({"threadId":self.session,"turnId":self.turn,"item":item}),
                );
            } else if !streaming && !self.stream_answer(&item) {
                return;
            }
            items.push(item);
        }
        self.history.insert(
            0,
            json!({"id":self.turn,"status":status,"itemsView":"full","items":items}),
        );
        fs::write(
            self.history_path(),
            serde_json::to_vec(&self.history).unwrap(),
        )
        .unwrap();
        self.record("terminal", json!(status));
        notify(
            "turn/completed",
            json!({"threadId":self.session,"turn":{"id":self.turn,"status":status}}),
        );
    }
}

fn main() {
    let exe = env::current_exe().unwrap();
    let root = exe.ancestors().nth(6).unwrap();
    assert!(exe.starts_with(root.join("artifacts/providers/codex")));
    let controls = root.parent().unwrap().join(".host-e2e");
    let metadata = controls.symlink_metadata().unwrap();
    assert!(metadata.is_dir() && metadata.mode() & 0o777 == 0o700);
    if env::args().nth(1).as_deref() == Some("--side-checkout-reader") {
        rustix::process::setsid().unwrap();
        println!("ready");
        io::copy(&mut io::stdin(), &mut io::sink()).unwrap();
        return;
    }
    library::check_environment(&controls, "codex");
    let pid = process::id();
    // Kernel releases this even on SIGKILL. The parent never signals a recorded PID.
    let lease = File::create_new(controls.join(format!("live-{pid}"))).unwrap();
    lease.lock().unwrap();
    let (tx, incoming) = mpsc::sync_channel(8);
    let mut peer = Peer {
        incoming,
        cwd: PathBuf::new(),
        controls,
        full: !env::args().any(|arg| arg.starts_with("default_permissions=")),
        writable: env::args().any(|arg| arg == r#"default_permissions="multplx-workspace-write""#),
        loaded: false,
        prediction_only: false,
        session: format!("thread{pid}"),
        turn: format!("turn{pid}"),
        text: String::new(),
        login: false,
        waiting: None,
        checkout_reader: None,
        call: None,
        history: Vec::new(),
        script: Vec::new(),
        sample: None,
        sample_text: None,
        late_sample: None,
    };
    thread::spawn(move || {
        for line in io::stdin().lock().lines() {
            if tx
                .send(serde_json::from_str(&line.unwrap()).unwrap())
                .is_err()
            {
                break;
            }
        }
    });
    loop {
        match peer.incoming.recv_timeout(Duration::from_millis(10)) {
            Ok(request) => peer.handle(request),
            Err(mpsc::RecvTimeoutError::Timeout) => (),
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                if peer.loaded && peer.controls.join("observe-shutdown").exists() {
                    peer.record("stdin-closed", Value::Null);
                }
                break;
            }
        }
        peer.progress();
    }
}
