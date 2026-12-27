#!/usr/bin/env python3
"""Loopback chat server. The control folder holds port, requests, chat and delay."""
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

control = Path(sys.argv[1])
lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def record(self, body):
        entry = {
            "request": f"{self.command} {self.path}",
            "headers": dict(self.headers.items()),
            "body": body,
        }
        with (control / "requests").open("a") as log:
            log.write(json.dumps(entry) + "\n")

    def do_GET(self):
        # A client following a redirect might change the method.
        with lock:
            self.record(None)
        self.send_error(405)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        with lock:
            self.record(body)
            if not self.path.endswith("/chat/completions"):
                self.send_error(404)
                return
            script = control / "chat"
            replies = json.loads(script.read_text()) if script.exists() else []
            reply = replies.pop(0) if replies else {}
            script.write_text(json.dumps(replies))

        delay = control / "delay"
        if delay.exists():
            time.sleep(float(delay.read_text()))
        status = reply.get("status", 200)
        if status == 0:
            self.close_connection = True
            return
        if status == 200:
            system = body["messages"][0]["content"]
            code = system.splitlines()[1].split()[-1] if "\nPART " in system else ""
            text = reply.get("text", "CODE: {code}\nNONE").replace("{code}", code)
            data = json.dumps({
                "choices": [{"message": {"content": text}}],
                "usage": {"prompt_tokens": reply.get("tokens", 42)},
            }).encode()
        else:
            data = reply.get("text", "failure").encode()
        try:
            self.send_response(status)
            if 300 <= status < 400:
                self.send_header("Location", "/elsewhere")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass  # The caller can give up before a delayed answer.


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    (control / "port.new").write_text(str(server.server_port))
    (control / "port.new").rename(control / "port")
    server.serve_forever()
