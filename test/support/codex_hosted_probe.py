"""Exercise Codex's real request tools against a loopback Responses server."""

import json
import os
from pathlib import Path
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


requests = []


class Responses(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append(request)
        response = {
            "id": "probe-response",
            "object": "response",
            "created_at": 1,
            "status": "completed",
            "output": [{
                "id": "probe-message", "type": "message", "role": "assistant",
                "status": "completed",
                "content": [{"type": "output_text", "text": "Probe complete.", "annotations": []}],
            }],
            "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2},
        }
        events = [
            {"type": "response.created", "response": {**response, "status": "in_progress", "output": []}},
            {"type": "response.output_item.done", "output_index": 0, "item": response["output"][0]},
            {"type": "response.completed", "response": response},
        ]
        body = "".join("data: " + json.dumps(event) + "\n\n" for event in events).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def tool_names(request):
    def names(tool):
        return [tool.get("name", tool["type"])] + [
            name for child in tool.get("tools", []) for name in names(child)
        ]

    return [name for tool in request["tools"] for name in names(tool)]


def main():
    exe, seed_args, hosted_args = sys.argv[1], json.loads(sys.argv[2]), json.loads(sys.argv[3])
    server = ThreadingHTTPServer(("127.0.0.1", 0), Responses)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    home = Path(os.environ["CODEX_HOME"])
    home.mkdir()
    (home / "config.toml").write_text(f'''
model = "gpt-5.4"
model_provider = "probe"
web_search = "live"
[agents]
enabled = true
[features]
multi_agent = true
multi_agent_v2 = true
[analytics]
enabled = false
[model_providers.probe]
name = "Loopback probe"
base_url = "http://127.0.0.1:{server.server_port}/v1"
wire_api = "responses"
requires_openai_auth = false
supports_websockets = false
[mcp_servers.clay]
enabled = false
url = "http://127.0.0.1:{server.server_port}/mcp"
''')
    env = {key: os.environ[key] for key in ("PATH", "HOME", "TMPDIR", "CODEX_HOME") if key in os.environ}

    def run(args):
        try:
            result = subprocess.run(
                [exe, *args], env=env, stdin=subprocess.DEVNULL,
                capture_output=True, text=True, timeout=30,
            )
        except subprocess.TimeoutExpired as error:
            raise RuntimeError(f"CLI timed out after {len(requests)} requests: {error.stdout!r} {error.stderr!r}") from None
        if result.returncode:
            raise RuntimeError(result.stdout + result.stderr)
        return [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]

    try:
        seed = run(seed_args)
        session = next(event["thread_id"] for event in seed if event["type"] == "thread.started")
        seed_tools = tool_names(requests[-1])
        saved = list(home.glob("sessions/**/*.jsonl"))
        assert saved, "Codex did not persist the seed thread"
        assert any('"multi_agent_version":"v2"' in path.read_text() for path in saved), "Seed thread did not retain v2"
        hosted_args = [session if arg == "probe-session" else arg for arg in hosted_args]
        run(hosted_args)
        resumed_tools = tool_names(requests[-1])
        fresh_args = [arg for arg in hosted_args if arg not in ("resume", session)]
        run(fresh_args)
        print(json.dumps({"seed": seed_tools, "resumed": resumed_tools, "fresh": tool_names(requests[-1])}))
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


if __name__ == "__main__":
    main()
