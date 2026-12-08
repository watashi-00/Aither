import csv
import datetime
import json
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from langchain_ollama import ChatOllama

from run_benchmarks import (
    AitherChatHost,
    CHAT_PROMPT,
    CHAT_TEMPERATURE,
    ROOT,
    build_aither_hosts,
    summarize_chat_streams,
    timed_httpx_chat_stream,
    timed_langchain_chat_stream,
)


MODEL = "benchmark-test-model"
EMBED_MODEL = "benchmark-test-embedding"
SEED = 42
MAX_TOKENS = 16


class OllamaStreamHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def send_json(self, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path != "/api/tags":
            self.send_error(404)
            return
        self.send_json(
            {
                "models": [
                    {
                        "name": MODEL,
                        "model": MODEL,
                        "digest": "chat-test-digest",
                        "size": 1,
                    },
                    {
                        "name": EMBED_MODEL,
                        "model": EMBED_MODEL,
                        "digest": "embedding-test-digest",
                        "size": 1,
                    },
                ]
            }
        )

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        request = json.loads(body)
        self.server.requests.append(request)
        if self.path == "/api/show":
            self.send_json(
                {
                    "details": {
                        "format": "gguf",
                        "family": "test",
                        "parameter_size": "1B",
                        "quantization_level": "Q4_0",
                    }
                }
            )
            return
        if self.path == "/api/embed":
            inputs = request["input"]
            if isinstance(inputs, str):
                inputs = [inputs]
            vector = [float(index + 1) / 768 for index in range(768)]
            self.send_json(
                {
                    "model": request["model"],
                    "embeddings": [vector for _ in inputs],
                }
            )
            return
        if self.path != "/api/chat":
            self.send_error(404)
            return
        model = request["model"]
        events = [
            {
                "model": model,
                "created_at": datetime.datetime.now(
                    datetime.timezone.utc
                ).isoformat(),
                "message": {"role": "assistant", "content": "A vector"},
                "done": False,
            },
            {
                "model": model,
                "created_at": datetime.datetime.now(
                    datetime.timezone.utc
                ).isoformat(),
                "message": {"role": "assistant", "content": " represents meaning."},
                "done": False,
            },
            {
                "model": model,
                "created_at": datetime.datetime.now(
                    datetime.timezone.utc
                ).isoformat(),
                "message": {"role": "assistant", "content": ""},
                "done": True,
                "done_reason": "stop",
                "prompt_eval_count": 8,
                "eval_count": 5,
            },
        ]
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Connection", "close")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        for event in events:
            chunk = json.dumps(event).encode("utf-8") + b"\n"
            self.wfile.write(
                f"{len(chunk):X}\r\n".encode("ascii")
                + chunk
                + b"\r\n"
            )
            self.wfile.flush()
            time.sleep(0.01)
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()
        self.close_connection = True

    def log_message(self, _format, *_args):
        return


class ChatStreamingSmokeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        _, cls.chat_host = build_aither_hosts()
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), OllamaStreamHandler)
        cls.server.requests = []
        cls.server_thread = threading.Thread(
            target=cls.server.serve_forever,
            daemon=True,
        )
        cls.server_thread.start()
        cls.base_url = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.server_thread.join(timeout=5)

    def setUp(self):
        self.server.requests.clear()

    def test_aither_langchain_and_httpx_stream_against_local_fixture(self):
        clients = []
        try:
            aither = AitherChatHost(
                self.chat_host,
                MODEL,
                self.base_url,
                SEED,
                MAX_TOKENS,
            )
            clients.append(aither)
            aither_result = aither.stream("chat-sample-0000", CHAT_PROMPT)

            langchain = ChatOllama(
                model=MODEL,
                base_url=self.base_url,
                temperature=CHAT_TEMPERATURE,
                seed=SEED,
                num_predict=MAX_TOKENS,
                validate_model_on_init=False,
            )
            langchain_result = timed_langchain_chat_stream(langchain, CHAT_PROMPT)

            import httpx

            with httpx.Client(timeout=5.0, trust_env=False) as client:
                httpx_result = timed_httpx_chat_stream(
                    client,
                    MODEL,
                    self.base_url,
                    CHAT_PROMPT,
                    SEED,
                    MAX_TOKENS,
                )

            for result in (aither_result, langchain_result, httpx_result):
                self.assertEqual(result["model"], MODEL)
                self.assertEqual(result["delta_count"], 2)
                self.assertGreater(result["first_delta_ms"], 0)
                self.assertGreater(result["completion_ms"], 0)
                self.assertIsNotNone(result["mean_inter_delta_ms"])
            self.assertIsNotNone(aither_result["stream_open_ms"])
            self.assertIsNone(langchain_result["stream_open_ms"])
            self.assertIsNotNone(httpx_result["stream_open_ms"])

            self.assertEqual(len(self.server.requests), 3)
            for request in self.server.requests:
                self.assertEqual(
                    request["messages"],
                    [{"role": "user", "content": CHAT_PROMPT}],
                )
                self.assertEqual(
                    request["options"]["temperature"],
                    CHAT_TEMPERATURE,
                )
                self.assertEqual(request["options"]["seed"], SEED)
                self.assertEqual(
                    request["options"]["num_predict"],
                    MAX_TOKENS,
                )
                self.assertTrue(request["stream"])
        finally:
            for client in clients:
                client.close()

    def test_chat_summary_uses_sample_values_and_stream_availability(self):
        rows = []
        for client, stream_open_ms in (
            ("aither_native_stream", 3.0),
            ("langchain_ollama_stream", None),
            ("python_httpx_stream", 4.0),
        ):
            rows.append(
                {
                    "client": client,
                    "stream_open_ms": stream_open_ms,
                    "first_delta_ms": 10.0,
                    "mean_inter_delta_ms": 2.0,
                    "completion_ms": 20.0,
                    "delta_count": 4,
                }
            )
        summaries = summarize_chat_streams(rows, samples=2)
        by_client = {summary["client"]: summary for summary in summaries}
        self.assertEqual(
            by_client["aither_native_stream"]["stream_open_median_ms"],
            3.0,
        )
        self.assertIsNone(
            by_client["langchain_ollama_stream"]["stream_open_median_ms"]
        )
        self.assertEqual(
            by_client["python_httpx_stream"]["deltas_per_second"],
            200.0,
        )

    def test_complete_runner_against_fake_ollama_without_gpu_inference(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            output_dir = Path(temporary_directory) / "report"
            command = [
                sys.executable,
                str(ROOT / "benchmarks" / "run_benchmarks.py"),
                "--ollama-url",
                self.base_url,
                "--model",
                EMBED_MODEL,
                "--chat-model",
                MODEL,
                "--samples",
                "2",
                "--warmups",
                "0",
                "--input-chars",
                "64",
                "--chat-samples",
                "2",
                "--chat-warmups",
                "0",
                "--chat-max-tokens",
                str(MAX_TOKENS),
                "--output-dir",
                str(output_dir),
            ]
            completed = subprocess.run(
                command,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=120,
                check=False,
            )
            self.assertEqual(
                completed.returncode,
                0,
                completed.stdout + "\n" + completed.stderr,
            )

            report = (output_dir / "report.md").read_text(encoding="utf-8")
            self.assertIn("## 7. Chat and streaming", report)
            self.assertIn("## 8. Shim and interoperability", report)
            self.assertIn("Run-specific measured ceilings", report)
            self.assertLess(
                report.index("## 7. Chat and streaming"),
                report.index("## 8. Shim and interoperability"),
            )
            with (output_dir / "summary.json").open(encoding="utf-8") as summary_file:
                summary = json.load(summary_file)
            with (output_dir / "environment.json").open(
                encoding="utf-8"
            ) as environment_file:
                environment = json.load(environment_file)
            self.assertEqual(
                environment["configuration"]["resident_agent_counts"],
                [1000, 10000, 20000],
            )
            self.assertEqual(
                environment["configuration"]["scheduler_fake_service_delay_ms"],
                {"minimum": 8, "maximum": 18},
            )
            self.assertEqual(
                environment["configuration"]["scheduler_in_flight_capacities"],
                [1, 16, 64, 256, 1024, 10000, 20000],
            )
            self.assertEqual(
                environment["configuration"]["scheduler_queue_multiplier"],
                2,
            )
            self.assertEqual(
                summary["capacity_envelope"]["resident_aitherons_max_tested"],
                20000,
            )
            self.assertEqual(
                summary["capacity_envelope"]["scheduler_in_flight_max_tested"],
                20000,
            )
            self.assertEqual(
                summary["capacity_envelope"]["scheduler_queue_capacity_at_max"],
                40000,
            )
            self.assertEqual(
                summary["capacity_envelope"]["scheduler_accepted_per_burst_at_max"],
                60000,
            )
            self.assertEqual(len(summary["scheduler"]), 7)
            for scheduler_row in summary["scheduler"]:
                self.assertEqual(
                    int(scheduler_row["submitted"]),
                    int(scheduler_row["completed"]),
                )
                self.assertGreaterEqual(
                    int(scheduler_row["latency_p99_ms"]),
                    int(scheduler_row["latency_p95_ms"]),
                )
            with (output_dir / "scheduler.csv").open(
                encoding="utf-8",
                newline="",
            ) as scheduler_file:
                scheduler_rows = list(csv.DictReader(scheduler_file))
            self.assertEqual(len(scheduler_rows), 7)
            self.assertTrue(
                all(
                    int(row["completed"]) == int(row["submitted"])
                    for row in scheduler_rows
                )
            )
            with (output_dir / "chat_streams.csv").open(
                encoding="utf-8",
                newline="",
            ) as stream:
                chat_rows = list(csv.DictReader(stream))
            self.assertEqual(len(chat_rows), 6)
            self.assertEqual(
                {row["client"] for row in chat_rows},
                {
                    "aither_native_stream",
                    "langchain_ollama_stream",
                    "python_httpx_stream",
                },
            )


if __name__ == "__main__":
    unittest.main()
