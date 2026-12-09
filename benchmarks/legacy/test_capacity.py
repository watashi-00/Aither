import csv
import os
import subprocess
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
# When running from benchmarks/legacy/, ROOT points to benchmarks/
EXPECTED_FIELDS = [
    "max_in_flight",
    "queue_capacity",
    "repetitions",
    "submitted",
    "completed",
    "peak_in_flight",
    "peak_queued",
    "submit_cpu_seconds",
    "drive_cpu_seconds",
    "elapsed_virtual_ms",
    "submit_ops_per_cpu_second",
    "completion_ops_per_cpu_second",
    "completed_per_virtual_second",
    "queue_wait_p50_ms",
    "queue_wait_p95_ms",
    "queue_wait_p99_ms",
    "latency_p50_ms",
    "latency_p95_ms",
    "latency_p99_ms",
    "pending_heap_kib",
    "bytes_per_execution",
    "cleanup_heap_delta_kib",
]


class CapacityBenchmarkTest(unittest.TestCase):
    def run_scheduler(self, *arguments):
        environment = os.environ.copy()
        environment["LUA_PATH"] = (
            f"{ROOT / 'src' / '?.lua'};{ROOT / 'src' / '?' / 'init.lua'};;"
        )
        completed = subprocess.run(
            [
                "lua",
                str(ROOT / "legacy" / "scheduler_scale.lua"),
                *arguments,
            ],
            cwd=ROOT,
            env=environment,
            check=False,
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        return completed

    def test_scheduler_reports_burst_queue_and_tail_latency(self):
        completed = self.run_scheduler("1", "4")
        self.assertEqual(completed.returncode, 0, completed.stderr)

        csv_lines = [
            line
            for line in completed.stdout.splitlines()
            if line and not line.startswith("#")
        ]
        reader = csv.DictReader(csv_lines)
        self.assertEqual(reader.fieldnames, EXPECTED_FIELDS)
        rows = list(reader)
        self.assertEqual(len(rows), 2)

        for row in rows:
            capacity = int(row["max_in_flight"])
            queue_capacity = int(row["queue_capacity"])
            accepted = int(row["submitted"])
            repetitions = int(row["repetitions"])
            self.assertEqual(accepted, (capacity + queue_capacity) * repetitions)
            self.assertEqual(int(row["completed"]), accepted)
            self.assertEqual(int(row["peak_in_flight"]), capacity)
            self.assertEqual(int(row["peak_queued"]), queue_capacity)
            self.assertGreater(float(row["completed_per_virtual_second"]), 0)
            self.assertGreater(float(row["submit_ops_per_cpu_second"]), 0)
            self.assertGreater(float(row["completion_ops_per_cpu_second"]), 0)
            self.assertGreater(int(row["elapsed_virtual_ms"]), 0)
            self.assertLessEqual(
                float(row["queue_wait_p50_ms"]),
                float(row["queue_wait_p95_ms"]),
            )
            self.assertLessEqual(
                float(row["queue_wait_p95_ms"]),
                float(row["queue_wait_p99_ms"]),
            )
            self.assertLessEqual(
                float(row["latency_p50_ms"]),
                float(row["latency_p95_ms"]),
            )
            self.assertLessEqual(
                float(row["latency_p95_ms"]),
                float(row["latency_p99_ms"]),
            )
            self.assertGreater(float(row["queue_wait_p99_ms"]), 0)

    def test_scheduler_rejects_workloads_over_the_runtime_event_bound(self):
        completed = self.run_scheduler("22000")
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("65536 pending-event limit", completed.stderr)


if __name__ == "__main__":
    unittest.main()
