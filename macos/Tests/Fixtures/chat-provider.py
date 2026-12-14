#!/usr/bin/python3
"""Isolated stand-in for the commands used by the native conversation client."""

import json
import os
from pathlib import Path
import struct
import sys
import time


root = Path(os.environ["MX_TEST_CHAT_ROOT"])
home = Path(os.environ.get("MX_TEST_CHAT_HOME", root / "Workspace"))
runtime = root / "Runtime source"
codex_home = os.environ.get("CODEX_HOME")
thread = "7591f52a-4782-436e-b841-2c353913a0c3"
older = "ff6ce0de-a33d-460b-93a5-05d3247ba321"
other = "24b8b80f-d2a0-4b46-87f9-38d88843bb70"
fresh = "50113035-0136-4817-9b10-0d3e9eb36b7a"
invoked = os.environ.get("MX_TEST_CHAT_COMMAND", Path(sys.argv[0]).name)
arguments = sys.argv[1:]


def flag(name):
    return (root / name).exists()


def log(method, **fields):
    line = json.dumps(dict(method=method, **fields), separators=(",", ":")) + "\n"
    with (root / "calls.jsonl").open("a", encoding="utf-8") as stream:
        stream.write(line)


def respond(request, **data):
    return {"id": request["id"], "result": data}


def reject(request, code, message):
    return {"id": request["id"], "error": {"code": code, "message": message}}


def event(method, **params):
    return {"method": method, "params": dict({"threadId": thread}, **params)}


def user(item_id, text, **fields):
    return {"type": "userMessage", "id": item_id, "content": [{"type": "text", "text": text}], **fields}


def agent(item_id, text, **fields):
    return {"type": "agentMessage", "id": item_id, "text": text, **fields}


def metadata_rollout(name, thread_id, assistant_id):
    path = Path(codex_home) / "sessions" / name
    path.parent.mkdir(parents=True, exist_ok=True)
    records = [
        {"type": "session_meta", "payload": {"id": thread_id}},
        {"type": "turn_context", "payload": {"model": "fixture-historical", "effort": "low"}},
        {"type": "response_item", "timestamp": "2026-07-08T14:30:05.789Z", "payload": {
            "id": assistant_id, "type": "message", "role": "assistant",
            "content": [{"type": "output_text", "text": "A historical answer"}],
        }},
    ]
    path.write_text("".join(json.dumps(record) + "\n" for record in records), encoding="utf-8")
    return str(path)


def token_usage(turn_id, used=34_000, limit=258_400, **params):
    return event("thread/tokenUsage/updated", turnId=turn_id, tokenUsage={
        "last": {"totalTokens": used}, "total": {"totalTokens": 980_000}, "modelContextWindow": limit,
    }, **params)


def remote_frame(payload, opcode=1):
    if len(payload) < 126:
        return bytes([0x80 | opcode, len(payload)]) + payload
    return bytes([0x80 | opcode, 126]) + struct.pack("!H", len(payload)) + payload


def json_frame(message):
    return remote_frame(json.dumps(message).encode())


def send_messages(messages):
    sys.stdout.buffer.write(b"".join(map(json_frame, messages)))
    sys.stdout.buffer.flush()


def activity_gate(stage):
    deadline = time.monotonic() + 25
    while not flag("activity-" + stage):
        if time.monotonic() >= deadline:
            raise TimeoutError("Turn activity fixture is waiting for " + stage)
        time.sleep(0.02)


def read_exact(stream, count):
    data = stream.read(count)
    if len(data) != count:
        raise EOFError()
    return data


def websocket_messages():
    import base64
    import hashlib

    stream = sys.stdin.buffer
    headers = {}
    assert stream.readline().startswith(b"GET / HTTP/1.1")
    for header in iter(stream.readline, b"\r\n"):
        if not header:
            return
        key, value = header.split(b":", 1)
        headers[key.lower()] = value.strip()
    token = headers[b"sec-websocket-key"] + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    accept = base64.b64encode(hashlib.sha1(token).digest())
    sys.stdout.buffer.write(b"HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n"
                            + remote_frame(b"fixture-ping", 9))
    sys.stdout.buffer.flush()
    while True:
        try:
            opcode, length = read_exact(stream, 2)
            assert length & 0x80
            length &= 0x7f
            if length == 126:
                length, = struct.unpack("!H", read_exact(stream, 2))
            elif length == 127:
                length, = struct.unpack("!Q", read_exact(stream, 8))
            mask = read_exact(stream, 4)
            payload = bytes(byte ^ mask[i % 4] for i, byte in enumerate(read_exact(stream, length)))
            if opcode == 0x8a:
                log("pong", payload=payload.decode())
            else:
                assert opcode == 0x81
                yield json.loads(payload)
        except EOFError:
            return


def proxy():
    queue_count = 0
    activity_turn = None
    model = "fixture-primary"
    effort = "medium"
    profile = ":read-only"
    policy = "on-request"
    reviewer = "user"
    name = None
    cwd = str(root / "Other Workspace") if flag("managed-wrong-cwd") else str(home)
    pending_start = flag("pending-managed-startup-approval")

    def permission_settings():
        sandbox_type = {":read-only": "readOnly", ":workspace": "workspaceWrite",
                        ":danger-full-access": "dangerFullAccess"}[profile]
        return dict(activePermissionProfile={"id": profile}, approvalPolicy=policy, approvalsReviewer=reviewer,
                    sandboxPolicy={"type": sandbox_type, "networkAccess": profile == ":danger-full-access"})

    for request in websocket_messages():
        method = request.get("method", "reply")
        params = request.get("params", {})
        log(method, request=request, transport="proxy")
        replies = []
        if method == "initialize":
            replies = [respond(request, codexHome=codex_home)]
        elif method == "thread/loaded/list":
            replies = [respond(request, data=[other]) if flag("thread-not-loaded") else
                       respond(request, data=[thread]) if params.get("cursor") == "more"
                       else respond(request, data=[other], nextCursor="more")]
        elif method == "thread/resume":
            path = metadata_rollout("native-history.jsonl", thread, "previous-answer")
            status = {"type": "idle"}
            if pending_start:
                status = {"type": "active", "activeFlags": ["waitingOnApproval"]}
            elif flag("activity-resume-active"):
                status = {"type": "active", "activeFlags": []}
            replies = [respond(request, thread={"id": thread, "status": status, "path": path,
                                                "cwd": cwd, "cliVersion": "0.174.0", "name": name},
                               model=model, modelProvider="fixture-provider", reasoningEffort=effort, cwd=cwd,
                               **({} if flag("permission-state-unavailable") else permission_settings())),
                       token_usage("previous-turn"), token_usage("wrong-turn", used=900_000, threadId=other)]
            if pending_start:
                replies.append(dict(event("item/commandExecution/requestApproval", kind="humanCommand",
                                          command="bin/mx-session-start.sh", availableDecisions=["accept", "decline"]), id=31))
            elif flag("activity-resume-ended"):
                replies.insert(0, event("turn/completed", turn={"id": "resumed-turn", "status": "interrupted"}))
        elif method == "thread/read":
            replies = [respond(request, thread={"id": thread, "model": model, "reasoningEffort": effort, "cwd": cwd, "name": name,
                                                "status": {"type": "active" if flag("codex-command-busy") else "idle"}})]
        elif method == "thread/goal/get":
            goal = {"threadId": other if flag("wrong-goal-thread") else thread, "status": "active",
                    "objective": "Finish the fixture objective", "tokensUsed": 20, "tokenBudget": 100}
            replies = [respond(request, goal=goal if flag("codex-thread-goal") else None)]
        elif method == "account/rateLimits/read":
            assert params == {"threadId": thread}
            if flag("hold-quota"):
                activity_gate("quota")
            if flag("replace-quota-owner"):
                (home / "state" / ".lock").write_text("1\n")
            if flag("switch-quota-account"):
                replies.append(event("account/updated", authMode="chatgpt"))
            main = dict(limitId="codex", planType="plus",
                        primary=dict(windowDurationMins=300, usedPercent=45, resetsAt=1893456000),
                        secondary=dict(windowDurationMins=10080, usedPercent=2, resetsAt=None))
            other_limit = dict(limitId="codex_other", limitName="Other",
                         primary=dict(windowDurationMins=300, usedPercent=0), secondary=None)
            replies.append(reject(request, -32601, "fixture-secret") if flag("reject-quota") else
                           respond(request, rateLimits=main, rateLimitsByLimitId={"codex_other": other_limit, "codex": main}))
        elif method == "config/mcpServer/reload":
            replies = [reject(request, -32601, "fixture-secret") if flag("reject-mcp") else respond(request)]
        elif method == "mcpServerStatus/list":
            assert params["threadId"] == thread and params["detail"] == "toolsAndAuthOnly"
            if params.get("cursor") == "next":
                replies = [respond(request, data=[{"name": "private", "runtimeStatus": "authenticationRequired"}])]
                if flag("mcp-event"):
                    (root / "mcp-event").unlink()
                    replies += [event("mcpServer/startupStatus/updated", threadId=other, status="ready", name="foreign"),
                                event("mcpServer/startupStatus/updated", name="docs", status="ready")]
            else:
                replies = [respond(request, data=[{"name": "docs", "runtimeStatus": "connected",
                                                   "tools": {"query": {"name": "query", "description": "fixture-secret"}}}],
                                   nextCursor="next")]
        elif method == "thread/name/set":
            name = params["name"]
            replies = [respond(request), event("thread/name/updated", threadName=name)]
        elif method == "model/list":
            primary = {"model": "fixture-primary", "displayName": "Fixture Primary", "description": "Primary fixture model",
                       "defaultReasoningEffort": "medium", "supportedReasoningEfforts": [
                           {"reasoningEffort": "medium", "description": "Balanced"},
                           {"reasoningEffort": "high", "description": "More reasoning"}]}
            alternate = {"model": "fixture-alternate", "displayName": "Fixture Alternate", "description": "Alternate fixture model",
                         "defaultReasoningEffort": "low", "supportedReasoningEfforts": [
                             {"reasoningEffort": "low", "description": "Quick"},
                             {"reasoningEffort": "xhigh", "description": "Most reasoning"}]}
            replies = [respond(request, data=[] if flag("alternate-model-removed") else [alternate])
                       if params.get("cursor") == "models-more"
                       else respond(request, data=[primary, {"model": "hidden", "hidden": True}], nextCursor="models-more")]
        elif method == "permissionProfile/list":
            profiles = [{"id": ":read-only", "allowed": True},
                        {"id": ":workspace", "allowed": not flag("workspace-profile-denied")}]
            replies = [respond(request, data=[{"id": ":danger-full-access", "allowed": False}])
                       if params.get("cursor") == "profiles-more"
                       else respond(request, data=profiles, nextCursor="profiles-more")]
        elif method == "configRequirements/read":
            replies = [respond(request, requirements={"allowedApprovalPolicies": ["on-request", "never"],
                                                      "allowedApprovalsReviewers": ["user", "auto_review"]})]
        elif method == "skills/list":
            skills = [{"name": "fixture-workflow", "path": cwd + "/.agents/fixture/SKILL.md", "enabled": True,
                       "description": "Confirmed fixture skill",
                       "interface": {"displayName": "Fixture workflow"}},
                      {"name": "disabled-skill", "path": cwd + "/.agents/disabled/SKILL.md", "enabled": False}]
            replies = [respond(request, data=[{"cwd": cwd, "skills": [] if flag("fixture-skill-removed") else skills}])]
        elif method == "thread/compact/start":
            replies = [respond(request), event("thread/compacted")]
        elif method == "thread/settings/update":
            if flag("thread-settings-unavailable"):
                replies = [reject(request, -32601, "Thread settings unavailable")]
            elif set(params) == {"threadId"}:
                replies = [respond(request)]
            else:
                profile = params.get("permissions", profile)
                policy = params.get("approvalPolicy", policy)
                reviewer = params.get("approvalsReviewer", reviewer)
                model = params.get("model", model)
                effort = params.get("effort", effort)
                replies = [respond(request)]
                if not flag("settings-event-lost"):
                    replies.append(event("thread/settings/updated",
                                         threadSettings=dict(model=model, effort=effort, cwd=cwd, **permission_settings())))
        elif method == "thread/items/list":
            if flag("native-items-history"):
                if params.get("cursor") == "native-older":
                    replies = [respond(request, data=[
                        {"item": agent("earlier-answer", "Earlier response")},
                        {"item": user("earlier-user", "Earlier request"), "startedAtMs": 1783520999000},
                    ])]
                else:
                    replies = [respond(request, data=[
                        {"item": agent("previous-answer", "Previous response")},
                        {"item": user("previous", "Previous request"), "startedAtMs": 1783521000000},
                    ], nextCursor="native-older")]
            else:
                replies = [reject(request, -32601, "Use turns instead")]
        elif method == "thread/turns/list":
            has_older_page = os.environ.get("MX_TEST_NATIVE_OLDER_PAGE") == "1" or flag("native-older-page")
            if flag("native-items-history"):
                replies = [reject(request, -32601, "Use items instead")]
            elif has_older_page and params.get("cursor") == "native-older":
                replies = [respond(request, data=[{"items": [
                    user("earlier-user", "Earlier request", startedAtMs=1783520999000),
                    agent("earlier-answer", "Earlier response"),
                ]}])]
            elif os.environ.get("MX_TEST_CHAT_WORK") == "1":
                replies = [respond(request, data=[{
                    "id": "build", "status": "completed", "durationMs": 134000, "items": [
                        user("question", "Is the sidebar fix ready?", startedAtMs=1783521000000),
                        agent("note", "I’ll check the layout and run the tests.", phase="commentary"),
                        {"type": "reasoning", "id": "summary", "summary": ["Compare the two header centers."],
                         "content": ["Private provider text"]},
                        {"type": "collabAgentToolCall", "id": "helper", "tool": "spawnAgent",
                         "receiverThreadIds": ["layout-review"], "status": "completed"},
                        {"type": "commandExecution", "id": "test", "command": "swift test",
                         "aggregatedOutput": "All layout tests passed.", "durationMs": 17200, "status": "completed"},
                        agent("result", "The sidebar is ready for review.", phase="final_answer",
                              startedAtMs=1783521134000),
                    ],
                }])]
            elif flag("conversation-transition") and thread == older:
                replies = [respond(request, data=[{"items": [agent("resumed-answer", "Resumed conversation response")]}])]
            elif flag("conversation-transition") and thread == fresh:
                replies = [respond(request, data=[])]
            else:
                data = [{"items": [user("previous", "Previous request", startedAtMs=1783521000000),
                                   agent("previous-answer", "Previous response")]}]
                replies = [respond(request, data=data, **({"nextCursor": "native-older"} if has_older_page else {}))]
        elif method == "thread/queue/list":
            replies = [respond(request, data=[{}] * queue_count)]
        elif method == "turn/start":
            message = params["input"][0]["text"]
            turn_id = request.get("params", {})["clientUserMessageId"]
            if os.environ.get("MX_TEST_HOLD_GRAPH_ANSWER") and message.startswith("My reply concerns Task "):
                activity_gate("graph-answer")
            if message == "rejected":
                replies = [reject(request, -32000, "Fixture rejected the turn")]
            elif message == "disconnect":
                sys.stdout.buffer.write(remote_frame(b"", 8))
                sys.stdout.buffer.flush()
                return
            elif message == "finish early":
                replies = [event("turn/started", turn={"id": turn_id}),
                           event("turn/completed", turn={"id": turn_id, "error": {"message": "Turn failed"}}),
                           respond(request, turn={"id": turn_id, "status": "inProgress"})]
            elif message == "Verify turn activity":
                activity_turn = turn_id
                send_messages([respond(request, turn={"id": turn_id, "status": "inProgress"}),
                               event("turn/started", turn={"id": turn_id, "status": "inProgress"}),
                               event("item/completed", turnId=turn_id, item=user("activity-user", message))])
                activity_gate("tool")
                send_messages([event("item/started", turnId=turn_id, item={"type": "commandExecution", "id": "activity-tool"}),
                               event("error", turnId=turn_id, willRetry=True, error={"message": "Retrying quietly"})])
                activity_gate("reply")
                send_messages([event("item/agentMessage/delta", itemId="activity-answer", turnId=turn_id,
                                     delta="Here’s what I found so far.")])
                activity_gate("approval")
                replies = [event("thread/status/changed", status={"type": "active", "activeFlags": ["waitingOnApproval"]}),
                           dict(event("item/commandExecution/requestApproval", turnId=turn_id, command="fixture command"), id=32)]
            elif message == "Send from the Mac app":
                replies = [event("turn/started", turn={"id": turn_id}),
                           event("item/completed", item=user("ui-user", message, startedAtMs=1783521008000)),
                           event("item/completed", item=user("ui-internal", "\u2063MULTPLX_OP: Fixture internal operational message")),
                           event("item/completed", item={"type": "commandExecution", "id": "ui-tool",
                                                         "command": "Fixture internal tool command"}),
                           event("item/started", item=agent("ui-response", "", startedAtMs=1783521009000)),
                           event("item/agentMessage/delta", itemId="ui-response", delta="Streamed reply "),
                           event("item/agentMessage/delta", itemId="ui-response", delta="from the fixture."),
                           token_usage(turn_id, used=41_000),
                           event("turn/completed", turn={"id": turn_id}),
                           respond(request, turn={"id": turn_id, "status": "completed"})]
            elif message == "Stream a long report":
                replies = [respond(request, turn={"id": turn_id, "status": "inProgress"}),
                           event("turn/started", turn={"id": turn_id, "status": "inProgress"}),
                           event("item/completed", item=user(turn_id, message))]
                for section in range(1, 25):
                    paragraph = f"Section {section}. " + "A line of the streamed report. " * 12
                    replies.append(event("item/agentMessage/delta", turnId=turn_id,
                                         itemId=turn_id + "-reply", delta=paragraph + "\n\n"))
                    if section == 12:
                        replies.append(event("item/agentMessage/delta", turnId=turn_id,
                                             itemId=turn_id + "-reply", delta="Report in progress.\n\n"))
                        send_messages(replies)
                        activity_gate("report")
                        replies = []
                replies.extend([event("item/agentMessage/delta", turnId=turn_id,
                                      itemId=turn_id + "-reply", delta="End of the report."),
                                event("turn/completed", turn={"id": turn_id})])
            elif message.startswith("Orchestrator round "):
                replies = [event("turn/started", turn={"id": turn_id}),
                           event("item/completed", item=user(turn_id, message)),
                           event("item/completed", item=agent(turn_id + "-reply", "Reply to " + message)),
                           event("turn/completed", turn={"id": turn_id}),
                           respond(request, turn={"id": turn_id, "status": "completed"})]
            elif message.startswith("Composer root"):
                deadline = time.monotonic() + 5
                while flag("hold-replay-response") and time.monotonic() < deadline:
                    time.sleep(0.02)
                item = {"type": "userMessage", "id": turn_id, "content": params["input"]}
                replies = [event("turn/started", turn={"id": turn_id}),
                           event("item/completed", item=item),
                           event("turn/completed", turn={"id": turn_id}),
                           respond(request, turn={"id": turn_id, "status": "completed"})]
            else:
                current_turn = turn_id
                question = {"id": "answer", "question": "Proceed?"}
                if message == "Review fixture prompts":
                    question.update(isOther=True, options=[{"label": "Use report", "description": "Fixture report"}])
                replies = [event("turn/started", turn={"id": turn_id}),
                           event("turn/completed", turn={"id": "stale", "error": {"message": "Stale failure"}}),
                           event("item/completed", threadId=other, item=agent("ghost", "Unrelated")),
                           event("item/completed", item=user("current", message)),
                           event("item/agentMessage/delta", itemId="current-answer", delta="Streamed "),
                           event("item/agentMessage/delta", itemId="current-answer", delta="reply"),
                           event("error", willRetry=True, error={"message": "Retrying quietly"}),
                           dict(event("item/commandExecution/requestApproval", command="fixture command"), id=19),
                           dict(event("item/permissions/requestApproval", permissions={"network": {"enabled": True}}), id="19"),
                           dict(event("item/tool/requestUserInput", questions=[question]), id=20),
                           respond(request, turn={"id": turn_id, "status": "inProgress"})]
        elif method == "thread/queue/add":
            queue_count += 1
            replies = [respond(request), event("thread/queue/changed"),
                       event("item/completed", item=agent("current-answer", "Streamed reply.")),
                       event("turn/completed", turn={"id": current_turn})]
        elif method == "reply" and request["id"] == 19:
            replies = [event("serverRequest/resolved", requestId="19")]
        elif method == "reply" and request["id"] == 31:
            pending_start = False
            replies = [event("serverRequest/resolved", requestId=31), event("thread/status/changed", status={"type": "idle"})]
        elif method == "reply" and request["id"] == 32:
            send_messages([event("serverRequest/resolved", requestId=32),
                           event("thread/status/changed", status={"type": "active", "activeFlags": []}),
                           event("item/agentMessage/delta", itemId="activity-answer", turnId=activity_turn,
                                 delta=" The check is finishing.")])
            activity_gate("complete")
            if flag("activity-disconnect"):
                sys.stdout.buffer.write(remote_frame(b"", 8))
                sys.stdout.buffer.flush()
                return
            if flag("activity-failed"):
                replies = [event("error", turnId=activity_turn, willRetry=False, error={"message": "Fixture turn failed"})]
            else:
                status = "interrupted" if flag("activity-interrupted") else "completed"
                replies = [event("turn/completed", turn={"id": activity_turn, "status": status})]
        elif method not in ("reply", "initialized"):
            raise ValueError(method)
        send_messages(replies)


def saved(id, cwd, title, timestamp, **metadata):
    return dict(id=id, cwd=str(cwd), name=title, updatedAt=timestamp, **metadata)


def stdio():
    held = None
    for line in sys.stdin:
        request = json.loads(line)
        method = request["method"]
        params = request.get("params", {})
        log(method, request=request, transport="stdio")
        replies = []
        if method == "initialize":
            replies = [respond(request, codexHome=codex_home)]
        elif method == "thread/read":
            if flag("saved-history-metadata"):
                selected = params["threadId"]
                path = metadata_rollout("saved-history.jsonl", selected, "last")
                replies = [respond(request, thread={"id": selected, "path": path})]
            else:
                rollout = Path(codex_home) / "sessions" / "rollout.jsonl"
                replies = [respond(request, thread={"id": thread, "path": str(rollout)})]
        elif method == "thread/list":
            if flag("hold-list"):
                continue
            cwd = params["cwd"]
            workspace = cwd == str(home) or (not flag("strict-history-path") and Path(cwd).resolve() == home.resolve())
            current = saved(thread, cwd if workspace else home, "  Latest conversation  ", 100)
            past = saved(older, runtime, "\u2063MULTPLX_OP: Hidden", 50)
            if flag("repeat-cursor"):
                replies = [respond(request, data=[current], nextCursor="again")]
            elif workspace and params.get("cursor") is None:
                replies = [respond(request, data=[current, saved(other, cwd, "Worker", 120, agentRole="worker"),
                           saved(other, cwd, "Child", 130, parentThreadId=thread)], nextCursor="next")]
            elif workspace:
                replies = [respond(request, data=[current, saved(other, root / "Foreign", "Unrelated", 140)])]
            else:
                replies = [respond(request, data=[past, saved("corrupted-id", runtime, "Invalid", 150)])]
        elif method == "thread/turns/list":
            if flag("hold-read") and held is None and params.get("cursor") is None:
                held = request
                continue
            if held:
                replies.append(respond(held, data=[{"items": [agent("stale-read", "Stale read")]}]))
                held = None
            first = user("first", "Saved request", startedAtMs=1783521000000)
            items = [first, agent("last", "Saved answer")] if params.get("cursor") else [
                first, user("private", "\u2063MULTPLX_OP: Private"), {"type": "commandExecution", "id": "tool"}]
            result = {"data": [{"items": items}]}
            if not params.get("cursor"):
                result["nextCursor"] = "next"
            replies.append(respond(request, **result))
        elif method not in ("initialized", "timeout"):
            raise ValueError(method)
        for reply in replies:
            text = json.dumps(reply)
            print(text[:12], end="", flush=True)
            print(text[12:], flush=True)


def prepare_native_ui(pid):
    import subprocess

    state = home / "state"
    state.mkdir(parents=True)
    control = Path(codex_home) / "app-server-control"
    control.mkdir(parents=True)
    (control / "app-server-control.sock").touch()
    # The shell wrapper owns the fixture and remains live until XCUITest exits.
    marker = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "lstart=", "-o", "command="],
                                     env={"LC_ALL": "C"}, text=True).lstrip().rstrip("\n")
    assert marker
    binding = dict(thread=thread, codex_home=codex_home, executable=str(root / "codex"),
                   owner=dict(pid=pid, marker=marker))
    if flag("conversation-transition"):
        binding.update(socket=str(root / "managed-codex.sock"), cwd=str(home))
    (state / ".codex-idle-hook-ready.json").write_text(json.dumps(binding), encoding="utf-8")
    (state / ".lock").write_text(f"{pid}\n", encoding="utf-8")
    (root / "live").touch()


def composer_task(owner, identifier, title, role, **binding):
    attempt = "attempt-" + identifier
    return {
        "id": identifier, "key": f"{owner}#task:{identifier}", "title": title, "role": role, "state": "running",
        "harness": "claude" if identifier == "nested" else "codex",
        "owner": {"home": str(owner), "state": str(owner / "state"), **binding},
        "attempt": {"id": attempt, "generation": 1}, "brief": {"revision": 3},
        "sessions": [{"current": True, "provider": "tmux", "attempt_id": attempt,
                      "endpoint": "session:mx-" + identifier}],
        "freshness": {"status": "fresh"}, "observation": {"quality": "current", "state": "running"},
    }


def large_task_history(payload):
    portfolio = payload["snapshot"]["portfolio"]
    portfolio["tasks"][0]["decisions"] = [
        {"id": "fixture-answer", "state": "open", "source": "coordination", "brief_revision": 3,
         "answer": None, "question": "Which report should we use?"}
    ]
    documents = [{"label": f"Report {number:04}.md", "source_path": f"/sample/report-{number:04}.md",
                  "url": f"/artifact/data/report-{number:04}.md"} for number in range(1000)]
    payload["artifacts"] = documents
    for number in range(1000):
        identifier = f"history-{number:04}"
        row = {"id": identifier, "key": f"{home}#task:{identifier}", "title": f"Archived report {number:04}",
               "state": "completed" if number % 2 == 0 else "retired",
               "project": {"id": "reports", "display_name": "Reports", "aliases": ["Research documents"]},
               "description": "Research findings. " * (1 if number < 2 else 350)}
        if number == 0:
            row["brief"] = {"research": [item["source_path"] for item in documents]}
        portfolio["tasks"].append(row)


# Only the transcript test enables these two independent Codex sessions. Switching
# agents must reopen the matching rollout through the normal inspect command.
reply_sessions = {"coordinator": "012cfd6b-ecb3-4025-87cc-fb93208b1d20",
                  "nested": "da92eace-6794-43ce-a275-267689887a42"}


def reply_path(task):
    return root / (reply_sessions[task] + ".jsonl")


def reply_receipt(task):
    state = home / "state" if task == "coordinator" else home / "Coordinator Home/state"
    assert Path(os.environ["MX_STATE_OVERRIDE"]) == state
    binding = {"task_id": task, "session_id": reply_sessions[task], "transcript_path": str(reply_path(task)),
               "owner_state": str(state), "backend": "tmux",
               "attempt": {"id": "attempt-" + task, "generation": 1, "brief_revision": 3}}
    return {"provider_session": binding, "transcript_available": True, "binding": "current-task-attempt"}


def record_reply(task, text):
    with reply_path(task).open("a", encoding="utf-8") as stream:
        for role, kind, body in [("user", "input_text", text), ("assistant", "output_text", "Reply to " + text)]:
            message = {"type": "message", "id": f"{task}-{stream.tell()}", "role": role,
                       "content": [{"type": kind, "text": body}]}
            print(json.dumps({"type": "response_item", "payload": message}), file=stream)


def serve_composer_viz():
    # Only the UI fixture serves HTTP. A Chat reconnect starts a fresh
    # observation process and proxy, neither of which needs this stack.
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    import threading
    from urllib.parse import parse_qs, urlsplit

    picker = root / "Picker Files"
    picker.mkdir()
    (picker / "Picked Report.txt").write_bytes(b"Picked attachment bytes.\n")
    (root / "Clipboard report bin.dat").write_bytes(bytes([0x11, 0x23, 0x00, 0xAE, 0x0A]))
    (root / "Remove me.txt").write_bytes(b"Removed bytes")
    (root / "For Nested Worker.txt").write_bytes(b"Exact bytes for the nested worker\n")
    attachment_home = (root.parent / "user/Library/Application Support/Multplx/Attachments").resolve()

    class Viz(BaseHTTPRequestHandler):
        def do_GET(self):
            request = urlsplit(self.path)
            if request.path == "/test-fixture/calls":
                calls = root / "calls.jsonl"
                return self.send_bytes(calls.read_bytes() if calls.is_file() else b"")
            if request.path == "/test-fixture/console-size":
                trace = root / "console-size.txt"
                return self.send_bytes(trace.read_bytes() if trace.is_file() else b"")
            if request.path == "/test-fixture/attachment":
                data = parse_qs(request.query).get("path")
                attachment = Path(data[0]).resolve() if data else None
                if attachment is None or attachment_home not in attachment.parents or not attachment.is_file():
                    return self.send_error(404)
                return self.send_bytes(attachment.read_bytes())
            if request.path == "/test-fixture/reader-resource":
                log("unexpected-reader-request")
                return self.send_error(404)
            if request.path == "/artifact/data/reader.html" and flag("reader.html"):
                return self.send_bytes((root / "reader.html").read_bytes(), "text/html")
            if request.path == "/artifact/data/report-0002.md" and self.server.large_history:
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.end_headers()
                # No Content-Length. Exercise the client's streaming byte limit.
                self.wfile.write(b"x" * (4 * 1024 * 1024 + 1))
                return
            if request.path == "/artifact/data/report-0000.md" and self.server.large_history:
                if not self.server.release_preview.wait(12):
                    return self.send_error(408)
                return self.send_bytes(b"# Archived report\n\nVerified fixture preview.", "text/markdown")
            if request.path != "/api/state":
                return self.send_error(404)
            if flag("poll-redirect"):
                self.send_response(302)
                self.send_header("Location", "/test-fixture/calls")
                self.end_headers()
                return
            if self.server.large_history and self.headers.get("If-None-Match") == '"history"':
                self.send_response(304)
                self.send_header("ETag", '"history"')
                if flag("poll-stale") or self.server.history_failure:
                    self.send_header("X-Multplx-Cache", "stale")
                    self.send_header("X-Multplx-Refresh", "in-flight")
                    self.send_header("X-Multplx-Observation-Age-Ms", "2600")
                if self.server.history_failure:
                    self.send_header("X-Multplx-Refresh-Error", "Fixture unavailable")
                self.end_headers()
                return
            coordinator = composer_task(home, "coordinator", "Fixture Coordinator", "coordinator")
            scope = home / "Coordinator Home"
            worker = composer_task(scope, "nested", "Nested Fixture Worker", "implementer",
                                   parent_id="coordinator", parent_home=str(home))
            worker["attempt"]["generation"] = self.server.fixture_generation
            if self.server.reply_threads:
                worker["harness"] = "codex"
            observed = {"key": "provider-native", "child_id": "native-fixture", "parent_task_key": worker["key"],
                        "provider": "codex", "state": "started", "current_attempt": True}
            payload = {"snapshot": {
                "mx_home": str(home), "roots": {"state": str(home / "state")},
                "primary": {"schema": "mx-primary-observation.v1", "home": str(home), "state": str(home / "state"),
                            "status": "live", "provider": "codex", "identity_verified": True},
                "portfolio": {"schema": "mx-portfolio.v1", "freshness": {"status": "fresh"},
                              "tasks": [coordinator, worker], "native_children": {"records": [observed]}},
            }}
            if flag("reader.html"):
                payload["artifacts"] = [{"label": "Checkout report", "source_path": "/sample/reader.html",
                                         "url": "/artifact/data/reader.html"}]
            if self.server.large_history:
                large_task_history(payload)
                data = json.dumps(payload).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.send_header("ETag", '"history"')
                self.end_headers()
                self.wfile.write(data)
            else:
                self.send_bytes(json.dumps(payload).encode("utf-8"), "application/json")

        def do_POST(self):
            route, _, stage = self.path.rpartition("/")
            if route == "/test-fixture/reader" and stage in ("0", "1"):
                page = root / "reader.html"
                if stage == "0":
                    page.unlink(missing_ok=True)
                else:
                    # Full-height sections make scrolling observable in a signed
                    # app screenshot without relying on the WebKit AX hierarchy.
                    page.write_text(f"""<!doctype html>
<style>body {{ margin: 0; background: #188A49; color: white }}
section {{ height: 100vh }} section + section {{ background: #214BBC }}</style>
<section>Checkout summary<img src="http://127.0.0.1:{self.server.server_port}/test-fixture/reader-resource"></section>
<section>Payment details</section>
<script>document.body.style.background = "red"</script>""", encoding="utf-8")
                return self.send_bytes(b"")
            if route == "/test-fixture/large-history" and stage in ("0", "1", "preview", "failed"):
                self.server.history_failure = stage == "failed"
                if stage == "1":
                    self.server.release_preview.clear()
                else:
                    self.server.release_preview.set()
                self.server.large_history = stage != "0"
                return self.send_bytes(b"")
            if route == "/test-fixture/activity" and stage in ("tool", "reply", "approval", "complete", "report", "graph-answer"):
                (root / ("activity-" + stage)).touch()
                return self.send_bytes(b"")
            if self.path not in ("/test-fixture/attempt/1", "/test-fixture/attempt/2"):
                return self.send_error(404)
            self.server.fixture_generation = int(self.path[-1])
            self.send_bytes(b"")

        def send_bytes(self, body, content_type="application/octet-stream"):
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format, *args):
            pass

    # Give the two-turn test its own endpoint. A failed or interrupted run
    # must never change another process's nested worker from Claude to Codex.
    with ThreadingHTTPServer(("127.0.0.1", 0), Viz) as replies, ThreadingHTTPServer(("127.0.0.1", 0), Viz) as default:
        for server in (default, replies):
            server.fixture_generation = 1
            server.reply_threads = server is replies
            server.large_history = flag("large-history")
            server.history_failure = False
            server.release_preview = threading.Event()
        for task, session in reply_sessions.items():
            header = {"type": "session_meta", "payload": {"id": session}}
            reply_path(task).write_text(json.dumps(header) + "\n", encoding="utf-8")
        threading.Thread(target=replies.serve_forever, daemon=True).start()
        (root / "replies-viz-url").write_text(f"http://127.0.0.1:{replies.server_port}/", encoding="utf-8")
        (root / "composer-viz-url").write_text(f"http://127.0.0.1:{default.server_port}/", encoding="utf-8")
        default.serve_forever()


if invoked == "codex" and arguments[0] == "prepare-native-ui":
    prepare_native_ui(int(arguments[1]))
elif invoked == "codex" and arguments[0] == "serve-composer-viz":
    serve_composer_viz()
elif invoked == "mx" and arguments[0] == "viz" and os.environ.get("MX_TEST_COMPOSER_VIZ"):
    endpoint = "replies-viz-url" if os.environ.get("MX_TEST_REPLY_THREADS") else "composer-viz-url"
    print((root / endpoint).read_text(encoding="utf-8"))
elif invoked == "mx" and arguments[:2] == ["task-session", "inspect"] and os.environ.get("MX_TEST_REPLY_THREADS"):
    print(json.dumps(reply_receipt(arguments[2])))
elif invoked == "mx" and arguments[:2] == ["task-session", "inspect"] and (root / "worker-receipt.json").is_file():
    print((root / "worker-receipt.json").read_text(encoding="utf-8"))
elif invoked == "mx" and arguments[:2] == ["send", "--workspace-primary"]:
    assert arguments[2] == str(home.resolve()) == os.environ["MX_HOME"]
    assert not {"MX_TASK_ID", "MX_REPORT_STATE_OVERRIDE", "MX_STATE_OVERRIDE", "TMUX", "TMUX_PANE"} & os.environ.keys()
    request = json.load(sys.stdin)
    provider, session, text = request["provider"], request["session_id"], request["text"]
    assert request["generation"] == "42:today" and session == "fixture-session"
    log("primary-send", payload=request)
    status = "uncertain" if flag("primary-uncertain") else "manual" if flag("primary-manual") else "submitted"
    if status == "submitted" and not flag("primary-missing-echo"):
        if provider == "cursor":
            path = home / "state/.chat-cursor-fixture-session.jsonl"
            rows = [dict(sessionID=session, turn="new-turn", type=kind, text=body) for kind, body in
                    [("prompt", text), ("response", "Received " + text)]]
        else:
            path = home / "fixture-session.jsonl"
            rows = [dict(sessionId=session, uuid="new-" + role, type=role, message=dict(role=role, content=body))
                    for role, body in [("user", text), ("assistant", "Received " + text)]]
        with path.open("a") as stream:
            for row in rows:
                print(json.dumps(row), file=stream)
    print(json.dumps(dict(schema="mx-workspace-primary-send.v1", provider=provider, session_id=session,
                          generation=request["generation"], status=status)))
elif (invoked == "mx" and arguments[:2] == ["send", "--workspace-task"] and len(arguments) == 3
      and Path(arguments[2]) == home.resolve() and os.environ.get("MX_TEST_COMPOSER_VIZ")):
    payload = json.load(sys.stdin)
    route = payload["route"]
    log("workspace-send", payload=payload, home=arguments[2], env_home=os.environ["MX_HOME"])
    if flag("worker-send-uncertain"):
        sys.exit("error: message may still be in the selected agent's terminal composer; check it before retrying")
    if os.environ.get("MX_TEST_REPLY_THREADS"):
        record_reply(route["task"], payload["text"])
        # The worker received the turn but its caller lost the receipt.
        if payload["text"] == os.environ.get("MX_TEST_LOSE_WORKER_RECEIPT"):
            sys.exit(0)
    print(json.dumps({"schema": "mx-workspace-send.v1", "task": route["task"], "attempt": route["attempt"]}))
elif (invoked == "mx" and arguments[:2] == ["send", "--workspace-console"] and len(arguments) == 3
      and Path(arguments[2]) == home.resolve() and os.environ.get("MX_TEST_COMPOSER_VIZ")):
    payload = json.load(sys.stdin)
    route = payload["route"]
    log("workspace-console", payload=payload)
    if flag("worker-terminal-stale"):
        sys.exit("Fixture terminal changed")
    expected = "claude" if route["task"] == "nested" else "codex"
    if payload["harness"] != expected:
        sys.exit("Fixture provider mismatch")
    pane = "%101" if expected == "claude" else "%100"
    binding = {"socket": str(root / "worker-slash.sock"), "pane": pane}
    if route["backend"] == "herdr":
        session, pane = route["endpoint"].split(":", 1)
        binding = {"session": session, "pane": pane, "terminal": os.environ["MX_TEST_WORKER_HERDR_TERMINAL"]}
    print(json.dumps({"schema": "mx-workspace-console.v1", "task": route["task"], "attempt": route["attempt"],
                      "backend": route["backend"], "harness": expected, "owner": {"pid": 33, "marker": expected},
                      "binding": binding}))
elif invoked == "mx" and arguments[0] == "viz" and os.environ.get("MX_TEST_CHAT_VIZ_EXECUTABLE"):
    runtime_executable = os.environ["MX_TEST_CHAT_VIZ_EXECUTABLE"]
    os.execv(runtime_executable, [runtime_executable] + arguments)
elif invoked == "mx" and arguments == ["primitive", "composer-strip-ghost"]:
    print(sys.stdin.read().split("\033[2m", 1)[0])
elif invoked == "mx" and arguments[0] == "primary-observation":
    log("primary-observation", args=arguments)
    live = flag("live")
    provider = "cursor" if flag("cursor-provider") else "claude" if flag("console-provider") else "codex"
    print(json.dumps(dict(status="live" if live else "unregistered", reason="Fixture owner",
                          provider=provider, identity_verified=live)))
elif invoked == "multplx" and arguments == ["paths"]:
    print(f"home={home}\nroot={runtime}")
elif invoked == "multplx" and arguments == ["--help"]:
    print("multplx chat codex --mx-app-server [thread-id]")
elif invoked == "multplx" and arguments[0] == "doctor" and "--json" in arguments:
    check = arguments[arguments.index("--check") + 1] if "--check" in arguments else None
    log("doctor", home=os.environ["MX_HOME"], check=check, repair="--fix" in arguments)
    if flag("doctor-invalid"):
        print("Invalid diagnostic output")
    else:
        print(json.dumps({"findings": [{"severity": severity, "name": check or severity.lower(),
                                       "message": f"Fixture {severity}"}
                                      for severity in (("PASS",) if check else ("PASS", "WARN", "FAIL"))]}))
    sys.exit(41)
elif invoked == "multplx" and arguments[:3] == ["chat", "codex", "--mx-codex-proxy"]:
    if flag("conversation-transition"):
        binding = json.loads((home / "state/.codex-idle-hook-ready.json").read_text(encoding="utf-8"))
        thread = binding["thread"]
    assert arguments[3:] == [thread, str(root / "managed-codex.sock")]
    proxy()
elif invoked == "multplx" and arguments[:3] == ["chat", "codex", "--mx-codex-stop"] and flag("conversation-transition"):
    route = home / "state/.codex-idle-hook-ready.json"
    binding = json.loads(route.read_text(encoding="utf-8"))
    assert arguments[3:] == [binding["thread"], binding["socket"]]
    log("managed-stop", thread=binding["thread"])
    if flag("transition-stop-refused"):
        sys.exit("Fixture owner has queued work")
    route.rename(root / "ended-conversation.json")
    (root / "live").unlink()
elif invoked == "multplx" and arguments[0] == "chat":
    log("launch", args=arguments, codexHome=codex_home, home=os.environ["MX_HOME"])
    sys.exit("Fixture provider rejected startup")
elif invoked == "tmux":
    log(arguments[2], args=arguments, codexHome=codex_home)
    if arguments[2] == "new-session" and flag("conversation-transition"):
        provider_args = arguments[arguments.index("chat") + 2:]
        if provider_args[0] == "--mx-app-server":
            binding = json.loads((root / "ended-conversation.json").read_text(encoding="utf-8"))
            binding["thread"] = provider_args[1] if len(provider_args) > 1 else fresh
            (home / "state/.codex-idle-hook-ready.json").write_text(json.dumps(binding), encoding="utf-8")
            (root / "live").touch()
    if arguments[2] == "show-options" and flag("console-owned"):
        print("fg=white,bg=blue" if flag("custom-console-style") else "bg=green,fg=black")
    sys.exit(0 if arguments[2] == "new-session" or flag("console-owned") else 1)
elif invoked == "codex" and arguments == ["app-server", "proxy"]:
    proxy()
elif invoked == "codex" and arguments == ["app-server", "--listen", "stdio://"]:
    stdio()
elif invoked == "codex" and arguments[:2] == ["queue", "--thread"]:
    log("queue", args=arguments, codexHome=codex_home)
    if not flag("queue-uncertain"):
        print(f"Queued message {other} for thread {arguments[2]}.")
else:
    sys.exit(f"Unsupported fixture command: {invoked} {arguments}")
