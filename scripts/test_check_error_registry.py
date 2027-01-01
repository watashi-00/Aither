#!/usr/bin/env python3
"""Tests for scripts/check-error-registry.py (#357)."""

import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SPEC = importlib.util.spec_from_file_location(
    "check_error_registry",
    Path(__file__).with_name("check-error-registry.py"),
)
check_error_registry = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check_error_registry)


class ErrorRegistryCheckTest(unittest.TestCase):
    def test_real_tree_conforms(self):
        self.assertEqual(check_error_registry.check(), [])

    def test_registries_agree(self):
        java, order = check_error_registry.java_registry()
        self.assertEqual(len(order), len(java))
        self.assertEqual(check_error_registry.js_registry(), java)
        self.assertEqual(
            check_error_registry.ts_union(), set(java))

    def test_scan_recognizes_emission_shapes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            lua = root / "emitter.lua"
            lua.write_text(
                'error(Errors.new("rate_limited", {}), 0)\n'
                'return nil, "content_too_large", "too big"\n'
                'error("registry_unknown: no such entry", 2)\n'
                'return Utils.error_response(401, "unauthorized", "no")\n',
                encoding="utf-8",
            )
            with mock.patch.object(check_error_registry, "ROOT", root):
                emissions = check_error_registry.scan(
                    [lua], check_error_registry.LUA_PATTERNS, set())
        self.assertEqual(
            set(emissions),
            {"rate_limited", "content_too_large", "registry_unknown",
             "unauthorized"},
        )

    def test_unregistered_emission_fails(self):
        emissions = {"quantum_flux_overload": ["src/x.lua:1 (test)"]}
        with mock.patch.object(
                check_error_registry, "collect_emissions",
                return_value=emissions):
            problems = check_error_registry.check()
        self.assertTrue(any(
            "quantum_flux_overload" in problem
            and "not in the registry" in problem
            for problem in problems))

    def test_removed_code_fails_snapshot(self):
        _, order = check_error_registry.java_registry()
        with mock.patch.object(
                check_error_registry, "snapshot_codes",
                return_value=order[1:]):
            problems = check_error_registry.check()
        self.assertTrue(any(
            "removed or renamed" in problem for problem in problems))

    def test_missing_host_action_fails(self):
        rows = check_error_registry.doc_rows()
        code = next(iter(rows))
        category, retryable, _ = rows[code]
        rows[code] = (category, retryable, "x")
        with mock.patch.object(
                check_error_registry, "doc_rows", return_value=rows):
            problems = check_error_registry.check()
        self.assertTrue(any(
            "host action" in problem for problem in problems))


if __name__ == "__main__":
    unittest.main()
