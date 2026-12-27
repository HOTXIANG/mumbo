#!/usr/bin/env python3
"""Offline unit tests for scripts/perf_budget.py (no client launched)."""

from __future__ import annotations

import io
import json
import pathlib
import sys
import tarfile
import tempfile
import unittest
import zipfile
from contextlib import redirect_stdout

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import perf_budget  # noqa: E402


class TestByteAndPlatformParsers(unittest.TestCase):
    def test_parse_byte_value_units(self) -> None:
        self.assertEqual(perf_budget.parse_byte_value("1982848 B"), 1982848)
        self.assertEqual(perf_budget.parse_byte_value("1936 KB"), 1936 * 1024)
        self.assertEqual(perf_budget.parse_byte_value("2.5M"), int(round(2.5 * 1024 * 1024)))
        self.assertEqual(perf_budget.parse_byte_value("1.5 GiB"), int(round(1.5 * 1024**3)))
        self.assertIsNone(perf_budget.parse_byte_value("not-a-size"))

    def test_parse_macos_footprint_bytes_from_footprint_tool(self) -> None:
        sample = (
            "======================================================================\n"
            "MumboApp [1234]: 64-bit    Footprint: 1982848 B (16384 bytes per page)\n"
            "======================================================================\n"
        )
        self.assertEqual(perf_budget.parse_macos_footprint_bytes(sample), 1982848)

    def test_parse_macos_footprint_bytes_from_vmmap_summary(self) -> None:
        sample = (
            "Physical footprint:         142.5M\n"
            "Physical footprint (peak):  160.0M\n"
        )
        self.assertEqual(
            perf_budget.parse_macos_footprint_bytes(sample),
            int(round(142.5 * 1024 * 1024)),
        )

    def test_parse_ps_tables(self) -> None:
        ppid_out = "  100     1\n  200   100\nbad line\n  300   200\n"
        self.assertEqual(
            perf_budget.parse_ps_ppid_table(ppid_out),
            {100: 1, 200: 100, 300: 200},
        )
        cpu_out = "  100   4.2\n  200  11,5\n  300   0.0\n"
        self.assertEqual(
            perf_budget.parse_ps_cpu_table(cpu_out),
            {100: 4.2, 200: 11.5, 300: 0.0},
        )

    def test_parse_linux_proc_stat_with_spaces_and_parens_in_comm(self) -> None:
        # Fields after ')': state(0) ppid(1) pgrp(2) session(3) tty(4) tpgid(5) flags(6)
        # minflt(7) cminflt(8) majflt(9) cmajflt(10) utime(11) stime(12)
        stat_line = "4242 (mumbo (voice) helper) S 1000 4242 1000 0 -1 4194304 10 0 0 0 123 45 0 0"
        self.assertEqual(perf_budget.parse_linux_proc_stat(stat_line), (4242, 1000, 123, 45))
        self.assertIsNone(perf_budget.parse_linux_proc_stat("malformed"))
        self.assertIsNone(perf_budget.parse_linux_proc_stat("12 (short) S 1"))

    def test_parse_linux_smaps_pss_bytes(self) -> None:
        smaps_rollup = (
            "55e9-55ea r--p 00000000 00:00 0 [rollup]\n"
            "Rss:               12000 kB\n"
            "Pss:                8450 kB\n"
            "Shared_Clean:       3000 kB\n"
        )
        self.assertEqual(perf_budget.parse_linux_smaps_pss_bytes(smaps_rollup), 8450 * 1024)

        full_smaps = (
            "Pss:                1000 kB\n"
            "Rss:                2000 kB\n"
            "Pss:                 250 kB\n"
        )
        self.assertEqual(perf_budget.parse_linux_smaps_pss_bytes(full_smaps), 1250 * 1024)
        self.assertIsNone(perf_budget.parse_linux_smaps_pss_bytes("Rss: 1000 kB\n"))

    def test_parse_windows_process_json_single_and_list(self) -> None:
        single = json.dumps(
            {
                "ProcessId": 1234,
                "ParentProcessId": 100,
                "Name": "Mumbo.Windows.exe",
                "WorkingSetPrivate": 157286400,
                "PercentProcessorTime": 3.5,
            }
        )
        rows = perf_budget.parse_windows_process_json(single)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["pid"], 1234)
        self.assertEqual(rows[0]["ppid"], 100)
        self.assertEqual(rows[0]["private_working_set_bytes"], 157286400)
        self.assertEqual(rows[0]["cpu_pct"], 3.5)

        many = json.dumps(
            [
                {"ProcessId": 10, "ParentProcessId": 1, "WorkingSetPrivate": 100, "PercentProcessorTime": 1},
                {"ProcessId": 20, "ParentProcessId": 10, "WorkingSetPrivate": 50, "PercentProcessorTime": 2},
            ]
        )
        self.assertEqual([r["pid"] for r in perf_budget.parse_windows_process_json(many)], [10, 20])
        self.assertEqual(perf_budget.parse_windows_process_json("  "), [])

    def test_child_process_tree_aggregation(self) -> None:
        parent_map = {
            1: 0,
            10: 1,     # root app
            20: 10,    # child 1
            30: 10,    # child 2
            40: 20,    # grandchild
            99: 1,     # unrelated process
        }
        tree = perf_budget.build_process_tree(parent_map, [10])
        self.assertEqual(tree, [10, 20, 30, 40])

        mem_map = {10: 1000, 20: 500, 30: 250, 40: 125, 99: 9999}
        cpu_map = {10: 2.5, 20: 1.2, 30: 0.3, 40: 1.0, 99: 80.0}
        self.assertEqual(perf_budget.aggregate_tree_memory_bytes(mem_map, tree), 1875)
        self.assertEqual(perf_budget.aggregate_tree_cpu_pct(cpu_map, tree), 5.0)

    def test_process_tree_handles_cycle_safely(self) -> None:
        parent_map = {10: 20, 20: 10, 30: 10}
        self.assertEqual(perf_budget.build_process_tree(parent_map, [10]), [10, 20, 30])

    def test_format_win_sampling_ps_script_escapes_name(self) -> None:
        script = perf_budget.format_win_sampling_ps_script(process_name="Mumbo's.exe")
        self.assertIn("Mumbo''s", script)
        self.assertIn("WorkingSetPrivate", script)
        self.assertIn("PercentProcessorTime", script)


class TestSizeBudgets(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _make_budget(self, comp_max: int | None, unp_max: int | None) -> dict:
        return {
            "schema_version": 1,
            "platforms": {
                "windows-x64": {
                    "size": {
                        "compressed_bytes_max": comp_max,
                        "unpacked_bytes_max": unp_max,
                    }
                },
                "linux-x64": {
                    "size": {
                        "compressed_bytes_max": comp_max,
                        "unpacked_bytes_max": unp_max,
                    }
                },
            },
        }

    def test_zip_size_pass_and_skips_symlinks(self) -> None:
        zpath = self.tmp / "mumbo-windows-x64.zip"
        with zipfile.ZipFile(zpath, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("app/Mumbo.exe", b"A" * 1000)
            zf.writestr("app/lib.dll", b"B" * 500)
            link = zipfile.ZipInfo("app/lib-link.dll")
            link.external_attr = (0o120777 << 16)
            zf.writestr(link, b"lib.dll")

        budget = self._make_budget(comp_max=zpath.stat().st_size + 100, unp_max=1600)
        report = perf_budget.evaluate_size_budget("windows-x64", zpath, budget)
        self.assertTrue(report["passed"])
        self.assertEqual(report["unpacked_bytes"], 1500)
        self.assertEqual(report["entry_count"], 2)
        self.assertEqual(report["top_entries"][0]["path"], "app/Mumbo.exe")

    def test_tar_gz_size_exceeds_budget(self) -> None:
        tpath = self.tmp / "mumbo-linux-x64.tar.gz"
        payload = b"X" * 4096
        with tarfile.open(tpath, "w:gz") as tf:
            info = tarfile.TarInfo("mumbo-linux-x64/mumbo-linux")
            info.size = len(payload)
            tf.addfile(info, io.BytesIO(payload))

        budget = self._make_budget(comp_max=100000, unp_max=2048)
        report = perf_budget.evaluate_size_budget("linux-x64", tpath, budget)
        self.assertFalse(report["passed"])
        unp_check = next(c for c in report["checks"] if c["metric"] == "unpacked_bytes")
        self.assertEqual(unp_check["status"], "fail")
        self.assertEqual(unp_check["headroom"], -2048)

    def test_missing_artifact_fails_nonzero_via_cli(self) -> None:
        budget_path = self.tmp / "budgets.json"
        budget_path.write_text(json.dumps(self._make_budget(1000, 2000)), encoding="utf-8")
        missing = self.tmp / "does-not-exist.zip"
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = perf_budget.main(
                [
                    "size",
                    "--platform",
                    "windows-x64",
                    "--artifact",
                    str(missing),
                    "--budget-file",
                    str(budget_path),
                ]
            )
        self.assertEqual(rc, 1)
        out = json.loads(buf.getvalue())
        self.assertFalse(out["passed"])
        self.assertFalse(out["artifact_exists"])
        self.assertTrue(any("Artifact not found" in e for e in out["errors"]))

    def test_directory_and_unpacked_dir_measurement(self) -> None:
        d = self.tmp / "unpacked"
        d.mkdir()
        (d / "a.bin").write_bytes(b"1" * 300)
        (d / "b.bin").write_bytes(b"2" * 700)
        report = perf_budget.evaluate_size_budget(
            "windows-x64", d, self._make_budget(comp_max=1000, unp_max=1000)
        )
        self.assertTrue(report["passed"])
        self.assertIsNone(report["compressed_bytes"])
        self.assertEqual(report["unpacked_bytes"], 1000)
        self.assertEqual(report["top_entries"][0]["path"], "b.bin")

    def test_checked_in_perf_budgets_json_is_valid(self) -> None:
        data = perf_budget.load_budget_file(SCRIPTS_DIR / "perf_budgets.json")
        for platform in perf_budget.SUPPORTED_PLATFORMS:
            self.assertIn(platform, data["platforms"])
            size = data["platforms"][platform]["size"]
            self.assertGreater(size["compressed_bytes_max"], 0)
            self.assertGreater(size["unpacked_bytes_max"], 0)
        win_limit = data["platforms"]["windows-x64"]["runtime"]["voice_5p_memory_mb_max"]
        self.assertEqual(win_limit, {"limit": 290.0, "op": "lt"})


class TestRuntimeBudgets(unittest.TestCase):
    def test_strict_lt_comparator_for_windows_290mb_target(self) -> None:
        budget = {
            "schema_version": 1,
            "platforms": {
                "windows-x64": {
                    "runtime": {
                        "memory_metric": "private_working_set",
                        "voice_5p_memory_mb_max": {"limit": 290.0, "op": "lt"},
                        "cold_start_ms_max": None,
                    }
                }
            },
        }
        at_limit = perf_budget.evaluate_runtime_budget(
            "windows-x64",
            {"runs": [{"voice_5p_memory_mb": 290.0}]},
            budget,
        )
        self.assertFalse(at_limit["passed"])

        under_limit = perf_budget.evaluate_runtime_budget(
            "windows-x64",
            {"runs": [{"voice_5p_memory_mb": 300.0}, {"voice_5p_memory_mb": 280.0}, {"voice_5p_memory_mb": 285.0}]},
            budget,
        )
        self.assertTrue(under_limit["passed"])
        self.assertEqual(under_limit["metrics"]["voice_5p_memory_mb"], 285.0)
        self.assertEqual(under_limit["stats"]["voice_5p_memory_mb"]["run_count"], 3)

    def test_cli_runtime_metrics_json_exit_nonzero_on_failure(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            metrics = root / "metrics.json"
            metrics.write_text(
                json.dumps(
                    {
                        "commit": "deadbeef",
                        "runs": [
                            {"voice_5p_memory_mb": 310.5},
                            {"voice_5p_memory_mb": 305.0},
                            {"voice_5p_memory_mb": 312.0},
                        ],
                    }
                ),
                encoding="utf-8",
            )
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = perf_budget.main(
                    [
                        "runtime",
                        "--platform",
                        "windows-x64",
                        "--metrics-json",
                        str(metrics),
                    ]
                )
            self.assertEqual(rc, 1)
            report = json.loads(buf.getvalue())
            self.assertFalse(report["passed"])
            self.assertEqual(report["metrics"]["voice_5p_memory_mb"], 310.5)
            chk = next(c for c in report["checks"] if c["metric"] == "voice_5p_memory_mb")
            self.assertEqual(chk["status"], "fail")


if __name__ == "__main__":
    unittest.main()
