#!/usr/bin/env python3
"""A stand-in for the claude CLI under the Claude Agent SDK, for Clay's tests.

It replays a scenario recorded from the real CLI's stream-json wire
(test/fixtures/agent/claude_sdk/), so the real sidecar
(priv/agent/claude_sdk/turn.mjs) and the real SDK run against it.

FAKE_CLAUDE_SCENARIO names the scenario, or FAKE_CLAUDE_RESUME_SCENARIO when
the SDK passed --resume. FAKE_CLAUDE_LOG gets every line the SDK wrote, plus
the argv. "__CWD__" in a scenario is this process's working directory.

The first scenario line holds the answers to the SDK's control requests:
"initialize", and "settings": "echo" (answer get_settings with the --settings
the SDK passed, as the CLI reports them) or {"errors": [...]} (the CLI dropped
them), and optionally "settings_delay" in seconds, or "initialize_error" to fail initialize. Then each line is one of
  {"emit": line}      write a recorded line
  {"await": "user"}   wait for the SDK's next user message; a result whose
                      user_message_uuids is "__SEEN__" lists the uuids of those taken
                      so far, and an interrupt lists any other user message as still queued
  {"ask": request}    send a can_use_tool request and wait for its answer
  {"await": "interrupt"}   wait for an interrupt request and answer it
  {"sleep": seconds}
  {"exit": code}      exit now
After the last line the CLI waits for stdin to close, as the real one does.
"""

import json
import os
import sys
import time

argv = sys.argv[1:]
resume = any(a == "--resume" or a.startswith("--resume=") for a in argv)
name = os.environ.get("FAKE_CLAUDE_RESUME_SCENARIO") if resume else None
scenario_path = name or os.environ["FAKE_CLAUDE_SCENARIO"]
log = open(os.environ["FAKE_CLAUDE_LOG"], "a", buffering=1)
log.write(json.dumps({"argv": argv}) + "\n")

cwd = os.getcwd()
seen = set()
taken = []
queued = []
with open(scenario_path) as f:
    lines = [json.loads(line.replace("__CWD__", cwd)) for line in f if line.strip()]
header, steps = lines[0], lines[1:]


def flag_settings():
    for i, arg in enumerate(argv):
        if arg == "--settings" and i + 1 < len(argv):
            value = argv[i + 1]
            if value.lstrip().startswith("{"):
                return json.loads(value)
            with open(value) as f:
                return json.load(f)
    return {}


def write(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def answer(request_id, response):
    write({"type": "control_response",
           "response": {"subtype": "success", "request_id": request_id, "response": response}})


def control(request):
    subtype = request["request"]["subtype"]
    if subtype == "initialize" and "initialize_error" in header:
        write({"type": "control_response", "response": {"subtype": "error",
               "request_id": request["request_id"], "error": header["initialize_error"]}})
    elif subtype == "initialize":
        answer(request["request_id"], header["initialize"])
    elif subtype == "get_settings":
        time.sleep(header.get("settings_delay", 0))
        settings = header.get("settings", "echo")
        if settings == "echo":
            answer(request["request_id"], {"effective": flag_settings(), "sources": [], "applied": {}})
        else:
            answer(request["request_id"], {"effective": {}, "sources": [], "applied": {},
                                           "errors": settings["errors"]})
    elif subtype == "interrupt":
        answer(request["request_id"], {"still_queued": list(queued)})
    else:
        answer(request["request_id"], {})
    return subtype


def read_until(predicate):
    """Reads stdin lines, answering control requests, until predicate(line) holds."""
    while True:
        raw = sys.stdin.readline()
        if not raw:
            sys.exit(0)
        log.write(raw if raw.endswith("\n") else raw + "\n")
        message = json.loads(raw)
        if message.get("type") == "control_request":
            subtype = control(message)
            seen.add(subtype)
            if predicate(message, subtype):
                return message
        elif predicate(message, None):
            return message
        elif message.get("type") == "user" and message.get("uuid"):
            queued.append(message["uuid"])


for step in steps:
    if "emit" in step:
        frame = step["emit"]
        if frame.get("user_message_uuids") == "__SEEN__":
            frame = dict(frame, user_message_uuids=list(taken))
        write(frame)
    elif step.get("await") == "user":
        if queued:
            taken.append(queued.pop(0))
        else:
            message = read_until(lambda m, _: m.get("type") == "user")
            if message.get("uuid"):
                taken.append(message["uuid"])
    elif step.get("await") == "interrupt":
        # Stop can come before the turn reaches this point.
        if "interrupt" not in seen:
            read_until(lambda _, subtype: subtype == "interrupt")
    elif "ask" in step:
        request_id = step["ask"]["request_id"]
        write(step["ask"])
        read_until(lambda m, _: m.get("type") == "control_response"
                   and m["response"].get("request_id") == request_id)
    elif "sleep" in step:
        time.sleep(step["sleep"])
    elif "exit" in step:
        sys.exit(step["exit"])

read_until(lambda _m, _s: False)
