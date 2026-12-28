//! ACP integration observations can describe a native tool or a plugin.
//! Neither the metadata nor earlier consent answers a new provider RPC.
use super::*;
use multplx_host::protocol::ReviewReason;

fn update(body: Value) -> Input {
    Input::Frame(json!({"jsonrpc":"2.0","method":"session/update",
        "params":{"sessionId":"saved","update":body}}))
}

#[test]
fn full_access_retains_one_shot_native_and_plugin_consent_across_resume() {
    for role in [
        "orchestrator",
        "coordinator",
        "sub-orchestrator",
        "researcher",
        "implementer",
        "reviewer",
    ] {
        native_consent(role);
    }
}

fn native_consent(role: &str) {
    for plugin in [None, Some("sample-plugin")] {
        let config = Config {
            full_access: true,
            role: role.into(),
            ..config()
        };
        for resume in [false, true] {
            let mut adapter = if resume {
                let mut saved = config.clone();
                saved.resume = Some("saved".into());
                let (mut a, _) = session(&saved);
                let load = a
                    .handle(reply(
                        3,
                        json!({"sessions":[{"sessionId":"saved","cwd":saved.cwd}]}),
                    ))
                    .unwrap();
                assert_eq!(send(&load)["method"], "session/load");
                let ready = a
                    .handle(reply(4, options("agent", "composer", "low")))
                    .unwrap();
                assert!(matches!(
                    ready.last(),
                    Some(Output::Event(Event::Ready { .. }))
                ));
                a.handle(Input::Start {
                    id: "prompt".into(),
                    text: "work".into(),
                })
                .unwrap();
                a
            } else {
                running(&config)
            };
            for (rpc, term, approved) in [(21, "initial", true), (22, "different", false)] {
                let key = format!("lookup-{rpc}");
                let call = json!({"kind":"other","toolCallId":key,"title":"Read entry",
                    "sessionUpdate":"tool_call","status":"pending","rawInput":{"term":term},
                    "_meta":{"mcpServerName":"records","mcpToolName":"lookup","pluginId":plugin}});
                let observation = adapter.handle(update(call.clone())).unwrap();
                assert!(matches!(
                    observation.last(),
                    Some(Output::Event(Event::Tool { active: true, .. }))
                ));
                let out = adapter
                    .handle(Input::Frame(json!({
                        "jsonrpc":"2.0","id":rpc,"method":"session/request_permission",
                        "params":{"sessionId":"saved","toolCall":call,"options":[
                            {"kind":"allow_always","optionId":"all","name":"Always"},
                            {"kind":"reject_once","optionId":"no","name":"Deny"},
                            {"kind":"allow_once","optionId":"one","name":"Only once"}
                        ]}
                    })))
                    .unwrap();
                let [
                    Output::Event(Event::Permission {
                        id,
                        reason,
                        summary,
                    }),
                ] = out.as_slice()
                else {
                    panic!("expected only a consent request, no automatic answer");
                };
                assert_eq!(*reason, ReviewReason::Provider);
                assert!(summary.contains("Full Access") && summary.contains("Cursor requires"));
                let input = Input::Decide {
                    id: id.clone(),
                    allow: approved,
                };
                let decision = adapter.handle(input.clone()).unwrap();
                assert_eq!(send(&decision)["id"], rpc);
                assert_eq!(
                    send(&decision)["result"]["outcome"]["optionId"],
                    if approved { "one" } else { "no" }
                );
                assert_eq!(adapter.handle(input), Err(Error::Stale));
                let state = if approved { "completed" } else { "cancelled" };
                let closed = adapter
                    .handle(update(json!({"sessionUpdate":"tool_call_update",
                    "toolCallId":key,"status":state})))
                    .unwrap();
                assert!(matches!(
                    closed.last(),
                    Some(Output::Event(Event::Tool { active: false, .. }))
                ));
            }
            let end = adapter
                .handle(reply("prompt", json!({"stopReason":"end_turn"})))
                .unwrap();
            assert!(matches!(
                end.last(),
                Some(Output::Event(Event::Ended {
                    status: End::Completed,
                    ..
                }))
            ));
        }
    }
}
