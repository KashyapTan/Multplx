#!/usr/bin/python3 -I
"""Synthetic Cursor Agent with a real bundled Multplx MCP helper."""
import json
import os
import socket
import subprocess
import sys

assert not any(k.startswith('MX_CURSOR_') for k in os.environ)
if sys.argv[2:] == ['status', '--format', 'json']:
    assert sys.stdin.buffer.read(1) == b''
    print(json.dumps(dict(status='authenticated', isAuthenticated=True,
                          hasAccessToken=True, hasRefreshToken=True, userInfo=dict(userId=123))))
    sys.exit(0)
assert sys.argv[-1] == 'acp'


def rpc(**fields):
    return json.dumps(dict(jsonrpc="2.0", **fields)) + '\n'


def send(**fields):
    sys.stdout.write(rpc(**fields))
    sys.stdout.flush()


def expect(method):
    frame = json.loads(input())
    assert frame['method'] == method
    return frame


def option(category, value):
    return dict(category=category, id=category, type="select",
                currentValue=value, options=[dict(value=value)])


send(id=expect("initialize")['id'], result=dict(
    protocolVersion=1, authMethods=[dict(id="cursor_login")],
    agentCapabilities=dict(loadSession=True, sessionCapabilities=dict(list={})) ))
send(id=expect("cursor/list_available_models")['id'],
     result=dict(models=[dict(value="composer")]))
request = json.loads(input())
if request["method"] == "session/list":
    send(id=request['id'], result=dict(sessions=[dict(sessionId='saved', cwd=os.getcwd())]))
    request = expect("session/load")
    assert request["params"]["sessionId"] == "saved"
else:
    assert request["method"] == "session/new"

server, = request["params"]["mcpServers"]
assert server["name"] == "multplx" and server["args"] == ["--cursor-mcp"]
env = {item["name"]: item["value"] for item in server["env"]}
assert set(env) == {"MX_CURSOR_OWNER", "MX_CURSOR_SOCKET", "MX_CURSOR_TOKEN"}
case = os.path.basename(os.getcwd())
ready = dict(sessionId="saved", configOptions=[option("model", "composer"), option("mode", "ask")])
if case == 'missing':
    send(id=request["id"], result=ready)
    assert not sys.stdin.read()
    sys.exit(0)

# Even the vendor process itself cannot impersonate its dedicated helper.
rogue = socket.socket(socket.AF_UNIX)
rogue.connect(env["MX_CURSOR_SOCKET"])
assert rogue.recv(1) == b''
rogue.close()
# A second descendant in the right process group with a copied environment
# is still the wrong image. The owner must retain the legitimate listener.
subprocess.run([sys.executable, '-I', '-c', """
import os, socket
sock = socket.socket(socket.AF_UNIX)
sock.connect(os.environ['MX_CURSOR_SOCKET'])
assert sock.recv(1) == b''
"""], env=env, check=True, timeout=3)
if case == 'bad-token':
    env["MX_CURSOR_TOKEN"] = '0' * 64
helper = subprocess.Popen([server["command"], *server["args"]], env=env, shell=False,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def mcp(method, params, index=None):
    fields = {} if index is None else dict(id=index)
    helper.stdin.write(rpc(method=method, params=params, **fields))
    helper.stdin.flush()
    if index is not None:
        frame = json.loads(helper.stdout.readline())
        assert frame['id'] == index
        return frame


if case == 'bad-token':
    assert not helper.stdout.readline()
    assert not sys.stdin.read()
    sys.exit(0)
assert mcp('initialize', dict(protocolVersion="2025-11-25"), 0)['result']['capabilities']['tools']
# Cursor connects at session creation and can fetch the tools lazily.
deferred = case == "second"
mcp('notifications/initialized', {})
if deferred:
    send(id=request["id"], result=ready)
    turn = expect("session/prompt")
if case == "undiscovered":
    send(id=request["id"], result=ready)
    turn = expect("session/prompt")
    helper.stdin.write(rpc(method="tools/call", params=dict(name="mx_inspect", arguments={}), id=3))
    helper.stdin.flush()
    assert not sys.stdin.read()
    sys.exit(0)
listed = mcp('tools/list', {}, 1)['result']['tools']
assert {'mx_ask','mx_delegate','mx_report_status'} <= {tool['name'] for tool in listed}
assert {'mx_list_capabilities', 'mx_read_skill', 'mx_list_mcp_tools', 'mx_call_mcp'} <= {tool['name'] for tool in listed}
assert "error" in mcp("tools/call", dict(name="unknown", arguments={}), 2)
assert not os.path.exists(env["MX_CURSOR_SOCKET"])
if case == 'early':
    helper.stdin.write(rpc(method="tools/call", params=dict(name="mx_inspect", arguments={}), id=3))
    helper.stdin.flush()
    assert not sys.stdin.read()
    sys.exit(0)
if not deferred:
    send(id=request["id"], result=ready)
    turn = expect("session/prompt")
assert turn["params"]["sessionId"] == "saved"


if case == 'wrong-session':
    # Neither private pipe input alone nor a notification for another
    # session can establish a provider action on the newly submitted turn.
    helper.stdin.write(rpc(method="tools/call", params=dict(name="mx_inspect", arguments={}), id=3))
    helper.stdin.flush()
    send(method="session/update", params=dict(sessionId="other", update=dict(
         sessionUpdate="tool_call", toolCallId="cross", kind="other", status="pending",
         title="multplx: mx_inspect", rawInput=dict(providerIdentifier="multplx",
                                                  toolName="mx_inspect", args={}))))
    assert not sys.stdin.read()
    sys.exit(0)


def update(**fields):
    send(method="session/update", params=dict(sessionId="saved", update=fields))


if case in ('denied', 'preview-allowed', 'preview-denied'):
    args = dict(id="b"*64)
    raw = dict(providerIdentifier="multplx", toolName="mx_read_skill", args=args)
    if case == 'denied':
        call = dict(toolCallId="read", kind="other", title="multplx: mx_read_skill", rawInput=raw)
        update(sessionUpdate="tool_call", status="pending", **call)
    else:
        # Cursor fills in the tool identity after requesting approval.
        key = "call-read\nfc_0"
        update(sessionUpdate="tool_call", status="pending", toolCallId=key, kind="other",
               title="MCP: tool", rawInput={})
        preview = dict(type="text", text="```json\n" + json.dumps(args, indent=2) + "\n```")
        call = dict(toolCallId=key, kind="other", status="pending", title="multplx-mx_read_skill: mx_read_skill",
                    content=[dict(type="content", content=preview)])
    send(id=42, method="session/request_permission", params=dict(
         sessionId="saved", toolCall=call, options=[
             dict(optionId="yes", kind="allow_once", name="Allow"),
             dict(optionId="no", kind="reject_once", name="Reject")]))
    if case != 'denied':
        update(sessionUpdate="tool_call_update", toolCallId=key, title="multplx: mx_read_skill", rawInput=raw)
        update(sessionUpdate="tool_call_update", toolCallId=key, status="in_progress")
    decision = json.loads(input())
    if case == 'preview-allowed':
        assert decision["id"] == 42 and decision["result"]["outcome"]["optionId"] == "yes"
        response = mcp("tools/call", dict(name="mx_read_skill", arguments=args), 3)["result"]
        assert json.loads(response["content"][0]["text"]) == dict(ok=True)
        update(sessionUpdate="tool_call_update", toolCallId=key, status="completed")
        send(id=turn["id"], result=dict(stopReason="end_turn"))
        assert not sys.stdin.read()
        sys.exit(0)
    # A later stdio request from the provider cannot overrule a denied ACP grant.
    assert decision["id"] == 42 and decision["result"]["outcome"]["optionId"] == "no"
    helper.stdin.write(rpc(method="tools/call", params=dict(name="mx_read_skill", arguments=args), id=3))
    helper.stdin.flush()
    assert not sys.stdin.read()
    sys.exit(0)


for i, (name, args) in enumerate([
        ("mx_delegate", dict(items=[dict(id="nested", name="N", role="reviewer", text=case)])),
        ("mx_ask", dict(text=case)),
        ("mx_report_status", dict(status="progress", text=case)),
        ("mx_send", dict(binding='a'*64, text=case)),
        ("mx_list_capabilities", {}),
        ("mx_read_skill", dict(id='b'*64, reference=case)),
        ("mx_list_mcp_tools", dict(id='c'*64)),
        ("mx_call_mcp", dict(id='c'*64, tool="fixture", arguments=json.dumps(dict(text=case)),
                             schema_digest='d'*64))], start=3):
    call = f'{turn["id"]}-{i}'
    update(sessionUpdate="tool_call", toolCallId=call, kind="other", status="pending",
           title="multplx: " + name,
           rawInput=dict(providerIdentifier="multplx", toolName=name, args=args))
    response = mcp("tools/call", dict(name=name, arguments=args), i)["result"]
    assert response["isError"] == (name in ("mx_send", "mx_call_mcp"))
    assert json.loads(response["content"][0]["text"]) == dict(source=case, index=i)
    update(sessionUpdate="tool_call_update", toolCallId=call, status="completed")
send(id=turn["id"], result=dict(stopReason="end_turn"))
assert not sys.stdin.read()
# The host drops its socket even if the vendor keeps MCP stdin open.
assert helper.wait(timeout=2) == 0
