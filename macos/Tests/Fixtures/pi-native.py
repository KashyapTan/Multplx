"""Exercise the app's Pi client over a private Unix socket with disposable state."""
import json
import os
from pathlib import Path
import socket
import sys
import uuid

home = Path(sys.argv[1])
state = home / "state"
path = sys.argv[2]
session = str(uuid.uuid4())
token = str(uuid.uuid4())
pid = os.getpid()
receipt = dict(schema="mx-pi-native-control.v1", pid=pid, home=str(home), sessionID=session,
               token=token, socketPath=path, supportsSend=True)
snapshot = dict(sessionID=session, model="a", effort="low", transcriptPath=str(home / "activity.jsonl"),
                leafID="leaf", contextWindow=32768, models=[dict(id="a", title="First"), dict(id="b", title="Second")],
                efforts=["low", "high"], commands=[dict(name="effort"), dict(name="todo"), dict(name="bad flag")])


def respond(call):
    if call["token"] != token or call["sessionID"] != session:
        return {"error": "Wrong owner"}
    if call["method"] == "mcp":
        return {"result": dict(sessionID=session, mcpTools={"docs": ["search", "/private/fixture"]})}
    if call["method"] in ("model", "effort"):
        if call.get("expectedModel") != snapshot["model"] or call.get("expectedEffort") != snapshot["effort"]:
            return {"error": "Stale picker"}
        if not (state / "unconfirmed").exists():
            snapshot[call["method"]] = call["id"]
    elif call["method"] == "send":
        if call["leafID"] != snapshot["leafID"]:
            return {"error": "Stale branch"}
        with (state / "received").open("a") as log:
            print(json.dumps(call), file=log)
        if (state / "unconfirmed").exists():
            return {"result": {"sessionID": session}}
        with (home / "activity.jsonl").open("w") as history:
            print(json.dumps(dict(type="session", id=session)), file=history)
            for role, value, parent in [("user", call["text"], None), ("assistant", "Received " + call["text"], "user")]:
                print(json.dumps(dict(type="message", id=role, parentId=parent,
                                      message=dict(role=role, content=value))), file=history)
        snapshot["leafID"] = "assistant"
        return {"result": {"sessionID": session, "submitted": call["requestID"]}}
    elif call["method"] not in ("capabilities", "activity"):
        return {"error": "Unknown operation"}
    return {"result": snapshot}


with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
    server.bind(path)
    server.listen()
    (state / f".pi-native-control.{pid}.json").write_text(json.dumps(receipt))
    (state / ".lock").write_text(str(pid))
    while True:
        client, _ = server.accept()
        with client, client.makefile("rb") as stream:
            response = respond(json.loads(stream.readline()))
            client.sendall(json.dumps(response).encode())
