import csv
import os
import subprocess
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
LUA_WORKLOAD = ROOT / "benchmarks" / "aither" / "resident_capacity.lua"
CSHIM_HOST = ROOT / "build" / "embedding-benchmark" / "aither_resident_capacity_host.exe"
if not CSHIM_HOST.exists():
    CSHIM_HOST = ROOT / "build" / "embedding-benchmark" / "Release" / "aither_resident_capacity_host.exe"

EXPECTED_FIELDS = [
    "phase",
    "scale",
    "profile",
    "path",
    "count",
    "elapsed_seconds",
    "ops_per_second",
    "heap_kib_before",
    "heap_kib_after",
    "heap_delta_kib",
    "gc_seconds",
    "p50_ms",
    "p95_ms",
    "p99_ms",
    "success_count",
    "failed_count",
    "rejected_count",
    "completed_count",
]


def env():
    environment = os.environ.copy()
    environment["LUA_PATH"] = (
        f"{ROOT / 'src' / '?.lua'};{ROOT / 'src' / '?' / 'init.lua'};"
        f"{ROOT / 'benchmarks' / 'aither' / '?.lua'};;"
    )
    environment["LUA_CPATH"] = (
        f"{ROOT / 'build' / 'native' / 'lua' / '?.dll'};;"
    )
    environment["PATH"] = (
        str(ROOT / "build" / "native") + os.pathsep + environment.get("PATH", "")
    )
    return environment


def run_lua(scale, profile):
    return subprocess.run(
        [
            "lua",
            str(LUA_WORKLOAD),
            str(scale),
            profile,
            "--batch-size",
            "100",
            "--validate-sample",
            "10",
            "--output",
            "csv",
        ],
        cwd=ROOT,
        env=env(),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )


def parse_lua_stdout(completed):
    lines = [
        line
        for line in completed.stdout.splitlines()
        if line and not line.startswith("#")
    ]
    reader = csv.DictReader(lines)
    return reader.fieldnames, list(reader)


class ResidentCapacityLuaTest(unittest.TestCase):
    def test_small_scale_returns_all_phases(self):
        completed = run_lua(20, "empty")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        fields, rows = parse_lua_stdout(completed)
        self.assertEqual(fields, EXPECTED_FIELDS)
        phases = {row["phase"] for row in rows}
        self.assertIn("create", phases)
        self.assertIn("validate", phases)
        self.assertIn("destroy", phases)
        self.assertIn("cleanup", phases)
        create = next(r for r in rows if r["phase"] == "create")
        self.assertEqual(int(create["count"]), 20)
        self.assertEqual(int(create["success_count"]), 20)
        self.assertEqual(int(create["failed_count"]), 0)
        self.assertEqual(int(create["rejected_count"]), 0)

    def test_functional_profile_completes_two_operations_per_resident(self):
        completed = run_lua(20, "functional")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        fields, rows = parse_lua_stdout(completed)
        op = next(r for r in rows if r["phase"] == "operation")
        self.assertEqual(int(op["count"]), 20)
        self.assertEqual(int(op["completed_count"]), 40)
        self.assertEqual(int(op["failed_count"]), 0)
        self.assertEqual(int(op["rejected_count"]), 0)

    def test_state_isolation_reports_no_mismatches(self):
        completed = run_lua(30, "functional")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        fields, rows = parse_lua_stdout(completed)
        validate = next(r for r in rows if r["phase"] == "validate")
        self.assertEqual(int(validate["failed_count"]), 0)
        self.assertGreaterEqual(int(validate["success_count"]), 1)

    def test_destroy_releases_retained_state(self):
        completed = run_lua(30, "instructions")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        fields, rows = parse_lua_stdout(completed)
        create = next(r for r in rows if r["phase"] == "create")
        cleanup = next(r for r in rows if r["phase"] == "cleanup")
        destroy = next(r for r in rows if r["phase"] == "destroy")
        self.assertEqual(int(destroy["success_count"]), 30)
        self.assertEqual(int(destroy["failed_count"]), 0)
        # Destroyed residents release retained state: post-GC heap should not be
        # larger than the heap right after creation.
        self.assertLessEqual(
            float(cleanup["heap_kib_after"]), float(create["heap_kib_after"]) + 1024
        )

    def test_rejects_invalid_scale(self):
        completed = run_lua(-5, "empty")
        self.assertNotEqual(completed.returncode, 0)

    def test_custom_scale_via_cli(self):
        completed = run_lua(7, "empty")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        fields, rows = parse_lua_stdout(completed)
        create = next(r for r in rows if r["phase"] == "create")
        self.assertEqual(int(create["count"]), 7)


@unittest.skipIf(not CSHIM_HOST.exists(), "C Shim resident host not built")
class ResidentCapacityCShimTest(unittest.TestCase):
    def run_host(self, scale, profile):
        proc = subprocess.Popen(
            [str(CSHIM_HOST), str(scale), profile, "100"],
            cwd=ROOT,
            env=env(),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        out, err = proc.communicate(input="RUN\n", timeout=120)
        return proc.returncode, out, err

    def test_functional_small_scale(self):
        rc, out, err = self.run_host(10, "functional")
        self.assertEqual(rc, 0, err)
        lines = [
            line
            for line in out.splitlines()
            if line and not line.startswith("#") and not line.startswith("READY")
            and not line.startswith("BYE")
        ]
        reader = csv.DictReader(lines)
        rows = list(reader)
        self.assertTrue(rows, out)
        create = next((r for r in rows if r.get("phase") == "create"), None)
        self.assertIsNotNone(create, out)
        self.assertEqual(int(create["count"]), 10)
        self.assertEqual(int(create["success_count"]), 10)
        op = next((r for r in rows if r.get("phase") == "operation"), None)
        self.assertIsNotNone(op, out)
        # functional profile = 2 completed operations per resident.
        self.assertEqual(int(op["completed_count"]), 20)


if __name__ == "__main__":
    unittest.main()
