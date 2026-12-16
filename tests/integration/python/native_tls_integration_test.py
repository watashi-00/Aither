import os
import shutil
import socket
import socketserver
import ssl
import struct
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path


def _find_executable(environment_name, command):
    configured = os.environ.get(environment_name)
    if configured:
        return configured
    located = shutil.which(command)
    if not located:
        raise RuntimeError(f"Required executable was not found: {command}")
    return located


class _ThreadingServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def _tls_handler(context):
    class Handler(socketserver.BaseRequestHandler):
        def handle(self):
            try:
                with context.wrap_socket(self.request, server_side=True) as channel:
                    if channel.recv(4) == b"ping":
                        channel.sendall(b"pong")
                        channel.unwrap().close()
            except (OSError, ssl.SSLError):
                pass

    return Handler


class NativeTlsIntegrationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.lua = _find_executable("LUA_EXECUTABLE", "lua")
        cls.openssl = _find_executable("OPENSSL_EXECUTABLE", "openssl")
        cls.temp_directory = tempfile.TemporaryDirectory()
        cls.certificate = Path(cls.temp_directory.name) / "localhost.crt"
        cls.private_key = Path(cls.temp_directory.name) / "localhost.key"
        environment = os.environ.copy()
        openssl_config = Path(cls.openssl).parent / "openssl.cnf"
        if openssl_config.is_file():
            environment["OPENSSL_CONF"] = str(openssl_config)
        subprocess.run(
            [
                cls.openssl,
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-days",
                "1",
                "-keyout",
                str(cls.private_key),
                "-out",
                str(cls.certificate),
                "-subj",
                "/CN=127.0.0.1",
                "-addext",
                "subjectAltName=IP:127.0.0.1",
            ],
            check=True,
            capture_output=True,
            text=True,
            env=environment,
        )

    @classmethod
    def tearDownClass(cls):
        cls.temp_directory.cleanup()

    def _run_lua(self, code, port, timeout=5):
        script = Path(self.temp_directory.name) / "tls_client.lua"
        script.write_text(
            f'local transport = require("aither.transport.native")\n'
            f"{code}\n",
            encoding="utf-8",
        )
        environment = os.environ.copy()
        environment["SSL_CERT_FILE"] = str(self.certificate)
        openssl_bin = environment.get("OPENSSL_BIN_DIR")
        if openssl_bin:
            environment["PATH"] = openssl_bin + os.pathsep + environment["PATH"]
        return subprocess.run(
            [self.lua, str(script), str(port)],
            capture_output=True,
            text=True,
            env=environment,
            timeout=timeout,
            check=False,
        )

    def test_verified_exchange_hostname_rejection_and_deadline(self):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(str(self.certificate), str(self.private_key))
        server = _ThreadingServer(
            ("127.0.0.1", 0),
            _tls_handler(context),
        )
        server_thread = threading.Thread(target=server.serve_forever, daemon=True)
        server_thread.start()
        port = server.server_address[1]

        try:
            concurrent = self._run_lua(
                'local port = assert(tonumber(arg[1]))\n'
                'local count = 4\n'
                'local pool = transport.new_worker_pool(count, count, 32)\n'
                'local WorkerTransport = require("aither.transport.worker_pool")\n'
                'local requests, pending = {}, count\n'
                'for index = 1, count do\n'
                '  local execution = {}\n'
                '  local channel = WorkerTransport.new(pool, execution)\n'
                '      .open_tls("127.0.0.1", port, 5000, 10000, nil, 1024)\n'
                '  local coroutine_handle = coroutine.create(function()\n'
                '    channel:send("ping")\n'
                '    local chunks, size = {}, 0\n'
                '    while size < 4 do\n'
                '      local chunk = channel:receive(4 - size)\n'
                '      if chunk == nil then break end\n'
                '      chunks[#chunks + 1], size = chunk, size + #chunk\n'
                '    end\n'
                '    local eof = channel:receive(4)\n'
                '    channel:close()\n'
                '    assert(table.concat(chunks) == "pong" and eof == nil)\n'
                '    return true\n'
                '  end)\n'
                '  local ok, yielded = coroutine.resume(coroutine_handle)\n'
                '  assert(ok and yielded == "io")\n'
                '  requests[index] = { execution = execution, channel = channel,\n'
                '      coroutine = coroutine_handle }\n'
                'end\n'
                'local deadline = transport.monotonic_ms() + 10000\n'
                'while pending > 0 and transport.monotonic_ms() < deadline do\n'
                '  for _, event in ipairs(pool:poll()) do\n'
                '    for _, request in ipairs(requests) do\n'
                '      if event.id == request.execution.native_id then\n'
                '        if event.type == "data" then request.channel:push(event.data)\n'
                '        else request.channel:finish(event.type, event.error) end\n'
                '      end\n'
                '    end\n'
                '  end\n'
                '  for _, request in ipairs(requests) do\n'
                '    if coroutine.status(request.coroutine) == "suspended" then\n'
                '      local ok, result = coroutine.resume(request.coroutine)\n'
                '      assert(ok, result)\n'
                '      if coroutine.status(request.coroutine) == "dead" then\n'
                '        assert(result == true)\n'
                '        pending = pending - 1\n'
                '      end\n'
                '    end\n'
                '  end\n'
                'end\n'
                'assert(pending == 0, "concurrent TLS handshakes timed out")\n'
                'pool:close()',
                port,
                timeout=20,
            )
            self.assertEqual(concurrent.returncode, 0, concurrent.stderr)

            success = self._run_lua(
                'local port = assert(tonumber(arg[1]))\n'
                'local channel = transport.open_tls("127.0.0.1", port, 1000, 3000)\n'
                'channel:send("ping", 1000)\n'
                'assert(channel:receive(16, 1000) == "pong")\n'
                'channel:close()',
                port,
            )
            self.assertEqual(success.returncode, 0, success.stderr)

            worker_pool = self._run_lua(
                'local port = assert(tonumber(arg[1]))\n'
                'local pool = transport.new_worker_pool(1, 1, 8)\n'
                'local WorkerTransport = require("aither.transport.worker_pool")\n'
                'local execution = {}\n'
                'local async_transport = WorkerTransport.new(pool, execution)\n'
                'local channel = async_transport.open_tls("127.0.0.1", port, 1000, 3000, nil, 1024)\n'
                'local request = coroutine.create(function()\n'
                '  channel:send("ping")\n'
                '  local chunks, size = {}, 0\n'
                '  while size < 4 do\n'
                '    local chunk = channel:receive(4 - size)\n'
                '    if chunk == nil then break end\n'
                '    chunks[#chunks + 1], size = chunk, size + #chunk\n'
                '  end\n'
                '  local eof = channel:receive(4)\n'
                '  channel:close()\n'
                '  return table.concat(chunks), eof\n'
                'end)\n'
                'local ok, yielded = coroutine.resume(request)\n'
                'assert(ok and yielded == "io")\n'
                'local deadline = transport.monotonic_ms() + 10000\n'
                'local response, eof\n'
                'while coroutine.status(request) ~= "dead" and transport.monotonic_ms() < deadline do\n'
                '  for _, event in ipairs(pool:poll()) do\n'
                '    if event.id == execution.native_id then\n'
                '      if event.type == "data" then channel:push(event.data)\n'
                '      else channel:finish(event.type, event.error) end\n'
                '    end\n'
                '  end\n'
                '  if coroutine.status(request) == "suspended" then\n'
                '    ok, response, eof = coroutine.resume(request)\n'
                '    assert(ok, response)\n'
                '  end\n'
                'end\n'
                'assert(coroutine.status(request) == "dead", "TLS worker-pool request timed out")\n'
                'assert(response == "pong" and eof == nil)\n'
                'pool:close()',
                port,
                timeout=20,
            )
            self.assertEqual(worker_pool.returncode, 0, worker_pool.stderr)

            mismatch = self._run_lua(
                'local port = assert(tonumber(arg[1]))\n'
                'local ok, err = pcall(transport.open_tls, "localhost", port, 1000, 3000)\n'
                'assert(not ok and tostring(err):find("TLS negotiation or certificate validation failed", 1, true))',
                port,
            )
            self.assertEqual(mismatch.returncode, 0, mismatch.stderr)
        finally:
            server.shutdown()
            server.server_close()
            server_thread.join(timeout=2)

        accepted = threading.Event()

        class StallingHandler(socketserver.BaseRequestHandler):
            def handle(self):
                accepted.set()
                time.sleep(0.5)

        stalling_server = _ThreadingServer(("127.0.0.1", 0), StallingHandler)
        stalling_thread = threading.Thread(
            target=stalling_server.serve_forever,
            daemon=True,
        )
        stalling_thread.start()
        try:
            timeout_result = self._run_lua(
                'local port = assert(tonumber(arg[1]))\n'
                'local ok, err = pcall(transport.open_tls, "127.0.0.1", port, 100, 1000)\n'
                'assert(not ok and tostring(err):find("operation timed out", 1, true))',
                stalling_server.server_address[1],
            )
            self.assertEqual(timeout_result.returncode, 0, timeout_result.stderr)
            self.assertTrue(accepted.wait(timeout=1))
        finally:
            stalling_server.shutdown()
            stalling_server.server_close()
            stalling_thread.join(timeout=2)

    @unittest.skipIf(os.name == "nt", "SIGPIPE handling is POSIX-specific")
    def test_reset_peer_does_not_terminate_tls_client(self):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(str(self.certificate), str(self.private_key))

        class ResetHandler(socketserver.BaseRequestHandler):
            def handle(self):
                try:
                    channel = context.wrap_socket(
                        self.request,
                        server_side=True,
                    )
                    channel.setsockopt(
                        socket.SOL_SOCKET,
                        socket.SO_LINGER,
                        struct.pack("ii", 1, 0),
                    )
                    channel.close()
                except (OSError, ssl.SSLError):
                    pass

        server = _ThreadingServer(("127.0.0.1", 0), ResetHandler)
        server_thread = threading.Thread(target=server.serve_forever, daemon=True)
        server_thread.start()
        try:
            result = self._run_lua(
                'local port = assert(tonumber(arg[1]))\n'
                'local channel = transport.open_tls("127.0.0.1", port, 1000, 3000)\n'
                'local payload = string.rep("x", 1048576)\n'
                'local ok = pcall(function()\n'
                '  for _ = 1, 32 do channel:send(payload, 1000) end\n'
                'end)\n'
                'channel:close()\n'
                'assert(not ok, "write unexpectedly succeeded after peer reset")',
                server.server_address[1],
            )
            self.assertEqual(result.returncode, 0, result.stderr)
        finally:
            server.shutdown()
            server.server_close()
            server_thread.join(timeout=2)


if __name__ == "__main__":
    unittest.main()
