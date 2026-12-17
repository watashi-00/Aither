"""Unit tests for the capacity benchmark orchestrator.

These cover parsing and report rendering only. They assert no performance
numbers, so they cannot flake on a shared runner.
"""

import unittest

from benchmarks.aither.capacity.capacity_benchmark import (
    grouped,
    parse_bench_directive,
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


class MatrixTests(unittest.TestCase):
    def test_quick_matrix_covers_every_scenario(self):
        scenarios = {
            arguments[1]
            for arguments in scenario_matrix("quick", 1234)
        }
        self.assertEqual(
            scenarios,
            {"resident", "sync_mixed", "worker_sweep", "overload", "cancel"},
        )

    def test_full_matrix_sweeps_concurrency_and_workers(self):
        matrix = scenario_matrix("full", 1234)
        sweeps = [a for a in matrix if a[1] == "worker_sweep"]
        concurrencies = {
            a[a.index("--concurrency") + 1] for a in sweeps
        }
        self.assertTrue({"1", "4", "8", "16", "32", "64"} <= concurrencies)
        workers = {a[a.index("--workers") + 1] for a in sweeps}
        self.assertTrue({"1", "2", "4", "8"} <= workers)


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
                "peak_rss_bytes": 7 * 1024 * 1024,
                "phases": [],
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
        self.assertIn("## Cancellation", report)
        self.assertIn("Test CPU", report)


if __name__ == "__main__":
    unittest.main()
