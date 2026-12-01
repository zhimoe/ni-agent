"""Exercise the HTTP API and SSE against a local mock provider.

Usage:
    python3 tests/check_http.py ./ni
"""

import http.client
import http.server
import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request


class Server(http.server.ThreadingHTTPServer):
    def __init__(self, address, handler):
        super().__init__(address, handler)
        self.release = threading.Event()
        self.errors = []


class Provider(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def send_stream(self, content, usage=None):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        payload = {"choices": [{"delta": {"content": content}, "finish_reason": "stop"}]}
        if usage:
            payload["usage"] = usage
        self.wfile.write(("data: " + json.dumps(payload) + "\n\ndata: [DONE]\n\n").encode())
        self.wfile.flush()

    def do_POST(self):
        try:
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            users = [m["content"] for m in request["messages"] if m["role"] == "user"]
            prompt = users[-1] if users else ""
            if prompt == "slow":
                self.server.release.wait(10)
            self.send_stream("http " + prompt)
        except Exception as error:
            self.server.errors.append(repr(error))
            raise


def request(port, method, path, token=None, body=None, headers=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    all_headers = {"Content-Type": "application/json"}
    if token:
        all_headers["Authorization"] = "Bearer " + token
    if headers:
        all_headers.update(headers)
    payload = json.dumps(body).encode() if body is not None else None
    connection.request(method, path, body=payload, headers=all_headers)
    response = connection.getresponse()
    data = response.read()
    connection.close()
    parsed = json.loads(data) if data else {}
    return response.status, parsed


def read_sse(port, token, session_id, events, stop):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    connection.request("GET", f"/v1/sessions/{session_id}/events",
                       headers={"Authorization": "Bearer " + token})
    response = connection.getresponse()
    assert response.status == 200, response.status
    while not stop.is_set():
        line = response.readline()
        if not line:
            break
        text = line.decode("utf-8", "replace").strip()
        if text.startswith("data: "):
            try:
                events.append(json.loads(text[6:]))
            except json.JSONDecodeError:
                pass
    connection.close()


def main():
    binary = sys.argv[1]
    with tempfile.TemporaryDirectory(prefix="ni-http-") as tmp, \
            Server(("127.0.0.1", 0), Provider) as provider:
        threading.Thread(target=provider.serve_forever, daemon=True).start()
        root = Path(tmp)
        workspace = root / "workspace"
        workspace.mkdir()
        agent = root / "agent"
        agent.mkdir()
        (agent / "models.json").write_text(json.dumps({"providers": {"local-test": {
            "baseUrl": f"http://127.0.0.1:{provider.server_port}/v1",
            "api": "openai-completions",
            "models": [{"id": "http", "maxTokens": 4096}],
        }}}), encoding="utf-8")
        env = {key: value for key, value in os.environ.items()
               if key.upper() not in {"HTTPS_PROXY", "HTTP_PROXY"}}
        process = subprocess.Popen(
            [binary, "serve", "--port", "0", "--token", "test-token",
             "--agent-dir", str(agent), "--workspace", str(workspace),
             "--model", "local-test/http", "--api-key", "test-key", "--no-mcp"],
            cwd=workspace, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8")
        try:
            port = None
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and port is None:
                ready, _, _ = select.select([process.stderr], [], [], 0.5)
                if not ready:
                    continue
                line = process.stderr.readline()
                match = re.search(r"127\.0\.0\.1:(\d+)", line)
                if match:
                    port = int(match.group(1))
            assert port, "server did not print a port"

            status, health = request(port, "GET", "/v1/health")
            assert status == 200 and health["status"] == "ok", (status, health)
            status, _ = request(port, "GET", "/v1/sessions")
            assert status == 401, status
            status, models = request(port, "GET", "/v1/models", token="test-token")
            assert status == 200 and any(m["id"] == "http" for m in models["models"]), models

            status, created = request(port, "POST", "/v1/sessions", token="test-token",
                                      body={"cwd": str(workspace)})
            assert status == 201, (status, created)
            session_id = created["sessionId"]

            events = []
            stop = threading.Event()
            reader = threading.Thread(target=read_sse,
                                      args=(port, "test-token", session_id, events, stop),
                                      daemon=True)
            reader.start()
            time.sleep(0.2)

            status, prompt = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                     token="test-token", body={"text": "hello"})
            assert status == 202, (status, prompt)
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if any(event.get("type") == "agent_end" for event in events):
                    break
                time.sleep(0.05)
            assert any(event.get("type") == "agent_end" for event in events), events

            status, messages = request(port, "GET", f"/v1/sessions/{session_id}/messages",
                                       token="test-token")
            assert status == 200 and messages["messages"], messages
            assert "http hello" in json.dumps(messages), messages

            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                token="test-token", body={"text": "slow"})
            assert status == 202
            time.sleep(0.3)
            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                token="test-token", body={"text": "second"})
            assert status == 409, status
            provider.release.set()
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                status, descriptor = request(port, "GET", f"/v1/sessions/{session_id}",
                                             token="test-token")
                if not descriptor.get("busy"):
                    break
                time.sleep(0.05)

            stop.set()
            reader.join(timeout=5)

            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/close",
                                token="test-token")
            assert status == 202, status
            status, _ = request(port, "POST", "/v1/admin/shutdown", token="test-token")
            assert status == 202, status
            process.wait(timeout=10)
            assert process.returncode == 0, process.returncode
        finally:
            if process.poll() is None:
                process.kill()
        assert not provider.errors, provider.errors
        print("HTTP API and SSE checks OK")


if __name__ == "__main__":
    main()
