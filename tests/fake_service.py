"""A stand-in AI service for the end-to-end test: speaks the OpenAI chat format on 127.0.0.1.

It only answers BitBrain's practice request (16 x 16, two options, palette A to E), and the model
name says how:
  fake-good            a reply that is accepted
  fake-bad-then-good   a reply with a row missing, then, once told what was wrong, a good one
  fake-error           HTTP 401 with an error message, as a service does for a wrong key
Any other model, or a request without the key "Bearer test-key-123", gets an error too.
"""
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY = "test-key-123"


def practice_reply(rows=16):
    mug = ["." * 16] * 3 + ["....BBBBBBB....."] * 9 + ["." * 16] * 4
    return {"options": [{"label": "plain mug", "frames": [mug[:rows]]},
                        {"label": "dark mug", "frames": [[r.replace("B", "A") for r in mug]]}]}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, code, payload):
        data = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def error(self, code, message):
        self.send(code, {"error": {"message": message, "type": "invalid_request_error"}})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if self.path != "/v1/chat/completions":
            return self.error(404, "Not found")
        if self.headers.get("Authorization") != "Bearer " + KEY:
            return self.error(401, "Invalid key")
        model, messages = body.get("model"), body.get("messages") or []
        if not messages or messages[0].get("role") != "system" or "practice request" not in str(messages[1:2]):
            return self.error(400, "Not the practice request")
        if model == "fake-error":
            return self.error(401, "Invalid key")
        if model == "fake-good":
            reply = practice_reply()
        elif model == "fake-bad-then-good":
            reply = practice_reply(15 if len(messages) < 4 else 16)
        else:
            return self.error(404, "No such model")
        text = "Here it is.\n```json\n" + json.dumps(reply) + "\n```"
        self.send(200, {"choices": [{"index": 0, "finish_reason": "stop",
                                     "message": {"role": "assistant", "content": text}}]})


def start():
    """Starts the service on a free port; returns (server, base address)."""
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, "http://127.0.0.1:%d/v1" % server.server_address[1]
