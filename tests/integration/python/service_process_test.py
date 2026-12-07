import concurrent.futures
import json
import os
import random
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]


def lua_quote(value: Path) -> str:
    return '"' + value.as_posix().replace('"', '\\"') + '"'


def service_test_environment():
    environment = os.environ.copy()
    for name in tuple(environment):
        if name.startswith("AITHER_"):
            environment.pop(name)
    return environment


class ExtensionCliTest(unittest.TestCase):
    def test_scaffolds_extension_without_overwriting_files(self):
        with tempfile.TemporaryDirectory(prefix="aither-extension-cli-test-") as directory:
            result = subprocess.run(
                [
                    "lua",
                    "aither",
                    "--extension",
                    directory,
                    "--name",
                    "sample-search",
                ],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                {path.name for path in Path(directory).iterdir()},
                {
                    "manifest.lua",
                    "init.lua",
                    "aither-sample-search-1.0.0-1.rockspec",
                    "test_extension.lua",
                },
            )

            rockspec = Path(directory) / "aither-sample-search-1.0.0-1.rockspec"
            rockspec_contents = rockspec.read_text(encoding="utf-8")
            self.assertIn("aither.extensions.sample_search", rockspec_contents)
            rockspec_check = subprocess.run(
                ["lua", "-e", f"assert(loadfile({lua_quote(rockspec)}))"],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(rockspec_check.returncode, 0, rockspec_check.stderr)

            smoke_test = subprocess.run(
                ["lua", "test_extension.lua"],
                cwd=directory,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(smoke_test.returncode, 0, smoke_test.stderr)

            repeated = subprocess.run(
                [
                    "lua",
                    "aither",
                    "--extension",
                    directory,
                    "--name",
                    "sample-search",
                ],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertNotEqual(repeated.returncode, 0)
            self.assertIn("Refusing to overwrite", repeated.stderr)

    def test_luarocks_tree_loads_generated_extension(self):
        if shutil.which("luarocks") is None:
            self.skipTest("LuaRocks is not installed")

        with tempfile.TemporaryDirectory(prefix="aither-luarocks-test-") as directory:
            project = Path(directory) / "extension"
            tree = Path(directory) / "tree"
            project.mkdir()
            generated = subprocess.run(
                [
                    "lua",
                    "aither",
                    "--extension",
                    str(project),
                    "--name",
                    "sample-search",
                ],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(generated.returncode, 0, generated.stderr)

            lua_version = subprocess.run(
                [
                    "lua",
                    "-e",
                    'io.write(_VERSION:match("Lua (%d+%.%d+)"))',
                ],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(lua_version.returncode, 0, lua_version.stderr)

            rockspec = project / "aither-sample-search-1.0.0-1.rockspec"
            installation = subprocess.run(
                [
                    "luarocks",
                    "--lua-version",
                    lua_version.stdout,
                    "--tree",
                    str(tree),
                    "make",
                    str(rockspec),
                ],
                cwd=project,
                capture_output=True,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(installation.returncode, 0, installation.stderr)

            installed_manifest = (
                tree
                / "share"
                / "lua"
                / lua_version.stdout
                / "aither"
                / "extensions"
                / "sample_search"
                / "manifest.lua"
            )
            self.assertTrue(installed_manifest.is_file())

            load_extension = (
                "local runtime = require('aither').new({debug = false, timeout = 1})\n"
                "runtime:start()\n"
                "local loaded = runtime:load_extensions({\n"
                f"  sources = {{{{type = 'luarocks', tree = {lua_quote(tree)}}}}},\n"
                "  enabled = {'com.example.sample-search'}\n"
                "})\n"
                "assert(#loaded == 1 and loaded[1].state == 'STARTED')\n"
                "local result = runtime:invoke_extension('com.example.sample-search', 'run', {})\n"
                "assert(result.message == 'Hello from sample-search')\n"
                "runtime:stop()\n"
            )
            loaded = subprocess.run(
                ["lua", "-e", load_extension],
                cwd=ROOT,
                env={
                    **os.environ,
                    "LUA_PATH": (
                        f"{ROOT / 'src' / '?.lua'};"
                        f"{ROOT / 'src' / '?' / 'init.lua'};;"
                    ),
                },
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(loaded.returncode, 0, loaded.stderr)


class ServiceProcessTest(unittest.TestCase):
    def test_embedding_environment_secrets_and_https_mode(self):
        config_loader = (
            'local config = require("aither.service.main").load_config()\n'
            "local embedding = config.runtime.embedding\n"
            'local provider = require("aither.providers.ollama.embeddings").new(embedding)\n'
            'assert(provider.mode == "cloud")\n'
            'assert(provider.base_url == "https://ollama.com")\n'
            'assert(provider.api_key == "process-test-secret")\n'
        )
        with tempfile.TemporaryDirectory(prefix="aither-service-config-test-") as directory:
            secret_path = Path(directory) / "embedding-api-key"
            secret_path.write_text("process-test-secret\n", encoding="utf-8")
            base_environment = os.environ.copy()
            for name in (
                "AITHER_SERVICE_CONFIG",
                "AITHER_EMBEDDING_API_KEY",
                "AITHER_EMBEDDING_API_KEY_FILE",
            ):
                base_environment.pop(name, None)
            base_environment["AITHER_EMBEDDING_MODEL"] = "config-test-model"
            base_environment["AITHER_EMBEDDING_BASE_URL"] = "https://ollama.com"

            for variable, value in (
                ("AITHER_EMBEDDING_API_KEY", "process-test-secret"),
                ("AITHER_EMBEDDING_API_KEY_FILE", str(secret_path)),
            ):
                environment = base_environment.copy()
                environment[variable] = value
                result = subprocess.run(
                    ["lua", "-e", config_loader],
                    cwd=ROOT,
                    env=environment,
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)

            environment = base_environment.copy()
            environment["AITHER_EMBEDDING_API_KEY"] = "process-test-secret"
            environment["AITHER_EMBEDDING_API_KEY_FILE"] = str(secret_path)
            result = subprocess.run(
                ["lua", "-e", config_loader],
                cwd=ROOT,
                env=environment,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("cannot both be set", result.stderr)

    def test_chat_environment_secrets_and_https_mode(self):
        config_loader = (
            'local config = require("aither.service.main").load_config()\n'
            "local chat = config.runtime.chat\n"
            'assert(chat.provider == "ollama")\n'
            'assert(chat.model == "config-test-chat-model")\n'
            'local provider = require("aither.providers.ollama.chat").new(chat)\n'
            'assert(provider.mode == "cloud")\n'
            'assert(provider.base_url == "https://ollama.com")\n'
            'assert(provider.api_key == "process-test-chat-secret")\n'
        )
        with tempfile.TemporaryDirectory(
            prefix="aither-service-chat-config-test-"
        ) as directory:
            secret_path = Path(directory) / "chat-api-key"
            secret_path.write_text("process-test-chat-secret\n", encoding="utf-8")
            base_environment = service_test_environment()
            base_environment["AITHER_EMBEDDING_MODEL"] = "config-test-model"
            base_environment["AITHER_CHAT_MODEL"] = "config-test-chat-model"
            base_environment["AITHER_CHAT_BASE_URL"] = "https://ollama.com"

            for variable, value in (
                ("AITHER_CHAT_API_KEY", "process-test-chat-secret"),
                ("AITHER_CHAT_API_KEY_FILE", str(secret_path)),
            ):
                environment = base_environment.copy()
                environment[variable] = value
                result = subprocess.run(
                    ["lua", "-e", config_loader],
                    cwd=ROOT,
                    env=environment,
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)

            environment = base_environment.copy()
            environment["AITHER_CHAT_API_KEY"] = "process-test-chat-secret"
            environment["AITHER_CHAT_API_KEY_FILE"] = str(secret_path)
            result = subprocess.run(
                ["lua", "-e", config_loader],
                cwd=ROOT,
                env=environment,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("cannot both be set", result.stderr)

    def test_service_chat_embeddings_and_rag_end_to_end(self):
        embedding_provider = """
local vocabulary = { "aither", "runtime", "embedding", "security" }

local function embed(text)
    local normalized = " " .. text:lower() .. " "
    local vector = {}
    for index, word in ipairs(vocabulary) do
        vector[index] = normalized:match("%f[%w]" .. word .. "%f[%W]") and 1 or 0
    end
    return { vector = vector, model = "e2e-embedding-model" }
end

return {
    new = function(options)
        return {
            supports_worker_transport = true,
            ready_async = function(_, request_options)
                return type(request_options._aither_transport) == "table"
            end,
            embed = function(_, text)
                return embed(text)
            end,
            embed_many = function(_, inputs)
                local results = {}
                for index, text in ipairs(inputs) do
                    results[index] = embed(text)
                end
                return results
            end,
            embed_async = function(_, text)
                return embed(text)
            end,
            embed_many_async = function(_, inputs)
                local results = {}
                for index, text in ipairs(inputs) do
                    results[index] = embed(text)
                end
                return results
            end
        }
    end
}
"""
        chat_provider = """
local function response(messages, model)
    local content = "E2E answer based on context: "
        .. messages[#messages].content
    return {
        message = { role = "assistant", content = content },
        model = model,
        finish_reason = "stop",
        usage = { prompt_tokens = 3, completion_tokens = 4, total_tokens = 7 }
    }
end

return {
    new = function(options)
        local model = options.model
        return {
            supports_worker_transport = true,
            service_option_allowlist = { temperature = true },
            ready_async = function(_, request_options)
                return type(request_options._aither_transport) == "table"
            end,
            chat = function(_, messages)
                return response(messages, model)
            end,
            chat_stream = function(_, messages, request_options)
                assert(type(request_options._aither_transport) == "table")
                local completed = response(messages, model)
                local sent_delta = false
                local sent_completion = false
                return {
                    next = function()
                        if not sent_delta then
                            sent_delta = true
                            return {
                                type = "delta",
                                content = completed.message.content
                            }
                        end
                        if not sent_completion then
                            sent_completion = true
                            return { type = "completed", response = completed }
                        end
                    end,
                    close = function() end
                }
            end
        }
    end
}
"""
        with tempfile.TemporaryDirectory(
            prefix="aither-service-e2e-"
        ) as directory:
            temp_root = Path(directory)
            embedding_path = temp_root / "embedding.lua"
            chat_path = temp_root / "chat.lua"
            config_path = temp_root / "service-config.lua"
            embedding_path.write_text(embedding_provider, encoding="utf-8")
            chat_path.write_text(chat_provider, encoding="utf-8")

            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]

            config_path.write_text(
                "return {\n"
                '  deployment = "VM",\n'
                '  host = "127.0.0.1",\n'
                f"  port = {port},\n"
                "  request_timeout_ms = 10000,\n"
                "  runtime = {\n"
                "    embedding = {\n"
                '      provider = "e2e-embedding",\n'
                f"      module_path = {lua_quote(embedding_path)},\n"
                '      model = "e2e-embedding-model",\n'
                '      mode = "local"\n'
                "    },\n"
                "    chat = {\n"
                '      provider = "e2e-chat",\n'
                f"      module_path = {lua_quote(chat_path)},\n"
                '      model = "e2e-chat-model"\n'
                "    }\n"
                "  }\n"
                "}\n",
                encoding="utf-8",
            )

            environment = service_test_environment()
            environment["AITHER_SERVICE_CONFIG"] = str(config_path)
            environment["AITHER_SERVICE_TOKEN"] = "e2e-service-token"
            process = subprocess.Popen(
                ["lua", "scripts/aither-service.lua"],
                cwd=ROOT,
                env=environment,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            endpoint = f"http://127.0.0.1:{port}"
            headers = {
                "Authorization": "Bearer e2e-service-token",
                "Content-Type": "application/json",
            }

            def post(path, payload):
                request = urllib.request.Request(
                    endpoint + path,
                    data=json.dumps(payload).encode("utf-8"),
                    headers=headers,
                    method="POST",
                )
                with urllib.request.urlopen(request, timeout=5) as response:
                    return response.status, response.headers, response.read()

            try:
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    if process.poll() is not None:
                        stdout, stderr = process.communicate()
                        self.fail(
                            "service exited before health check: "
                            f"exit={process.returncode}\nstdout={stdout}\nstderr={stderr}"
                        )
                    try:
                        with urllib.request.urlopen(endpoint + "/healthz", timeout=0.5) as response:
                            self.assertEqual(response.status, 200)
                            self.assertEqual(
                                json.loads(response.read())["status"],
                                "ok",
                            )
                            break
                    except (urllib.error.URLError, TimeoutError, ConnectionError):
                        time.sleep(0.05)
                else:
                    self.fail("service did not start within 10 seconds")

                with urllib.request.urlopen(endpoint + "/readyz", timeout=3) as response:
                    self.assertEqual(response.status, 200)
                    self.assertEqual(json.loads(response.read())["status"], "ready")

                status, _, body = post("/v1/chat", {
                    "messages": [
                        {"role": "system", "content": "Answer using the request context."},
                        {"role": "user", "content": "Say hello from the E2E test."},
                    ],
                    "options": {"temperature": 0.1},
                })
                chat_response = json.loads(body)
                self.assertEqual(status, 200)
                self.assertEqual(chat_response["model"], "e2e-chat-model")
                self.assertEqual(chat_response["finish_reason"], "stop")
                self.assertIn("Say hello from the E2E test.", chat_response["message"]["content"])

                status, stream_headers, stream_body = post("/v1/chat/stream", {
                    "messages": [
                        {"role": "user", "content": "Stream this response."},
                    ],
                })
                stream_text = stream_body.decode("utf-8")
                self.assertEqual(status, 200)
                self.assertTrue(
                    stream_headers.get("Content-Type", "").startswith("text/event-stream")
                )
                self.assertIn("event: delta\n", stream_text)
                self.assertIn("Stream this response.", stream_text)
                self.assertIn("event: completed\n", stream_text)

                status, _, body = post("/v1/embeddings", {
                    "input": "aither runtime embedding",
                })
                single_embedding = json.loads(body)["embedding"]
                self.assertEqual(status, 200)
                self.assertEqual(single_embedding["model"], "e2e-embedding-model")
                self.assertEqual(single_embedding["dimensions"], 4)

                status, _, body = post("/v1/embeddings", {
                    "inputs": ["aither runtime embedding", "security"],
                })
                embedding_response = json.loads(body)
                self.assertEqual(status, 200)
                self.assertEqual(len(embedding_response["embeddings"]), 2)
                self.assertEqual(
                    embedding_response["embeddings"][0]["model"],
                    "e2e-embedding-model",
                )
                self.assertEqual(
                    embedding_response["embeddings"][0]["dimensions"],
                    4,
                )

                status, _, body = post("/v1/documents/index", {
                    "documents": [
                        {
                            "id": "aither-runtime-doc",
                            "text": "Aither runtime embedding pipeline stores useful vectors.",
                            "metadata": {"source": "e2e"},
                        },
                        {
                            "id": "security-doc",
                            "text": "Security policy controls access tokens.",
                            "metadata": {"source": "e2e"},
                        },
                    ],
                })
                self.assertEqual(status, 200)
                self.assertEqual(json.loads(body)["indexed"], 2)

                status, _, body = post("/v1/retrieve", {
                    "query": "aither runtime embedding",
                    "limit": 2,
                })
                retrieval_response = json.loads(body)
                self.assertEqual(status, 200)
                self.assertEqual(
                    retrieval_response["results"][0]["document"]["id"],
                    "aither-runtime-doc",
                )
                self.assertEqual(
                    retrieval_response["results"][0]["document"]["metadata"]["source"],
                    "e2e",
                )
                context = retrieval_response["results"][0]["document"]["text"]

                status, _, body = post("/v1/chat", {
                    "messages": [
                        {
                            "role": "user",
                            "content": (
                                "Answer using only this retrieved context: " + context
                            ),
                        },
                    ],
                })
                rag_response = json.loads(body)
                self.assertEqual(status, 200)
                self.assertIn(context, rag_response["message"]["content"])

                request = urllib.request.Request(
                    endpoint + "/metrics",
                    headers={"Authorization": "Bearer e2e-service-token"},
                )
                with urllib.request.urlopen(request, timeout=3) as response:
                    metrics = response.read().decode("utf-8")
                self.assertIn('route="/v1/chat",result="success"', metrics)
                self.assertIn('route="/v1/chat/stream",result="success"', metrics)

                self.assertIsNone(process.poll(), "service exited during E2E requests")
            finally:
                if process.poll() is None:
                    if os.name == "posix":
                        process.send_signal(signal.SIGTERM)
                    else:
                        process.terminate()
                stdout, stderr = process.communicate(timeout=10)
                if os.name == "posix":
                    self.assertEqual(process.returncode, 0, stderr)
                self.assertIn("Aither service listening on", stdout)

    def test_service_config_rejects_unknown_top_level_keys(self):
        with tempfile.TemporaryDirectory(prefix="aither-service-config-test-") as directory:
            config_path = Path(directory) / "service-config.lua"
            config_path.write_text(
                "return {\n"
                "  unexpected_service_key = true,\n"
                "  runtime = {\n"
                '    embedding = { provider = "ollama", model = "config-test-model" }\n'
                "  }\n"
                "}\n",
                encoding="utf-8",
            )
            environment = os.environ.copy()
            environment["AITHER_SERVICE_CONFIG"] = str(config_path)
            result = subprocess.run(
                [
                    "lua",
                    "-e",
                    'require("aither.service.main").load_config()',
                ],
                cwd=ROOT,
                env=environment,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(
                "Unknown service configuration key: unexpected_service_key",
                result.stderr,
            )

    def test_service_config_accepts_extension_sources(self):
        with tempfile.TemporaryDirectory(prefix="aither-service-config-test-") as directory:
            config_path = Path(directory) / "service-config.lua"
            config_path.write_text(
                "return {\n"
                "  extensions = {\n"
                "    sources = {{ type = \"luarocks\", tree = \".luarocks\" }},\n"
                "    enabled = { \"com.acme.search\" }\n"
                "  },\n"
                "  runtime = {\n"
                "    embedding = { provider = \"ollama\", model = \"config-test-model\" }\n"
                "  }\n"
                "}\n",
                encoding="utf-8",
            )
            environment = service_test_environment()
            environment["AITHER_SERVICE_CONFIG"] = str(config_path)
            result = subprocess.run(
                [
                    "lua",
                    "-e",
                    'local config = require("aither.service.main").load_config(); '
                    'assert(config.extensions.enabled[1] == "com.acme.search"); '
                    'assert(config.extensions.sources[1].type == "luarocks")',
                ],
                cwd=ROOT,
                env=environment,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_service_starts_configured_extension(self):
        with tempfile.TemporaryDirectory(prefix="aither-service-extension-test-") as directory:
            temp_root = Path(directory)
            config_path = temp_root / "service-config.lua"
            marker_path = temp_root / "extension-started"
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]

            config_path.write_text(
                "return {\n"
                f"  port = {port},\n"
                "  extensions = {\n"
                "    sources = {\n"
                "      { type = \"local\", path = "
                + lua_quote(ROOT / "tests/fixtures/extensions-service")
                + " },\n"
                "    },\n"
                "    enabled = { \"example.service-startup\" },\n"
                "    config = {\n"
                "      [\"example.service-startup\"] = { marker_path = "
                + lua_quote(marker_path)
                + " },\n"
                "    },\n"
                "  },\n"
                "  runtime = {\n"
                "    embedding = {\n"
                "      provider = \"ollama\",\n"
                "      model = \"service-extension-test-model\",\n"
                "    },\n"
                "  },\n"
                "}\n",
                encoding="utf-8",
            )
            environment = service_test_environment()
            environment["AITHER_SERVICE_CONFIG"] = str(config_path)
            environment["AITHER_EMBEDDING_MODEL"] = "service-extension-test-model"
            config_check = subprocess.run(
                [
                    "lua",
                    "-e",
                    'local config = require("aither.service.main").load_config(); '
                    'assert(config.extensions.enabled[1] == "example.service-startup"); '
                    'assert(config.extensions.config["example.service-startup"].marker_path)',
                ],
                cwd=ROOT,
                env=environment,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(config_check.returncode, 0, config_check.stderr)
            process = subprocess.Popen(
                ["lua", "scripts/aither-service.lua"],
                cwd=ROOT,
                env=environment,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline and not marker_path.exists():
                    if process.poll() is not None:
                        stdout, stderr = process.communicate()
                        self.fail(
                            "service exited before extension startup: "
                            f"exit={process.returncode}\nstdout={stdout}\nstderr={stderr}"
                        )
                    time.sleep(0.05)
                if not marker_path.exists():
                    process.terminate()
                    stdout, stderr = process.communicate(timeout=5)
                    self.fail(
                        "extension start hook did not run\n"
                        f"stdout={stdout}\nstderr={stderr}"
                    )

                with urllib.request.urlopen(
                    f"http://127.0.0.1:{port}/healthz",
                    timeout=5,
                ) as response:
                    self.assertEqual(response.status, 200)

                process.terminate()
                stdout, stderr = process.communicate(timeout=5)
                self.assertIn("Aither service listening on", stdout)
                self.assertEqual(stderr, "")
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate(timeout=5)

    def assert_parser_requests_are_safe(self, port):
        host_header = f"Host: 127.0.0.1:{port}\r\n".encode("ascii")
        requests = [
            b"GET /healthz HTTP/1.1\r\n" + host_header + b"\r\n",
            b"GET /healthz HTTP/1.1\r\n" + host_header + b"X-Partial: value\r\n",
            b"GET /healthz HTTP/1.1\r\n" + host_header + b"Content-Length: 4\r\n\r\nx",
            b"\xff\xfe /healthz HTTP/1.1\r\n" + host_header + b"\r\n",
            b"GET /healthz HTTP/1.1\r\n"
            + host_header
            + b"Invalid Header: value\r\n\r\n",
            b"POST /v1/embeddings HTTP/1.1\r\n"
            + host_header
            + b"Content-Length: 1\r\nContent-Length: 2\r\n\r\n{}",
            b"POST /v1/embeddings HTTP/1.1\r\n"
            + host_header
            + b"Content-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n",
            b"GET /healthz HTTP/1.1\r\n"
            + host_header
            + b"X-Pad: "
            + b"A" * (16 * 1024 + 1)
            + b"\r\n\r\n",
        ]
        generator = random.Random(42)
        for _ in range(12):
            invalid_method = bytes(generator.randrange(128, 256) for _ in range(3))
            requests.append(
                invalid_method + b" /healthz HTTP/1.1\r\n" + host_header + b"\r\n"
            )

        for raw_request in requests:
            with socket.create_connection(("127.0.0.1", port), timeout=3) as client:
                client.settimeout(3)
                client.sendall(raw_request)
                client.shutdown(socket.SHUT_WR)
                chunks = []
                while True:
                    chunk = client.recv(4096)
                    if not chunk:
                        break
                    chunks.append(chunk)

            response = b"".join(chunks)
            if not response:
                continue
            header_block, separator, body = response.partition(b"\r\n\r\n")
            self.assertTrue(separator, "parser response had no header terminator")
            response_lines = header_block.split(b"\r\n")
            status_parts = response_lines[0].split(b" ", 2)
            self.assertEqual(status_parts[0], b"HTTP/1.1")
            self.assertEqual(len(status_parts), 3)
            self.assertTrue(status_parts[1].isdigit())
            content_lengths = [
                line.split(b":", 1)[1].strip()
                for line in response_lines[1:]
                if line.lower().startswith(b"content-length:")
            ]
            self.assertEqual(len(content_lengths), 1)
            self.assertEqual(int(content_lengths[0]), len(body))

    def assert_health_responsive_under_concurrent_load(self, endpoint, port):
        slow_client = socket.create_connection(("127.0.0.1", port), timeout=3)
        slow_client.settimeout(3)
        slow_client.sendall(
            (
                f"POST /v1/embeddings HTTP/1.1\r\n"
                f"Host: 127.0.0.1:{port}\r\n"
                "Content-Type: application/json\r\n"
                "Authorization: Bearer process-service-token\r\n"
                "Content-Length: 100\r\n\r\n"
            ).encode("ascii")
            + b'{"input":'
        )
        start_gate = threading.Barrier(17)

        def embed(index):
            start_gate.wait(timeout=3)
            request = urllib.request.Request(
                endpoint + "/v1/embeddings",
                data=json.dumps({"input": f"load-{index}"}).encode("utf-8"),
                headers={
                    "Content-Type": "application/json",
                    "Authorization": "Bearer process-service-token",
                },
                method="POST",
            )
            with urllib.request.urlopen(request, timeout=5) as response:
                self.assertEqual(response.status, 200)
                body = json.loads(response.read())
            self.assertEqual(body["embedding"]["model"], "process-test-model")

        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=16) as executor:
                requests = [executor.submit(embed, index) for index in range(16)]
                start_gate.wait(timeout=3)

                health_started = time.monotonic()
                with urllib.request.urlopen(endpoint + "/healthz", timeout=3) as response:
                    self.assertEqual(response.status, 200)
                    self.assertEqual(json.loads(response.read())["status"], "ok")
                health_elapsed = time.monotonic() - health_started
                self.assertLess(
                    health_elapsed,
                    1.0,
                    f"health probe took {health_elapsed:.3f}s during concurrent load",
                )

                for request in requests:
                    request.result(timeout=6)
        finally:
            try:
                slow_client.shutdown(socket.SHUT_WR)
                response = bytearray()
                while True:
                    chunk = slow_client.recv(4096)
                    if not chunk:
                        break
                    response.extend(chunk)
                self.assertTrue(response.startswith(b"HTTP/1.1 400"))
            finally:
                slow_client.close()

    def test_service_token_environment_and_docker_policy(self):
        config_loader = 'require("aither.service.main").load_config()'
        environment = service_test_environment()
        environment["AITHER_EMBEDDING_MODEL"] = "token-policy-test-model"
        environment["AITHER_LOG_FORMAT"] = "keyvalue"
        environment["AITHER_SERVICE_TOKEN"] = "direct-service-token"
        result = subprocess.run(
            [
                "lua",
                "-e",
                'local config = require("aither.service.main").load_config(); '
                'assert(config.service_token == "direct-service-token"); '
                'assert(config.log_format == "keyvalue")',
            ],
            cwd=ROOT,
            env=environment,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

        environment["AITHER_LOG_FORMAT"] = "plain"
        result = subprocess.run(
            ["lua", "-e", config_loader],
            cwd=ROOT,
            env=environment,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("AITHER_LOG_FORMAT must be 'json' or 'keyvalue'", result.stderr)
        environment["AITHER_LOG_FORMAT"] = "keyvalue"

        environment["AITHER_SERVICE_TOKEN"] = "invalid token"
        result = subprocess.run(
            ["lua", "-e", config_loader],
            cwd=ROOT,
            env=environment,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("AITHER_SERVICE_TOKEN must be a non-empty bearer token", result.stderr)
        self.assertNotIn("invalid token", result.stderr)

        environment.pop("AITHER_SERVICE_TOKEN")
        environment["AITHER_SERVICE_DEPLOYMENT"] = "DOCKER"
        result = subprocess.run(
            ["lua", "-e", config_loader],
            cwd=ROOT,
            env=environment,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires AITHER_SERVICE_TOKEN", result.stderr)

        environment["AITHER_SERVICE_ALLOW_NO_AUTH"] = "1"
        result = subprocess.run(
            ["lua", "-e", config_loader],
            cwd=ROOT,
            env=environment,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("DOCKER deployment is only allowed inside a container", result.stderr)
        self.assertNotIn("requires AITHER_SERVICE_TOKEN", result.stderr)

    def test_service_starts_serves_and_shuts_down(self):
        with tempfile.TemporaryDirectory(prefix="aither-service-test-") as directory:
            temp_root = Path(directory)
            provider_path = temp_root / "provider.lua"
            config_path = temp_root / "service-config.lua"
            token_path = temp_root / "service-token"
            token_path.write_text("process-service-token\n", encoding="utf-8")
            provider_path.write_text(
                """
return {
    new = function(options)
        if options.model ~= "process-test-model" then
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
                "  backlog = 512,\n"
                "  request_timeout_ms = 10000,\n"
                "  header_timeout_ms = 500,\n"
                "  max_concurrent_requests = 128,\n"
                "  runtime = {\n"
                '    embedding = {\n'
                '      provider = "test-provider",\n'
                f"      module_path = {lua_quote(provider_path)}\n"
                "    },\n"
                "  }\n"
                "}\n",
                encoding="utf-8",
            )

            environment = service_test_environment()
            environment["AITHER_SERVICE_CONFIG"] = str(config_path)
            environment["AITHER_SERVICE_TOKEN_FILE"] = str(token_path)
            environment["AITHER_EMBEDDING_MODEL"] = "process-test-model"
            environment["AITHER_LOG_FORMAT"] = "keyvalue"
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

                metrics_request = urllib.request.Request(
                    endpoint + "/metrics",
                    headers={"Authorization": "Bearer process-service-token"},
                )
                with urllib.request.urlopen(metrics_request, timeout=2) as response:
                    metrics_body = response.read().decode("utf-8")
                    self.assertEqual(response.status, 200)
                    self.assertTrue(
                        response.headers.get("Content-Type", "").startswith("text/plain")
                    )
                self.assertIn(
                    'aither_http_requests_total{route="/readyz",status="200"} 1',
                    metrics_body,
                )

                with self.assertRaises(urllib.error.HTTPError) as metrics_error:
                    urllib.request.urlopen(endpoint + "/metrics", timeout=2)
                self.assertEqual(metrics_error.exception.code, 401)
                metrics_error.exception.close()

                for authorization in (None, "Bearer wrong-token"):
                    headers = {"Content-Type": "application/json"}
                    if authorization is not None:
                        headers["Authorization"] = authorization
                    request = urllib.request.Request(
                        endpoint + "/v1/embeddings",
                        data=json.dumps({"input": "unauthorized"}).encode("utf-8"),
                        headers=headers,
                        method="POST",
                    )
                    with self.assertRaises(urllib.error.HTTPError) as response_error:
                        urllib.request.urlopen(request, timeout=2)
                    self.assertEqual(response_error.exception.code, 401)
                    self.assertEqual(
                        response_error.exception.headers.get("WWW-Authenticate"),
                        "Bearer",
                    )
                    with response_error.exception as unauthorized_response:
                        unauthorized = json.loads(unauthorized_response.read())
                    self.assertEqual(unauthorized["error"]["code"], "unauthorized")

                request = urllib.request.Request(
                    endpoint + "/v1/embeddings",
                    data=json.dumps({"input": "hello"}).encode("utf-8"),
                    headers={
                        "Content-Type": "application/json",
                        "Authorization": "Bearer process-service-token",
                    },
                    method="POST",
                )
                with urllib.request.urlopen(request, timeout=2) as response:
                    body = json.loads(response.read())
                self.assertEqual(body["embedding"]["model"], "process-test-model")
                self.assertEqual(body["embedding"]["dimensions"], 2)

                self.assert_parser_requests_are_safe(port)
                self.assertIsNone(process.poll(), "service crashed while parsing malformed requests")
                with urllib.request.urlopen(endpoint + "/healthz", timeout=2) as response:
                    self.assertEqual(response.status, 200)

                idle_sockets = []
                try:
                    for index in range(300):
                        try:
                            idle_sockets.append(
                                socket.create_connection(("127.0.0.1", port), timeout=5)
                            )
                        except OSError as error:
                            process.terminate()
                            stdout, stderr = process.communicate(timeout=5)
                            self.fail(
                                "service stopped accepting during idle-client burst at "
                                f"client {index}: {error}\n"
                                f"exit={process.returncode}\nstdout={stdout}\nstderr={stderr}"
                            )

                    health_started = time.monotonic()
                    with urllib.request.urlopen(endpoint + "/healthz", timeout=10) as response:
                        health = json.loads(response.read())
                    health_elapsed = time.monotonic() - health_started
                    self.assertEqual(response.status, 200)
                    self.assertEqual(health["status"], "ok")
                    self.assertLess(
                        health_elapsed,
                        0.5,
                        f"health probe took {health_elapsed:.3f}s during idle-client burst",
                    )

                    time.sleep(0.6)
                    request = urllib.request.Request(
                        endpoint + "/v1/embeddings",
                        data=json.dumps({"input": "after-timeout"}).encode("utf-8"),
                        headers={
                            "Content-Type": "application/json",
                            "Authorization": "Bearer process-service-token",
                        },
                        method="POST",
                    )
                    with urllib.request.urlopen(request, timeout=2) as response:
                        recovered = json.loads(response.read())
                    self.assertEqual(recovered["embedding"]["model"], "process-test-model")
                finally:
                    for idle_socket in idle_sockets:
                        idle_socket.close()

                self.assert_health_responsive_under_concurrent_load(endpoint, port)
                self.assertIsNone(process.poll(), "service crashed under concurrent load")

                if os.name == "posix":
                    process.send_signal(signal.SIGTERM)
                    self.assertEqual(process.wait(timeout=5), 0)
                    stdout, stderr = process.communicate()
                else:
                    process.terminate()
                    stdout, stderr = process.communicate(timeout=5)
                self.assertIn("Aither service listening on", stdout)
                self.assertRegex(
                    stdout,
                    r"request_id=.* route=/healthz status=200 duration_ms=\d+",
                )
                self.assertEqual(stderr, "")
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate(timeout=5)

    def test_service_persistence_configuration_retries_and_survives_restart(self):
        with tempfile.TemporaryDirectory(prefix="aither-service-persistence-") as directory:
            temp_root = Path(directory)
            embedding_path = temp_root / "embedding.lua"
            vector_path = temp_root / "vector-store.lua"
            session_path = temp_root / "session-store.lua"
            config_path = temp_root / "service-config.lua"
            vector_state_path = temp_root / "vectors.json"
            vector_outbox_path = temp_root / "vector-outbox.json"
            session_outbox_path = temp_root / "session-outbox.json"
            availability_path = temp_root / "backend-online"
            session_marker_path = temp_root / "session-store-initialized"

            embedding_path.write_text(
                """
return {
    new = function()
        return {
            supports_worker_transport = true,
            ready_async = function()
                return true
            end,
            embed = function(_, text)
                return { vector = { #text, 1 }, model = "persistence-test-model" }
            end,
            embed_many = function(_, inputs)
                local results = {}
                for index, text in ipairs(inputs) do
                    results[index] = {
                        vector = { #text, 1 },
                        model = "persistence-test-model"
                    }
                end
                return results
            end,
            embed_async = function(_, text)
                return { vector = { #text, 1 }, model = "persistence-test-model" }
            end,
            embed_many_async = function(_, inputs)
                local results = {}
                for index, text in ipairs(inputs) do
                    results[index] = {
                        vector = { #text, 1 },
                        model = "persistence-test-model"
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
            vector_path.write_text(
                """
local JSON = require("aither.codecs.json")
local MemoryVectorStore = require("aither.providers.memory.vector_store")

return {
    new = function(options)
        local store = MemoryVectorStore.new()
        local records = {}
        local state_file = io.open(options.state_path, "rb")
        if state_file then
            local raw = state_file:read("*a")
            state_file:close()
            local entries = JSON.decode(raw)
            store:upsert(entries)
            for _, entry in ipairs(entries) do
                records[entry.document.id] = entry
            end
        end

        local function ensure_available()
            local marker = io.open(options.availability_path, "rb")
            if not marker then
                error("simulated VectorStore backend outage")
            end
            marker:close()
        end

        local function persist()
            local entries = {}
            for _, entry in pairs(records) do
                entries[#entries + 1] = entry
            end
            local file = assert(io.open(options.state_path, "wb"))
            file:write(JSON.encode(entries))
            file:close()
        end

        return {
            upsert = function(_, entries)
                ensure_available()
                local accepted, failure = store:upsert(entries)
                if accepted == false then
                    return false, failure
                end
                for _, entry in ipairs(entries) do
                    records[entry.document.id] = entry
                end
                persist()
                return true
            end,
            search = function(_, vector, search_options)
                ensure_available()
                return store:search(vector, search_options)
            end,
            delete = function(_, ids)
                ensure_available()
                local deleted, failure = store:delete(ids)
                if deleted == false then
                    return false, failure
                end
                for _, id in ipairs(ids) do
                    records[id] = nil
                end
                persist()
                return deleted
            end,
            close = function()
                return true
            end
        }
    end
}
""",
                encoding="utf-8",
            )
            session_path.write_text(
                """
return {
    new = function(options)
        local marker = assert(io.open(options.marker_path, "wb"))
        marker:write("initialized")
        marker:close()
        local sessions = {}
        return {
            load = function(_, session_id)
                return sessions[session_id] or {}
            end,
            append_turn = function(_, session_id, user, assistant)
                sessions[session_id] = sessions[session_id] or {}
                table.insert(sessions[session_id], {
                    user = user,
                    assistant = assistant
                })
                return true
            end,
            clear = function(_, session_id)
                sessions[session_id] = {}
                return true
            end,
            delete = function(_, session_id)
                sessions[session_id] = nil
                return true
            end,
            close = function()
                return true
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
                "  runtime = {\n"
                "    embedding = {\n"
                '      provider = "persistence-test",\n'
                f"      module_path = {lua_quote(embedding_path)}\n"
                "    },\n"
                "    vector_store = {\n"
                '      provider = "persistent-test",\n'
                f"      module_path = {lua_quote(vector_path)},\n"
                f"      state_path = {lua_quote(vector_state_path)},\n"
                f"      availability_path = {lua_quote(availability_path)},\n"
                '      write_policy = "outbox",\n'
                "      outbox = {\n"
                f"        path = {lua_quote(vector_outbox_path)},\n"
                "        retry_base_delay = 1,\n"
                "        retry_max_delay = 1\n"
                "      }\n"
                "    },\n"
                "    session_store = {\n"
                '      provider = "session-test",\n'
                f"      module_path = {lua_quote(session_path)},\n"
                f"      marker_path = {lua_quote(session_marker_path)},\n"
                '      write_policy = "outbox",\n'
                "      outbox = {\n"
                f"        path = {lua_quote(session_outbox_path)}\n"
                "      }\n"
                "    }\n"
                "  }\n"
                "}\n",
                encoding="utf-8",
            )

            environment = service_test_environment()
            environment["AITHER_SERVICE_CONFIG"] = str(config_path)
            environment["AITHER_EMBEDDING_MODEL"] = "persistence-test-model"
            environment["AITHER_SERVICE_PERSISTENCE_RETRY_INTERVAL_MS"] = "100"
            endpoint = f"http://127.0.0.1:{port}"

            def start_service():
                process = subprocess.Popen(
                    ["lua", "scripts/aither-service.lua"],
                    cwd=ROOT,
                    env=environment,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    if process.poll() is not None:
                        stdout, stderr = process.communicate()
                        self.fail(
                            "service exited before readiness: "
                            f"exit={process.returncode}\nstdout={stdout}\nstderr={stderr}"
                        )
                    try:
                        with urllib.request.urlopen(endpoint + "/healthz", timeout=0.5):
                            return process
                    except (urllib.error.URLError, TimeoutError, ConnectionError):
                        time.sleep(0.05)
                process.terminate()
                process.communicate(timeout=5)
                self.fail("service did not become ready within 10 seconds")

            def request_json(path, payload=None):
                request = urllib.request.Request(
                    endpoint + path,
                    data=None if payload is None else json.dumps(payload).encode("utf-8"),
                    headers={} if payload is None else {"Content-Type": "application/json"},
                    method="GET" if payload is None else "POST",
                )
                try:
                    with urllib.request.urlopen(request, timeout=2) as response:
                        return response.status, json.loads(response.read())
                except urllib.error.HTTPError as error:
                    try:
                        return error.code, json.loads(error.read())
                    finally:
                        error.close()

            def stop_service(process):
                if os.name == "posix":
                    process.send_signal(signal.SIGTERM)
                    self.assertEqual(process.wait(timeout=5), 0)
                    return process.communicate()
                process.terminate()
                return process.communicate(timeout=5)

            process = start_service()
            try:
                self.assertTrue(session_marker_path.exists())
                with urllib.request.urlopen(endpoint + "/metrics", timeout=2) as response:
                    metrics_body = response.read().decode("utf-8")
                    self.assertEqual(response.status, 200)
                    self.assertIn("aither_http_in_flight 1", metrics_body)
                status, indexed = request_json(
                    "/v1/documents/index",
                    {
                        "documents": [
                            {
                                "id": "persistent-doc",
                                "text": "durable persistence",
                                "metadata": {"source": "test"},
                            }
                        ]
                    },
                )
                self.assertEqual(status, 200)
                self.assertEqual(indexed["indexed"], 1)

                status, persistence = request_json("/v1/persistence")
                self.assertEqual(status, 200)
                self.assertEqual(persistence["stores"]["vector_store"]["pending"], 1)
                self.assertEqual(persistence["stores"]["session_store"]["pending"], 0)
                self.assertNotIn("last_error", persistence["stores"]["vector_store"])

                status, unavailable = request_json(
                    "/v1/retrieve",
                    {"query": "durable persistence", "limit": 5},
                )
                self.assertEqual(status, 500)
                self.assertEqual(unavailable["error"]["code"], "internal_error")

                availability_path.write_text("online", encoding="utf-8")
                deadline = time.monotonic() + 8
                while time.monotonic() < deadline:
                    status, persistence = request_json("/v1/persistence")
                    if (
                        status == 200
                        and persistence["stores"]["vector_store"]["pending"] == 0
                    ):
                        break
                    time.sleep(0.1)
                else:
                    self.fail("service did not deliver pending vector writes")

                status, retrieved = request_json(
                    "/v1/retrieve",
                    {"query": "durable persistence", "limit": 5},
                )
                self.assertEqual(status, 200)
                self.assertEqual(
                    retrieved["results"][0]["document"]["id"],
                    "persistent-doc",
                )
                stop_service(process)
                process = None

                process = start_service()
                status, retrieved = request_json(
                    "/v1/retrieve",
                    {"query": "durable persistence", "limit": 5},
                )
                self.assertEqual(status, 200)
                self.assertEqual(
                    retrieved["results"][0]["document"]["id"],
                    "persistent-doc",
                )
                status, persistence = request_json("/v1/persistence")
                self.assertEqual(status, 200)
                self.assertEqual(persistence["stores"]["vector_store"]["pending"], 0)
            finally:
                if process is not None and process.poll() is None:
                    stop_service(process)


if __name__ == "__main__":
    unittest.main()
