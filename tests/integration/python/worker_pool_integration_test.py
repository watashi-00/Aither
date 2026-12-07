import json
import os
import subprocess
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]
LUA_TEST = Path(__file__).parents[1] / "lua" / "worker_pool_integration_test.lua"


class FakeOllamaServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address):
        super().__init__(address, FakeOllamaHandler)
        self.lock = threading.Lock()
        self.active_requests = 0
        self.peak_active_requests = 0
        self.requests = []
        self.worker_batch_started = 0
        self.worker_batch_gate = threading.Event()


class FakeOllamaHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, _format, *_args):
        return

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        request = json.loads(self.rfile.read(length))
        messages = request.get("messages", [])
        user_content = next(
            (
                message.get("content", "")
                for message in reversed(messages)
                if message.get("role") == "user"
            ),
            "",
        )
        with self.server.lock:
            self.server.active_requests += 1
            self.server.peak_active_requests = max(
                self.server.peak_active_requests,
                self.server.active_requests,
            )
            self.server.requests.append((user_content, messages))

        try:
            if user_content == "cancel-this":
                time.sleep(0.5)
            elif user_content == "timeout-this":
                time.sleep(0.4)
            elif user_content.startswith("concurrent-"):
                time.sleep(0.15)
            elif user_content.startswith("pool-batch-"):
                with self.server.lock:
                    self.server.worker_batch_started += 1
                    if self.server.worker_batch_started == 4:
                        self.server.worker_batch_gate.set()
                if not self.server.worker_batch_gate.wait(timeout=10):
                    raise TimeoutError("worker batch did not reach four active requests")
                time.sleep(3)
            elif user_content == "queued-blocker":
                time.sleep(2.5)

            if user_content == "fail-request":
                body = json.dumps({"error": "fake provider failure"}).encode()
                self.send_response(500)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)
                return

            if user_content == "large-stream":
                rows = [
                    {
                        "model": "fake-model",
                        "message": {"role": "assistant", "content": "x"},
                        "done": False,
                    }
                    for _ in range(512)
                ]
            elif user_content == "history-check":
                rows = [
                    {
                        "model": "fake-model",
                        "message": {"role": "assistant", "content": "history ok"},
                        "done": False,
                    }
                ]
            else:
                rows = [
                    {
                        "model": "fake-model",
                        "message": {"role": "assistant", "content": "hello "},
                        "done": False,
                    },
                    {
                        "model": "fake-model",
                        "message": {"role": "assistant", "content": "world"},
                        "done": False,
                    },
                ]
            rows.append(
                {
                    "model": "fake-model",
                    "message": {"role": "assistant", "content": ""},
                    "done": True,
                    "done_reason": "stop",
                }
            )

            self.send_response(200)
            self.send_header("Content-Type", "application/x-ndjson")
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            for row in rows:
                chunk = json.dumps(row, separators=(",", ":")).encode() + b"\n"
                frame = f"{len(chunk):X}\r\n".encode() + chunk + b"\r\n"
                self.wfile.write(frame)
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            pass
        finally:
            with self.server.lock:
                self.server.active_requests -= 1


class WorkerPoolIntegrationTests(unittest.TestCase):
    def test_runtime_concurrent_streaming_and_limits(self):
        server = FakeOllamaServer(("127.0.0.1", 0))
        server_thread = threading.Thread(target=server.serve_forever, daemon=True)
        server_thread.start()
        environment = os.environ.copy()
        environment["AITHER_TEST_HTTP_PORT"] = str(server.server_address[1])

        try:
            subprocess.run(
                ["lua", str(LUA_TEST)],
                cwd=ROOT,
                env=environment,
                check=True,
                timeout=60,
            )
        finally:
            server.shutdown()
            server.server_close()
            server_thread.join(timeout=2)

        self.assertGreaterEqual(
            server.peak_active_requests,
            4,
            "provider requests did not overlap",
        )
        batch_requests = [
            content for content, _ in server.requests if content.startswith("pool-batch-")
        ]
        self.assertEqual(len(batch_requests), 20)
        self.assertNotIn(
            "queued-timeout",
            [content for content, _ in server.requests],
            "an expired request opened a provider connection while queued",
        )
        self.assertNotIn(
            "queued-cancel",
            [content for content, _ in server.requests],
            "a cancelled request opened a provider connection while queued",
        )
        history_requests = [
            messages
            for content, messages in server.requests
            if content == "history-check"
        ]
        self.assertEqual(len(history_requests), 1)
        self.assertTrue(
            any(
                message.get("role") == "assistant"
                and message.get("content") == "hello world"
                for message in history_requests[0]
            ),
            "successful streamed response was not committed to Agent history",
        )


if __name__ == "__main__":
    unittest.main()
