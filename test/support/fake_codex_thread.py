"""A stand-in for `codex exec --json` that keeps a thread as Codex 0.160 does.

Usage: fake_codex_thread.py <captured request.json> <log> <codex arguments...>

Each run appends its items to the thread's rollout under
$CODEX_HOME/sessions and sends the captured worker request's developer
prefix plus the whole history to the gateway URL in its arguments; the
rollout's event_msg lines are Codex's own and aren't sent. A resumed thread
with no rollout fails as stale. An ASSEMBLY prompt first calls
check_assembly on Clay's loopback and forwards each picture as an
input_image; a REFUSED prompt is refused before it is sent; a GROW prompt,
or a recap of one, starts a tool call and is refused; a HUGE prompt's tool
call returns 9 MB of text. A thread the gateway says is full is marked so,
and the next run compacts it first: it sends the history with no tools and
a summary prompt, then keeps the user messages and a summary, with Clay's
developer message after them from then on. A thread with a FULL message in
it is full again each time; a resumed LOSE prompt finds it full and its
rollout gone. Failures are reported with the messages Codex 0.160 prints
for them, each first added to the log's .errors sibling (threads.log,
threads.errors).
"""

import http.client
import json
import os
from pathlib import Path
import re
import sys
import urllib.parse
import urllib.request
import uuid

SEND_ERROR = "stream disconnected before completion: error sending request"
FULL = ("Codex ran out of room in the model's context window. Start a new thread or "
        "clear earlier history before retrying.")
SUMMARY = "You are performing a CONTEXT CHECKPOINT COMPACTION."
# Where Clay's developer message goes once the thread has compacted.
CLAY = {"type": "clay_developer"}


def main():
    capture, log, args = sys.argv[1], Path(sys.argv[2]), sys.argv[3:]
    prompt = args[-1]
    thread = args[2] if args[1] == "resume" else str(uuid.uuid4())
    with log.open("a") as out:
        out.write(json.dumps({"args": args[:3], "prompt": prompt}) + "\n")

    rollout = Path(os.environ["CODEX_HOME"], "sessions/2026/10/10",
                   f"rollout-2026-10-10T00-00-00-{thread}.jsonl")
    rollout.parent.mkdir(parents=True, exist_ok=True)
    if args[1] == "resume" and not rollout.exists():
        fail(log, f"no rollout found for thread id {thread}")
    history, full = load(rollout)
    event({"type": "thread.started", "thread_id": thread})
    gateway = re.search(r'base_url="([^"]+)"', argument(args, "model_providers.clay_gateway")).group(1)

    if full:
        history = compact(log, rollout, gateway, capture, history)

    if prompt.startswith("REFUSED"):
        fail(log, '{"error":"context_limit"}')
    if prompt.startswith("LOSE") and args[1] == "resume":
        rollout.unlink()
        fail(log, FULL)
    items = [message("user", "input_text", prompt)]
    if prompt.startswith("GROW") or "\nUser: GROW" in prompt:
        event({"type": "item.started",
               "item": {"type": "mcp_tool_call", "tool": "render", "arguments": {}}})
        save(rollout, items)
        fail(log, '{"error":"context_limit"}')
    if any(text(item).startswith("FULL") for item in history + items):
        save(rollout, items + [{"type": "full"}])
        fail(log, FULL)
    if prompt.startswith("ASSEMBLY"):
        event({"type": "item.started",
               "item": {"type": "mcp_tool_call", "tool": "check_assembly", "arguments": {}}})
        items += check_assembly(argument(args, "mcp_servers.clay.url"), len(history))
    if prompt.startswith("HUGE"):
        event({"type": "item.started",
               "item": {"type": "mcp_tool_call", "tool": "render", "arguments": {}}})
        items += call("huge", [{"type": "input_text", "text": "x" * 9_000_000}])
    save(rollout, items)

    error = post(gateway, capture, history + items)
    if error == FULL:
        save(rollout, [{"type": "full"}])
    if error:
        fail(log, error)

    replies = {"Clay started": "Picked up from the summary.",
               "Clay summarized": "Picked up after summarizing."}
    reply = next((r for start, r in replies.items() if prompt.startswith(start)), "Checked.")
    save(rollout, [message("assistant", "output_text", reply)])
    event({"type": "item.completed", "item": {"type": "agent_message", "text": reply}})
    event({"type": "turn.completed", "usage": {}})


# The rollout's items, as compaction last left them, and whether the thread is full.
def load(rollout):
    history, full = [], False
    lines = rollout.read_text().splitlines() if rollout.exists() else []
    for item in map(json.loads, lines):
        if item.get("type") == "full":
            full = True
        elif item.get("type") == "compacted":
            history, full = item["replacement"], False
        elif item.get("type") != "event_msg":
            history.append(item)
    return history, full


def compact(log, rollout, gateway, capture, history):
    error = post(gateway, capture, history + [message("user", "input_text", SUMMARY)], tools=False)
    if error:
        fail(log, error)
    users = [item for item in history if item.get("role") == "user" and text(item) != SUMMARY]
    summary = message("user", "input_text", "Another language model summarized.")
    replacement = users + [summary, CLAY]
    save(rollout, [{"type": "compacted", "replacement": replacement}])
    return replacement


def text(item):
    content = item.get("content")
    return content[0].get("text", "") if isinstance(content, list) and content else ""


def argument(args, key):
    return next(arg.split("=", 1)[1].strip('"') for arg in args if arg.startswith(key + "="))


def check_assembly(url, n):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                       "params": {"name": "check_assembly", "arguments": {}}}).encode()
    headers = {"Authorization": "Bearer " + os.environ["CLAY_MCP_TOKEN"],
               "Content-Type": "application/json"}
    with urllib.request.urlopen(urllib.request.Request(url, body, headers), timeout=120) as response:
        content = json.loads(response.read())["result"]["content"]

    output = [{"type": "input_text", "text": c["text"]} if c["type"] == "text" else
              {"type": "input_image", "image_url": f"data:{c['mimeType']};base64,{c['data']}"}
              for c in content]
    return call(f"assembly_{n}", output)


def call(id, output):
    return [
        {"type": "custom_tool_call", "call_id": id, "name": "exec", "namespace": "functions",
         "status": "completed",
         "input": "const r = await tools.mcp__clay__check_assembly({});\n"
                  "for (const c of r.content) c.type === 'image' ? image(c) : text(c.text);"},
        {"type": "custom_tool_call_output", "call_id": id, "output": output},
    ]


# Codex prints a 400's body alone, any other status with its line and URL,
# a connection closed while the body is sent as SEND_ERROR, and a stream that
# fails with context_length_exceeded as FULL. A compaction request lists no
# tools. Codex leads with its tools and base instructions, and Clay's
# developer message follows them until the thread compacts.
def post(gateway, capture, history, tools=True):
    request = json.loads(Path(capture).read_text())["request"]
    prefix = [item for item in request["input"] if item.get("role") == "developer"]
    if not tools:
        prefix = [{**prefix[0], "tools": []}, *prefix[1:]]
    lead, clay = prefix[:2], prefix[2:]
    if CLAY not in history:
        history = [CLAY, *history]
    sent = lead + [part for item in history for part in (clay if item == CLAY else [item])]
    body = json.dumps({**request, "input": sent}).encode()
    url = urllib.parse.urlsplit(gateway + "/responses")
    connection = http.client.HTTPConnection(url.hostname, url.port, timeout=60)
    try:
        connection.request("POST", url.path, body, {
            "Content-Type": "application/json",
            "Authorization": "Bearer " + os.environ["CLAY_SESSION_CAPABILITY"],
        })
        response = connection.getresponse()
        answer = response.read().decode()
    except OSError:
        return SEND_ERROR
    finally:
        connection.close()
    if response.status == 200:
        return FULL if '"context_length_exceeded"' in answer else None
    if response.status == 400:
        return answer
    reason = "Payload Too Large" if response.status == 413 else response.reason
    return f"unexpected status {response.status} {reason}: {answer}, url: {gateway}/responses"


def message(role, kind, body):
    part = {"type": kind, "text": body}
    if kind == "output_text":
        part["annotations"] = []
    return {"type": "message", "role": role, "content": [part]}


def save(rollout, items):
    with rollout.open("a") as out:
        for item in items:
            out.write(json.dumps(item) + "\n")


def event(value):
    print(json.dumps(value), flush=True)


def fail(log, message):
    with log.with_suffix(".errors").open("a") as out:
        out.write(message + "\n")
    event({"type": "error", "message": message})
    event({"type": "turn.failed", "error": {"message": message}})
    sys.exit(1)


if __name__ == "__main__":
    main()
