#!/usr/bin/env python3
"""Replay measured app-server frames, gated by the real client's requests."""
import argparse
import json
import os
from pathlib import Path
import sys

if "--version" in sys.argv:
    print(os.environ.get("CODEX_TURN_VERSION", "codex-cli 0.166.0"))
    sys.exit(0)
if "app-server" not in sys.argv:
    print(json.dumps({"type": "item.completed", "item": {"type": "agent_message", "text": "SKIP"}}))
    sys.exit(0)
parser = argparse.ArgumentParser()
parser.add_argument("command", choices=["app-server"])
parser.add_argument("-c", action="append")
parser.parse_args()

case = os.environ.get("CODEX_TURN_FIXTURE", "fresh")
# The steer cases replay the interrupt recording, paused at its shell call until turn/steer.
steering = case in ["steer", "steer-refused"]
fixture = "fresh" if case == "missing-resume" else "interrupt" if steering else case
frames = [json.loads(line) for line in (Path(__file__).resolve().parent / (fixture + ".jsonl")).read_text().splitlines()]
cut = next((i for i, f in enumerate(frames) if f.get("method") == "turn/started"), len(frames))
pre, turn = frames[:cut], frames[cut:]
if case == "broken":
    pre, turn = frames, []

def emit(frame):
    print(json.dumps(frame), flush=True)

def logged(text):
    log = os.environ.get("CODEX_TURN_LOG")
    return bool(log) and os.path.exists(log) and text in Path(log).read_text()

def emit_turn():
    global turn
    # Only the first steer turn pauses; the turn a refused steer starts runs through.
    pause = case == "interrupt" or (steering and not logged('"steer"'))
    while turn:
        frame, turn = turn[0], turn[1:]
        if steering and frame.get("id") == 6:
            continue
        if steering and frame.get("method") == "turn/completed":
            frame = json.loads(json.dumps(frame))
            frame["params"]["turn"]["status"] = "completed"
        emit(frame)
        if pause and frame.get("method") == "item/started" and frame["params"]["item"]["type"] == "commandExecution":
            break

for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    if method in ["initialize", "account/read", "account/rateLimits/read"]:
        rid = {"initialize": 1, "account/read": 2, "account/rateLimits/read": 3}[method]
        frame = next(f for f in frames if f.get("id") == rid)
        emit(dict(frame, id=request["id"]))
    elif method in ["thread/start", "thread/resume"]:
        params = request["params"]
        if log := os.environ.get("CODEX_TURN_LOG"):
            with open(log, "a") as output:
                output.write(method + "\n")
        if case == "missing-resume" and method == "thread/resume":
            emit(json.loads((Path(__file__).resolve().parent / "missing-resume.json").read_text()))
            continue
        assert params["approvalPolicy"] == "never"
        is_proposal = "/.clay/proposals/" in params.get("cwd", "")
        if is_proposal:
            assert "sandbox" not in params
            assert 'default_permissions="clay"' in sys.argv
            assert "permissions.clay.network={enabled=true}" in sys.argv
        else:
            assert params.get("sandbox") == "danger-full-access"
            assert 'default_permissions="clay"' not in sys.argv
        assert not any(key.startswith("mcp_servers.") for key in params["config"])
        assert params["config"]["mcp_servers"]["clay"]["required"]
        assert "CLAY_MCP_TOKEN" == params["config"]["mcp_servers"]["clay"]["bearer_token_env_var"]
        # Proposals load the person's hooks, plugins, apps and MCP servers too.
        assert "--disable" not in sys.argv
        assert "notify=[]" not in sys.argv
        assert list(params["config"]["mcp_servers"]) == ["clay"]
        for frame in pre:
            if frame.get("id") in [1, 2, 3]:
                continue
            emit(frame)
    elif method == "turn/start":
        assert request["params"]["model"] == "gpt-6-luna"
        assert request["params"]["effort"] == "low"
        assert request["params"]["input"][0]["type"] == "text"
        emit_turn()
    elif method == "turn/interrupt":
        assert case == "interrupt"
        emit_turn()
    elif method == "turn/steer":
        assert steering
        with open(os.environ["CODEX_TURN_LOG"], "a") as output:
            output.write(json.dumps({"steer": request["params"]}) + "\n")
        if case == "steer":
            emit({"id": request["id"], "result": {"turnId": request["params"]["expectedTurnId"]}})
        else:
            emit({"id": request["id"], "error": {"code": -32600, "message": "no active turn to steer"}})
        emit_turn()

# Closing stdin must be enough to finish a successful turn.
