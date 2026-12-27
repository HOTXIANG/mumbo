#!/usr/bin/env python3
"""Offline unit tests for scripts/voice_bench.py (Issue #689)."""

from __future__ import annotations

import argparse
import importlib.util
import io
import json
import math
import random
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

MODULE_PATH = Path(__file__).resolve().parent / "voice_bench.py"
SPEC = importlib.util.spec_from_file_location("voice_bench", MODULE_PATH)
assert SPEC and SPEC.loader
vb = importlib.util.module_from_spec(SPEC)
sys.modules["voice_bench"] = vb
SPEC.loader.exec_module(vb)


def _make_args(**overrides: object) -> argparse.Namespace:
    parser = vb.build_arg_parser()
    defaults = vars(parser.parse_args([]))
    defaults.update(overrides)
    return argparse.Namespace(**defaults)


def _all_tools_available() -> dict[str, dict[str, object]]:
    return {
        "python3": {"available": True, "path": sys.executable, "version": "3.12"},
        "lk": {"available": True, "path": "/usr/local/bin/lk", "version": "lk version 3.0.2"},
        "docker": {"available": True, "path": "/usr/bin/docker", "version": "Docker version 27"},
        "tc": {"available": True, "path": "/sbin/tc", "version": "tc utility, iproute2"},
        "ip": {"available": True, "path": "/sbin/ip", "version": "ip utility, iproute2"},
    }


def _completed(args: object, returncode: int = 0, stdout: str = "", stderr: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess(args=args, returncode=returncode, stdout=stdout, stderr=stderr)


class TestPublishOptions(unittest.TestCase):
    def test_voice_profile_matches_mumbo_voice_defaults(self) -> None:
        opts = vb.build_publish_options("voice")
        self.assertEqual(opts["codec"], "opus")
        self.assertEqual(opts["max_bitrate_bps"], 128_000)
        self.assertTrue(opts["dtx"])
        self.assertTrue(opts["red"])
        self.assertTrue(opts["in_band_fec"])
        self.assertEqual(opts["channels"], 1)
        self.assertEqual(opts["sample_rate_hz"], 48_000)

    def test_low_bandwidth_clamps_target_bitrate_to_ceiling(self) -> None:
        opts = vb.build_publish_options("low_bandwidth", target_bitrate_bps=256_000)
        self.assertEqual(opts["max_bitrate_bps"], 12_000)
        self.assertTrue(opts["dtx"])
        self.assertTrue(opts["red"])

    def test_music_hifi_is_stereo_without_dtx(self) -> None:
        opts = vb.build_publish_options("music_hifi")
        self.assertEqual(opts["max_bitrate_bps"], 256_000)
        self.assertFalse(opts["dtx"])
        self.assertTrue(opts["red"])
        self.assertEqual(opts["channels"], 2)

    def test_unknown_profile_raises(self) -> None:
        with self.assertRaises(ValueError):
            vb.build_publish_options("ultrasonic")


class TestDelayEstimation(unittest.TestCase):
    def test_chirp_known_offset_fft_path(self) -> None:
        sr = 48_000
        offset_ms = 42.5
        pulse, track = vb.generate_probe_track("chirp", sample_rate=sr, duration_s=0.3, offset_ms=offset_ms)
        est = vb.estimate_delay_ms(pulse, track, sample_rate=sr, max_delay_ms=200.0)
        self.assertTrue(est["valid"])
        self.assertAlmostEqual(est["delay_ms"], offset_ms, delta=0.1)
        self.assertGreater(est["peak_correlation"], 0.99)

    def test_click_known_offset_with_noise(self) -> None:
        sr = 16_000
        offset_ms = 85.0
        pulse, track = vb.generate_probe_track("click", sample_rate=sr, duration_s=0.25, offset_ms=offset_ms)
        rng = random.Random(42)
        noisy = [s * 0.6 + rng.gauss(0.0, 0.02) for s in track]
        est = vb.estimate_delay_ms(pulse, noisy, sample_rate=sr, max_delay_ms=150.0)
        self.assertTrue(est["valid"])
        self.assertAlmostEqual(est["delay_ms"], offset_ms, delta=0.15)
        self.assertGreater(est["peak_correlation"], 0.85)
        self.assertIsNotNone(est["snr_db"])

    def test_direct_correlation_small_signal(self) -> None:
        ref = [0.0, 0.5, 1.0, 0.5, 0.0]
        rec = [0.0] * 7 + ref + [0.0] * 5
        est = vb.estimate_delay_ms(ref, rec, sample_rate=1_000, max_delay_ms=12.0)
        self.assertTrue(est["valid"])
        self.assertEqual(est["lag_samples"], 7)
        self.assertAlmostEqual(est["delay_ms"], 7.0, places=4)

    def test_silent_recording_marked_invalid(self) -> None:
        pulse = vb.generate_click_signal(sample_rate=8_000)
        recorded = [0.0] * 1_000
        est = vb.estimate_delay_ms(pulse, recorded, sample_rate=8_000)
        self.assertFalse(est["valid"])
        self.assertEqual(est["peak_correlation"], 0.0)

    def test_summarize_delays_ms(self) -> None:
        summary = vb.summarize_delays_ms([10.0, 20.0, 30.0, 40.0, 100.0])
        self.assertEqual(summary["count"], 5)
        self.assertEqual(summary["min_ms"], 10.0)
        self.assertEqual(summary["median_ms"], 30.0)
        self.assertEqual(summary["max_ms"], 100.0)
        self.assertAlmostEqual(summary["p95_ms"], 88.0, places=3)

    def test_wav_roundtrip_and_offline_delay_scenario(self) -> None:
        sr = 16_000
        offset_ms = 60.0
        pulse, track = vb.generate_probe_track("chirp", sample_rate=sr, duration_s=0.25, offset_ms=offset_ms)
        with tempfile.TemporaryDirectory() as tmpdir:
            ref_path = Path(tmpdir) / "ref.wav"
            rec_path = Path(tmpdir) / "rec.wav"
            vb.write_wav_mono_s16(ref_path, pulse, sr)
            vb.write_wav_mono_s16(rec_path, track, sr)
            args = _make_args(
                scenario="delay",
                reference_wav=str(ref_path),
                recorded_wav=str(rec_path),
                max_delay_ms=200.0,
            )
            res = vb.run_delay_scenario(args, _all_tools_available(), vb.build_publish_options("voice"))
            self.assertEqual(res["status"], "ok")
            self.assertTrue(res["passed"])
            self.assertAlmostEqual(res["summary"]["median_ms"], offset_ms, delta=0.1)
            self.assertIn("hardware delay", res["caveat"])

    def test_delay_sample_rate_mismatch_errors(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            ref_path = Path(tmpdir) / "ref.wav"
            rec_path = Path(tmpdir) / "rec.wav"
            vb.write_wav_mono_s16(ref_path, vb.generate_click_signal(8_000), 8_000)
            vb.write_wav_mono_s16(rec_path, vb.generate_click_signal(16_000), 16_000)
            args = _make_args(reference_wav=str(ref_path), recorded_wav=str(rec_path))
            res = vb.run_delay_scenario(args, _all_tools_available(), vb.build_publish_options("voice"))
            self.assertEqual(res["status"], "error")
            self.assertFalse(res["passed"])


class TestStatsParsing(unittest.TestCase):
    def test_webrtc_camel_case_report_dict(self) -> None:
        payload = {
            "cand-1": {"type": "candidate-pair", "state": "succeeded"},
            "in-audio-1": {
                "type": "inbound-rtp",
                "kind": "audio",
                "totalSamplesReceived": 480_000,
                "concealedSamples": 48_000,
                "silentConcealedSamples": 12_000,
                "concealmentEvents": 25,
                "packetsReceived": 900,
                "packetsLost": 100,
                "bytesReceived": 180_000,
                "jitter": 0.012,
                "jitterBufferDelay": 20.0,
                "jitterBufferEmittedCount": 1_000,
            },
        }
        parsed = vb.parse_webrtc_inbound_audio_stats(payload)
        self.assertEqual(parsed["streams"], 1)
        self.assertAlmostEqual(parsed["concealed_sample_ratio"], 0.1, places=6)
        self.assertAlmostEqual(parsed["active_concealed_sample_ratio"], 0.075, places=6)
        self.assertAlmostEqual(parsed["concealed_pct"], 10.0, places=3)
        self.assertAlmostEqual(parsed["active_concealed_pct"], 7.5, places=3)
        self.assertAlmostEqual(parsed["packet_loss_pct"], 10.0, places=3)
        self.assertAlmostEqual(parsed["jitter_ms"], 12.0, places=3)
        self.assertAlmostEqual(parsed["jitter_buffer_delay_ms"], 20.0, places=3)

    def test_webrtc_snake_case_wrapper_and_delta(self) -> None:
        before_raw = {
            "stats": [
                {
                    "type": "inbound_rtp",
                    "media_type": "audio",
                    "total_samples_received": 100_000,
                    "concealed_samples": 1_000,
                    "silent_concealed_samples": 500,
                    "concealment_events": 1,
                    "packets_received": 100,
                    "packets_lost": 2,
                    "bytes_received": 20_000,
                }
            ]
        }
        after_raw = {
            "stats": [
                {
                    "type": "inbound_rtp",
                    "media_type": "audio",
                    "total_samples_received": 200_000,
                    "concealed_samples": 16_000,
                    "silent_concealed_samples": 500,
                    "concealment_events": 9,
                    "packets_received": 185,
                    "packets_lost": 17,
                    "bytes_received": 38_000,
                    "jitter": 0.025,
                }
            ]
        }
        before = vb.parse_webrtc_inbound_audio_stats(before_raw)
        after = vb.parse_webrtc_inbound_audio_stats(after_raw)
        delta = vb.compute_inbound_audio_delta(before, after)
        self.assertEqual(delta["total_samples_received"], 100_000)
        self.assertEqual(delta["concealed_samples"], 15_000)
        self.assertAlmostEqual(delta["concealed_pct"], 15.0, places=3)
        self.assertAlmostEqual(delta["packet_loss_pct"], 15.0, places=3)

    def test_webrtc_negative_delta_raises(self) -> None:
        with self.assertRaises(ValueError):
            vb.compute_inbound_audio_delta({"total_samples_received": 10}, {"total_samples_received": 5})

    def test_webrtc_missing_audio_raises(self) -> None:
        with self.assertRaises(ValueError):
            vb.parse_webrtc_inbound_audio_stats([{"type": "inbound-rtp", "kind": "video"}])

    def test_docker_stats_line_and_summary(self) -> None:
        line1 = json.dumps(
            {
                "Name": "mumbo-livekit",
                "ID": "abc123",
                "CPUPerc": "14.50%",
                "MemUsage": "120MiB / 8GiB",
                "NetIO": "1.0MB / 10.0MB",
            }
        )
        line2 = json.dumps(
            {
                "Name": "mumbo-livekit",
                "ID": "abc123",
                "CPUPerc": "25.50%",
                "MemUsage": "140MiB / 8GiB",
                "NetIO": "2.0MB / 12.5MB",
            }
        )
        s1 = vb.parse_docker_stats_line(line1)
        s2 = vb.parse_docker_stats_line(line2)
        self.assertEqual(s1["cpu_pct"], 14.5)
        self.assertAlmostEqual(s1["mem_used_mib"], 120.0, places=2)
        self.assertAlmostEqual(s1["mem_limit_mib"], 8192.0, places=2)
        summary = vb._summarize_container_samples([s1, s2], elapsed_s=2.0)
        self.assertEqual(summary["cpu_pct_peak"], 25.5)
        self.assertAlmostEqual(summary["egress_mbps"], 10.0, places=3)
        self.assertAlmostEqual(summary["ingress_mbps"], 4.0, places=3)

    def test_prometheus_and_lk_output_parsers(self) -> None:
        prom = vb.parse_prometheus_metrics(
            "# HELP livekit_participant_total total\n"
            "livekit_participant_total{node=\"a\"} 20\n"
            "livekit_participant_total{node=\"b\"} 5\n"
            "livekit_room_total 1\n"
        )
        self.assertEqual(prom["livekit_participant_total"], 25.0)
        self.assertEqual(prom["livekit_room_total"], 1.0)

        lk_parsed = vb.parse_lk_load_test_output(
            "Starting load test\nTotal published tracks: 5\nError: transient retry\n"
        )
        self.assertTrue(lk_parsed["has_errors"])
        self.assertEqual(len(lk_parsed["summary_lines"]), 1)


class TestMissingToolsAndSafety(unittest.TestCase):
    def test_netem_refuses_empty_netns(self) -> None:
        with self.assertRaises(ValueError):
            vb.build_netem_commands("", "eth0", 5.0, 100)

    def test_netem_commands_scoped_to_netns(self) -> None:
        cmds = vb.build_netem_commands("mumbo-ns", "veth0", 15.0, 100)
        self.assertEqual(
            cmds,
            [["ip", "netns", "exec", "mumbo-ns", "tc", "qdisc", "replace", "dev", "veth0", "root", "netem", "delay", "100ms", "loss", "random", "15%"]],
        )
        clear_cmds = vb.build_netem_commands("mumbo-ns", "veth0", 0.0, 0)
        self.assertEqual(clear_cmds[0][-1], "root")
        self.assertIn("del", clear_cmds[0])

    def test_lk_load_test_cmd_omits_secrets(self) -> None:
        cmd = vb.build_lk_load_test_cmd("room-1", "20s", 5, 45)
        self.assertEqual(cmd[:3], ["lk", "perf", "load-test"])
        self.assertNotIn("--api-secret", cmd)
        self.assertNotIn("--api-key", cmd)
        self.assertIn("--no-simulcast", cmd)
        self.assertIn("--simulate-speakers", cmd)

    def test_missing_tools_never_pass(self) -> None:
        tools = {
            "python3": {"available": True, "path": sys.executable, "version": "3.12"},
            "lk": {"available": False, "path": None, "version": None},
            "docker": {"available": False, "path": None, "version": None},
            "tc": {"available": False, "path": None, "version": None},
            "ip": {"available": False, "path": None, "version": None},
        }
        args = _make_args()
        pub = vb.build_publish_options("voice")
        delay_res = vb.run_delay_scenario(args, tools, pub)
        loss_res = vb.run_loss_scenario(args, tools, pub)
        cap_res = vb.run_capacity_scenario(args, tools, pub)

        for res in (delay_res, loss_res, cap_res):
            self.assertEqual(res["status"], "skipped")
            self.assertFalse(res["passed"])
            self.assertTrue(res["missing_tools"])

        report, exit_code = vb.build_report(
            {"delay": delay_res, "loss": loss_res, "capacity": cap_res},
            tools,
            pub,
            hardware={"os": "Test"},
            git_commit="abc1234",
        )
        self.assertEqual(report["overall_status"], "skipped")
        self.assertEqual(exit_code, vb.EXIT_SKIPPED)
        self.assertNotEqual(exit_code, 0)

    def test_error_takes_precedence_over_skip(self) -> None:
        report, exit_code = vb.build_report(
            {
                "delay": {"status": "error", "passed": False, "reason": "boom"},
                "loss": {"status": "skipped", "passed": False, "reason": "no tc"},
            },
            _all_tools_available(),
            vb.build_publish_options("voice"),
            hardware={"os": "Test"},
            git_commit="abc1234",
        )
        self.assertEqual(report["overall_status"], "error")
        self.assertEqual(exit_code, vb.EXIT_ERROR)

    def test_capacity_skips_when_container_not_running(self) -> None:
        args = _make_args(scenario="capacity")
        res = vb.run_capacity_scenario(
            args,
            _all_tools_available(),
            vb.build_publish_options("voice"),
            runner=lambda cmd, timeout=10.0, env=None: _completed(cmd, returncode=1, stderr="No such container"),
            docker_up=True,
        )
        self.assertEqual(res["status"], "skipped")
        self.assertFalse(res["passed"])
        self.assertIn("container:mumbo-livekit", res["missing_tools"])

    def test_cli_json_missing_tc_exits_nonzero(self) -> None:
        buf = io.StringIO()
        missing_tools = {
            "python3": {"available": True, "path": sys.executable, "version": "3.12"},
            "lk": {"available": True, "path": "/opt/homebrew/bin/lk", "version": "3.0.2"},
            "docker": {"available": True, "path": "/usr/local/bin/docker", "version": "27"},
            "tc": {"available": False, "path": None, "version": None},
            "ip": {"available": False, "path": None, "version": None},
        }
        with mock.patch.object(vb, "detect_tool_versions", return_value=missing_tools):
            with redirect_stdout(buf):
                rc = vb.main(["--scenario", "loss", "--json"])
        self.assertEqual(rc, vb.EXIT_SKIPPED)
        payload = json.loads(buf.getvalue())
        self.assertEqual(payload["overall_status"], "skipped")
        self.assertEqual(payload["scenarios"]["loss"]["status"], "skipped")
        self.assertIn("tc", payload["scenarios"]["loss"]["missing_tools"])
        self.assertNotIn("secret", json.dumps(payload).lower())


if __name__ == "__main__":
    unittest.main()
