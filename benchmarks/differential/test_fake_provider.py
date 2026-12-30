"""Unit tests for the differential benchmark fake provider.

The benchmark protocol declares a listen backlog large enough for the
concurrent phase. With the Python default of 5, concurrency 64 overflows
the accept queue and connection attempts wait on TCP retransmission.
"""

import socket
import unittest
from unittest import mock


class FakeProviderBacklogTests(unittest.TestCase):
    def test_server_listens_with_declared_backlog(self):
        from benchmarks.differential.run import (
            FAKE_PROVIDER_BACKLOG,
            FakeProvider,
            FakeProviderServer,
        )

        self.assertGreaterEqual(FAKE_PROVIDER_BACKLOG, 64)
        self.assertEqual(FakeProviderServer.request_queue_size, FAKE_PROVIDER_BACKLOG)
        original_listen = socket.socket.listen
        observed = []

        def recording_listen(sock, backlog):
            observed.append(backlog)
            return original_listen(sock, backlog)

        with mock.patch.object(socket.socket, "listen", recording_listen):
            server = FakeProviderServer(("127.0.0.1", 0), FakeProvider)
            try:
                self.assertEqual(observed, [FAKE_PROVIDER_BACKLOG])
            finally:
                server.server_close()


if __name__ == "__main__":
    unittest.main()
