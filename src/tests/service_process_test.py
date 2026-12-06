import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


def lua_quote(value: Path) -> str:
    return '"' + value.as_posix().replace('"', '\\"') + '"'


class ServiceProcessTest(unittest.TestCase):
    def test_service_starts_serves_and_shuts_down(self):
        with tempfile.TemporaryDirectory(prefix="aither-service-test-") as directory:
            temp_root = Path(directory)
            provider_path = temp_root / "provider.lua"
            config_path = temp_root / "service-config.lua"
            provider_path.write_text(
                """
return {
    new = function(options)
        if options.model ~= "process-test-model" or options.mode ~= "local" then
            error("Default embedding provider options were not merged")
        end
        return {
            supports_worker_transport = true,
            ready_async = function(_, readiness_options)
                return type(readiness_options._aither_transport) == "table"
            end,
            embed = function(_, text)
                return { vector = { #text, 1 }, model = "process-test-model" }
            end,
            embed_many = function(_, inputs)
                local results = {}
                for index, text in ipairs(inputs) do
                    results[index] = {
                        vector = { #text, 1 },
                        model = "process-test-model"
                    }
                end
                return results
            end,
            embed_async = function(_, text)
                return { vector = { #text, 1 }, model = "process-test-model" }
            end,
            embed_many_async = function(_, inputs)
                local results = {}
                for index, text in ipairs(inputs) do
                    results[index] = {
                        vector = { #text, 1 },
                        model = "process-test-model"
                    }
                end
                return results
            end
        }
    end
}
""",
                encoding="utf-8",
            )

            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]

            config_path.write_text(
                "return {\n"
                '  deployment = "VM",\n'
                '  host = "127.0.0.1",\n'
                f"  port = {port},\n"
                "  request_timeout_ms = 1000,\n"
                "  runtime = {\n"
                '    embedding = {\n'
                '      provider = "test-provider",\n'
                f"      module_path = {lua_quote(provider_path)}\n"
                "    },\n"
                "  }\n"
                "}\n",
                encoding="utf-8",
            )

            environment = os.environ.copy()
            environment["AITHER_SERVICE_CONFIG"] = str(config_path)
            environment["AITHER_EMBEDDING_MODEL"] = "process-test-model"
            process = subprocess.Popen(
                ["lua", "scripts/aither-service.lua"],
                cwd=ROOT,
                env=environment,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            endpoint = f"http://127.0.0.1:{port}"
            try:
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    if process.poll() is not None:
                        stdout, stderr = process.communicate()
                        self.fail(
                            "service exited before readiness: "
                            f"exit={process.returncode}\nstdout={stdout}\nstderr={stderr}"
                        )
                    try:
                        with urllib.request.urlopen(
                            endpoint + "/healthz",
                            timeout=0.5,
                        ) as response:
                            health = json.loads(response.read())
                            self.assertEqual(response.status, 200)
                            self.assertEqual(health["status"], "ok")
                            break
                    except (urllib.error.URLError, TimeoutError, ConnectionError):
                        time.sleep(0.05)
                else:
                    self.fail("service did not become ready within 10 seconds")

                with urllib.request.urlopen(endpoint + "/readyz", timeout=2) as response:
                    readiness = json.loads(response.read())
                    self.assertEqual(response.status, 200)
                    self.assertEqual(readiness["status"], "ready")

                request = urllib.request.Request(
                    endpoint + "/v1/embeddings",
                    data=json.dumps({"input": "hello"}).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(request, timeout=2) as response:
                    body = json.loads(response.read())
                self.assertEqual(body["embedding"]["model"], "process-test-model")
                self.assertEqual(body["embedding"]["dimensions"], 2)

                if os.name == "posix":
                    process.send_signal(signal.SIGTERM)
                    self.assertEqual(process.wait(timeout=5), 0)
                    stdout, stderr = process.communicate()
                    self.assertIn("Aither service listening on", stdout)
                    self.assertEqual(stderr, "")
                else:
                    process.terminate()
                    process.communicate(timeout=5)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate(timeout=5)


if __name__ == "__main__":
    unittest.main()
