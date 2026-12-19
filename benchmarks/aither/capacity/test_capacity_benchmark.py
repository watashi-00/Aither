"""Unit tests for the capacity benchmark orchestrator.

These cover parsing and report rendering only. They assert no performance
numbers, so they cannot flake on a shared runner.
"""

import unittest

from benchmarks.aither.capacity.capacity_benchmark import (
    grouped,
    is_repeated,
    parse_bench_directive,
    parse_process_status,
    parse_vmrss_bytes,
    render_report,
    scenario_matrix,
)


def stats(count=1, p50=1.0):
    return {
        "count": count,
        "min": p50,
        "p50": p50,
        "p95": p50,
        "p99": p50,
        "max": p50,
        "mean": p50,
    }


class DirectiveTests(unittest.TestCase):
    def test_parses_directive(self):
        self.assertEqual(
            parse_bench_directive(
                "bench delay_ms=50 chunks=4 chunk_interval_ms=10"
            ),
            (50, 4, 10),
        )

    def test_defaults_without_directive(self):
        self.assertEqual(parse_bench_directive("hello"), (0, 1, 0))
        self.assertEqual(parse_bench_directive(""), (0, 1, 0))

    def test_chunks_floor_is_one(self):
        self.assertEqual(
            parse_bench_directive(
                "bench delay_ms=0 chunks=0 chunk_interval_ms=0"
            ),
            (0, 1, 0),
        )


class RssParsingTests(unittest.TestCase):
    def test_parses_vmrss(self):
        status = "Name:\tlua\nVmRSS:\t   12345 kB\nVmHWM:\t   23456 kB\n"
        self.assertEqual(parse_vmrss_bytes(status), 12345 * 1024)

    def test_missing_vmrss(self):
        self.assertIsNone(parse_vmrss_bytes("Name:\tlua\n"))

    def test_parses_process_status(self):
        status = (
            "Name:\tlua\nVmSize:\t  100000 kB\n"
            "VmRSS:\t   12345 kB\nThreads:\t65\n"
        )
        parsed = parse_process_status(status)
        self.assertEqual(parsed["vmrss_bytes"], 12345 * 1024)
        self.assertEqual(parsed["vmsize_bytes"], 100000 * 1024)
        self.assertEqual(parsed["threads"], 65)


class MatrixTests(unittest.TestCase):
    def test_quick_matrix_covers_every_scenario(self):
        scenarios = {
            arguments[1]
            for arguments in scenario_matrix("quick", 1234)
        }
        self.assertEqual(
            scenarios,
            {
                "resident", "sync_mixed", "worker_sweep", "long_stream",
                "worker_pool_rss", "overload", "cancel",
            },
        )

    def test_full_matrix_sweeps_concurrency_and_workers(self):
        matrix = scenario_matrix("full", 1234)
        sweeps = [a for a in matrix if a[1] == "worker_sweep"]
        concurrencies = {
            a[a.index("--concurrency") + 1] for a in sweeps
        }
        self.assertTrue({"1", "4", "8", "16", "32", "64"} <= concurrencies)
        workers = {a[a.index("--workers") + 1] for a in sweeps}
        self.assertTrue(
            {"1", "2", "4", "8", "16", "32", "64", "128", "256"} <= workers
        )
        self.assertTrue({"128", "256"} <= concurrencies)

    def test_full_matrix_long_streams_and_pool_rss(self):
        matrix = scenario_matrix("full", 1234)
        long_streams = [a for a in matrix if a[1] == "long_stream"]
        shapes = {
            (
                a[a.index("--concurrency") + 1],
                a[a.index("--workers") + 1],
                a[a.index("--poll-interval-ms") + 1],
            )
            for a in long_streams
        }
        self.assertTrue(
            {
                ("8", "4", "0"), ("16", "16", "0"), ("32", "32", "0"),
                ("64", "32", "0"), ("64", "64", "0"), ("32", "32", "5"),
            }
            <= shapes
        )
        for arguments in long_streams:
            self.assertEqual(
                arguments[arguments.index("--chunks") + 1], "21"
            )
            self.assertEqual(
                arguments[arguments.index("--chunk-interval-ms") + 1],
                "500",
            )
        pool_rss_workers = {
            a[a.index("--workers") + 1]
            for a in matrix
            if a[1] == "worker_pool_rss"
        }
        self.assertEqual(pool_rss_workers, {"4", "16", "64", "128", "256"})

    def test_long_stream_and_pool_rss_run_once(self):
        self.assertFalse(
            is_repeated(["--scenario", "long_stream", "--port", "1"])
        )
        self.assertFalse(
            is_repeated(["--scenario", "worker_pool_rss", "--port", "1"])
        )
        self.assertTrue(
            is_repeated(["--scenario", "worker_sweep", "--port", "1"])
        )


class ReportTests(unittest.TestCase):
    def test_grouped_keeps_repeats_together(self):
        results = [
            {"scenario": "cancel", "arguments": ["--scenario", "cancel"]},
            {"scenario": "cancel", "arguments": ["--scenario", "cancel"]},
            {"scenario": "overload", "arguments": ["--scenario", "overload"]},
        ]
        groups = grouped(results, "cancel")
        self.assertEqual(len(groups), 1)
        self.assertEqual(len(groups[0]), 2)

    def test_render_report_has_all_sections(self):
        environment = {
            "recorded_at": "2026-01-01T00:00:00+00:00",
            "platform": "Linux-test",
            "cpu_model": "Test CPU",
            "processor": "test",
            "cpu_count_logical": 4,
            "lua_version": "Lua 5.5.1",
            "git_commit": "abc123",
            "git_worktree_dirty": False,
        }
        results = [
            {
                "scenario": "resident",
                "arguments": ["--scenario", "resident"],
                "residents": 1000,
                "profile": "instructions",
                "create_seconds": 0.01,
                "lua_heap_kib": 1024,
                "peak_rss_bytes": 6 * 1024 * 1024,
                "phases": [
                    {
                        "name": "residents_created",
                        "rss_bytes": 6 * 1024 * 1024,
                    }
                ],
            },
            {
                "scenario": "worker_sweep",
                "arguments": ["--scenario", "worker_sweep"],
                "workers": 4,
                "concurrency": 16,
                "idle_residents": 0,
                "delay_ms": 50,
                "throughput_per_second": 70.0,
                "first_delta_ms": stats(16, 100),
                "total_ms": stats(16, 101),
                "peak_pool_queued": 12,
                "queue_wait_ms": {"average": 80.0, "maximum": 150, "samples": 16},
                "process_cpu_cores": 0.9,
                "peak_rss_bytes": 7 * 1024 * 1024,
                "phases": [],
            },
            {
                "scenario": "long_stream",
                "arguments": ["--scenario", "long_stream"],
                "workers": 32,
                "concurrency": 32,
                "poll_interval_ms": 0,
                "makespan_ms": 10200,
                "aggregate_chunks_per_second": 65.9,
                "delta_events": 672,
                "first_delta_ms": stats(32, 100),
                "total_ms": stats(32, 10100),
                "peak_pool_queued": 0,
                "process_cpu_cores": 1.0,
                "poll_iterations_per_second": 200000,
                "peak_rss_bytes": 9 * 1024 * 1024,
                "phases": [],
            },
            {
                "scenario": "worker_pool_rss",
                "arguments": ["--scenario", "worker_pool_rss"],
                "workers": 64,
                "peak_rss_bytes": 8 * 1024 * 1024,
                "phases": [
                    {
                        "name": "before_pool",
                        "rss_bytes": 6 * 1024 * 1024,
                        "vmsize_bytes": 100 * 1024 * 1024,
                        "threads": 1,
                    },
                    {
                        "name": "pool_idle",
                        "rss_bytes": 7 * 1024 * 1024,
                        "vmsize_bytes": 600 * 1024 * 1024,
                        "threads": 65,
                    },
                ],
            },
            {
                "scenario": "cancel",
                "arguments": ["--scenario", "cancel"],
                "workers": 4,
                "rounds": 5,
                "queued_per_round": 16,
                "queued_cancel_ms": stats(80, 0),
                "inflight_cancel_ms": stats(20, 0),
                "cancel_call_us": stats(100, 12),
                "probe_after_cancel_ms": stats(4, 52),
                "probe_states": {"SUCCEEDED": 4},
                "peak_rss_bytes": 7 * 1024 * 1024,
                "phases": [],
            },
        ]
        report = render_report(results, environment)
        self.assertIn("Resident Aitherons: process RSS", report)
        self.assertIn("Worker pool: concurrency sweep", report)
        self.assertIn("Long slow streams", report)
        self.assertIn("Worker-pool RSS by worker count", report)
        self.assertIn("## Cancellation", report)
        self.assertIn("Test CPU", report)


if __name__ == "__main__":
    unittest.main()
