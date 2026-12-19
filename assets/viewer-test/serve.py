"""Static server for the viewer test page: python3 assets/viewer-test/serve.py [port]

`python3 -m http.server` keeps a listen backlog of 5, and a scene loads more files
than that at once, so the browser sees connection resets.
"""
import functools, http.server, sys
from pathlib import Path


class Server(http.server.ThreadingHTTPServer):
    request_queue_size = 128


handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=str(Path(__file__).parent))
port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
print(f"http://localhost:{port}/", flush=True)
Server(("", port), handler).serve_forever()
