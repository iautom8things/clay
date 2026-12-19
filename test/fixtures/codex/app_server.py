#!/usr/bin/env python3
import json
import os
import signal
import sys
import time

signal.signal(signal.SIGPIPE, signal.SIG_DFL)
scenario = os.environ.get("CODEX_PROBE_SCENARIO", "ok")
assert sys.argv[1:] == ["app-server"]

for line in sys.stdin:
    frame = json.loads(line)
    method = frame.get("method")
    if method == "initialized":
        continue
    if method == "initialize":
        if scenario == "server_error":
            print(json.dumps({"id": frame["id"], "error": {"code": -32603, "message": "fixture failure"}}), flush=True)
            continue
        assert frame["params"]["clientInfo"]["name"] == "Clay"
        assert frame["params"]["capabilities"]["experimentalApi"] is False
        if scenario == "timeout":
            with open(os.path.join(os.environ["CODEX_HOME"], "timeout-reached"), "w") as marker:
                marker.write(method)
            time.sleep(5)
        if scenario == "request":
            print(json.dumps({"id": "server-1", "method": "approval", "params": {}}), flush=True)
            answer = json.loads(sys.stdin.readline())
            assert answer["id"] == "server-1" and answer["error"]["code"] == -32601
        result = {}
    elif method == "account/read":
        account = None if scenario == "signed_out" else {"type": "apiKey"} if scenario == "api_key" else {"type": "chatgpt", "planType": "plus"}
        result = {"account": account}
    elif method == "account/rateLimits/read":
        if scenario == "rate_timeout":
            with open(os.path.join(os.environ["CODEX_HOME"], "rate_timeout-reached"), "w") as marker:
                marker.write(method)
            time.sleep(5)
        if scenario == "rate_closed":
            sys.exit(0)
        if scenario in ("signed_out", "api_key", "missing_limits"):
            print(json.dumps({"id": frame["id"], "error": {"code": -32600, "message": "authentication required to read rate limits"}}), flush=True)
            continue
        result = {"rateLimits": {"primary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1794000000}, "secondary": {"usedPercent": 76, "windowDurationMins": 10080, "resetsAt": 1794385381}}}
    elif method == "model/list":
        result = {"data": [{"model": "test-model", "displayName": "Test Model", "hidden": False, "isDefault": True, "supportedReasoningEfforts": [{"reasoningEffort": "low"}], "defaultReasoningEffort": "low"}]}
    else:
        raise AssertionError(method)
    print(json.dumps({"id": frame["id"], "result": result}), flush=True)
