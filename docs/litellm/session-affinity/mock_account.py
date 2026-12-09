"""One fake Bedrock account per port, OpenAI-compatible, for affinity-test.sh.

    python mock_account.py acct-a:9001 acct-b:9002 acct-c:9003

POST /v1/chat/completions answers with the account name as the message content,
so the caller sees which account served each turn.

POST /fail?code=N[&model=M] makes the account fail until /fail?code=0[&model=M]:
  N > 0   answer HTTP N (429, 500, 401, 403, ...)
  N = -1  close the connection without any response (a connection error)
With model=M only requests whose body "model" is M fail. affinity-test.sh gives
every check its own model group (upstream model name = group name), so a check
can break an account for itself without touching the groups of other checks.
"""

import json
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


def serve(name: str, port: int) -> None:
    # model name (or None = every model) -> failure code
    fail = {}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _send(self, code, obj):
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            raw = self.rfile.read(int(self.headers.get("content-length") or 0))
            url = urlsplit(self.path)
            if url.path == "/fail":
                q = parse_qs(url.query)
                fail[q.get("model", [None])[0]] = int(q["code"][0])
                return self._send(200, {str(k): v for k, v in fail.items()})
            try:
                model = json.loads(raw or b"{}").get("model")
            except ValueError:
                model = None
            code = fail.get(model) or fail.get(None) or 0
            if code == -1:
                self.close_connection = True
                self.connection.shutdown(socket.SHUT_RDWR)
                return
            if code:
                return self._send(code, {"error": {"message": f"{name} injected {code}"}})
            self._send(200, {
                "id": "mock", "object": "chat.completion", "created": int(time.time()), "model": "mock",
                "choices": [{"index": 0, "message": {"role": "assistant", "content": name}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
            })

    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()


for spec in sys.argv[1:]:
    account, port = spec.split(":")
    threading.Thread(target=serve, args=(account, int(port)), daemon=True).start()
threading.Event().wait()
