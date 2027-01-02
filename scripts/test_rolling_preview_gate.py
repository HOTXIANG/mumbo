"""Unit tests for scripts/rolling_preview_gate.py."""

from __future__ import annotations

from datetime import datetime, timedelta, timezone
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT_DIR = Path(__file__).resolve().parent
GATE_SCRIPT = SCRIPT_DIR / "rolling_preview_gate.py"

sys.path.insert(0, str(SCRIPT_DIR))
import rolling_preview_gate as gate  # noqa: E402

SHA_A = "a" * 40
SHA_B = "b" * 40


class ParsePublishedCommitShaTests(unittest.TestCase):
    def test_parses_live_release_body_format(self) -> None:
        body = (
            "## Mumbo Rolling Preview (`e80d94f`)\n\n"
            "Built automatically at `2026-12-31T14:11:56Z` from commit "
            "`e80d94f608ff6027dd30cf711aba19e59a7de6e2`.\n"
        )
        self.assertEqual(
            gate.parse_published_commit_sha(body),
            "e80d94f608ff6027dd30cf711aba19e59a7de6e2",
        )

    def test_normalizes_uppercase_hex(self) -> None:
        body = "from commit `ABCDEF0123456789ABCDEF0123456789ABCDEF01`."
        self.assertEqual(
            gate.parse_published_commit_sha(body),
            "abcdef0123456789abcdef0123456789abcdef01",
        )

    def test_returns_none_for_missing_or_short_sha(self) -> None:
        self.assertIsNone(gate.parse_published_commit_sha(""))
        self.assertIsNone(gate.parse_published_commit_sha("from commit `e80d94f`."))
        self.assertIsNone(gate.parse_published_commit_sha("no sha here"))

    def test_parse_published_at_live_format(self) -> None:
        body = (
            "## Mumbo Rolling Preview (`fd9e2a6`)\n\n"
            "Built automatically at `2027-01-02T03:23:10Z` from commit "
            "`fd9e2a6ff4befdedd27913747313fb6602493e2f`.\n"
        )
        self.assertEqual(
            gate.parse_published_at(body),
            datetime(2027, 1, 2, 3, 23, 10, tzinfo=timezone.utc),
        )

    def test_parse_published_at_missing_or_malformed(self) -> None:
        self.assertIsNone(gate.parse_published_at(""))
        self.assertIsNone(gate.parse_published_at("Built automatically at `not-a-time`."))
        self.assertIsNone(gate.parse_published_at("Built automatically at `2027-99-99T00:00:00Z`."))


class PackagedPreviewPathTests(unittest.TestCase):
    def test_includes_packaged_targets(self) -> None:
        included = [
            "server/cmd/mumbo-server/main.go",
            "server/internal/api/audio_mix.go",
            "core/crates/mumbo-core/src/lib.rs",
            "core/Cargo.lock",
            "clients/windows/src/Mumbo.Windows/MainWindow.xaml.cs",
            "clients/linux/Cargo.toml",
            "clients/linux/src/main.rs",
            "clients/apple/Sources/MumboUI/MumboRootView.swift",
            "clients/apple/Package.swift",
            ".github/workflows/rolling-preview.yml",
            "scripts/rolling_preview_gate.py",
            "scripts/package-macos-dmg.sh",
            "scripts/generate_update_manifest.py",
            "scripts/perf_budget.py",
            "scripts/perf_budgets.json",
            "scripts/qa_real_user_gate.py",
            "./server/internal/config/config.go",
            r"clients\windows\src\Mumbo.Core\Services\MumboSessionStore.cs",
        ]
        for path in included:
            with self.subTest(path=path):
                self.assertTrue(gate.is_packaged_preview_path(path))

    def test_excludes_non_packaged_paths(self) -> None:
        excluded = [
            "",
            "README.md",
            "docs/RELEASE_DISTRIBUTION.md",
            "server/README.md",
            "server/internal/api/audio_mix_test.go",
            "clients/windows/tests/Mumbo.Core.Tests/AuthPersistenceAndUxTests.cs",
            "clients/windows/README.md",
            "clients/apple/Tests/MumboUITests/IOSStackBudgetRegressionTests.swift",
            "clients/apple/iOSApp/MumboiOSApp.swift",
            "clients/apple/README.md",
            "clients/android/app/src/main/kotlin/com/mumbo/android/MainActivity.kt",
            "clients/web/src/main.ts",
            "admin/src/app.tsx",
            "protocol/openapi.yaml",
            "deploy/docker-compose.dev.yml",
            ".github/workflows/ci-web.yml",
            ".github/workflows/release.yml",
            "scripts/agent-flow.sh",
            "scripts/test_rolling_preview_gate.py",
            "scripts/qa_win_real_user.py",
        ]
        for path in excluded:
            with self.subTest(path=path):
                self.assertFalse(gate.is_packaged_preview_path(path))


class EvaluateGateTests(unittest.TestCase):
    def _eval(
        self,
        *,
        event_name: str = "schedule",
        ref: str = "refs/heads/main",
        head_sha: str = SHA_B,
        lookup: gate.ReleaseLookupResult | None = None,
        exists: bool = True,
        ancestors: set[tuple[str, str]] | None = None,
        changed: list[str] | None = None,
    ) -> gate.GateDecision:
        anc_set = ancestors if ancestors is not None else {(SHA_A, SHA_B)}
        return gate.evaluate_gate(
            event_name=event_name,
            ref=ref,
            head_sha=head_sha,
            repo="mumbo-org/mumbo",
            release_tag="preview",
            lookup_release=lambda _r, _t: lookup
            or gate.ReleaseLookupResult(status="ok", body=f"from commit `{SHA_A}`."),
            commit_exists=lambda _s: exists,
            is_ancestor=lambda old, new: (old, new) in anc_set,
            changed_files=lambda _a, _b: list(changed or []),
        )

    def test_non_schedule_events_always_build(self) -> None:
        for evt in ("workflow_dispatch", "pull_request"):
            with self.subTest(event=evt):
                d = self._eval(
                    event_name=evt,
                    ref="refs/pull/1046/merge",
                    lookup=gate.ReleaseLookupResult(status="error", detail="should not run"),
                )
                self.assertTrue(d.should_build)
                self.assertIn(evt, d.reason)

    def test_scheduled_non_main_ref_skips(self) -> None:
        d = self._eval(ref="refs/heads/feature")
        self.assertFalse(d.should_build)
        self.assertIn("non-main", d.reason)

    def test_release_not_found_triggers_initial_build(self) -> None:
        d = self._eval(lookup=gate.ReleaseLookupResult(status="not_found", detail="404"))
        self.assertTrue(d.should_build)
        self.assertEqual(d.last_published_sha, "")

    def test_release_api_error_fails_safe_skip(self) -> None:
        d = self._eval(lookup=gate.ReleaseLookupResult(status="error", detail="HTTP 502\nbad"))
        self.assertFalse(d.should_build)
        self.assertIn("transient error", d.reason)

    def test_missing_sha_in_release_body_rebuilds(self) -> None:
        d = self._eval(lookup=gate.ReleaseLookupResult(status="ok", body="No commit listed"))
        self.assertTrue(d.should_build)
        self.assertEqual(d.last_published_sha, "")

    def test_head_equals_published_sha_skips(self) -> None:
        d = self._eval(head_sha=SHA_A)
        self.assertFalse(d.should_build)
        self.assertEqual(d.last_published_sha, SHA_A)

    def test_missing_published_commit_in_history_rebuilds(self) -> None:
        d = self._eval(exists=False)
        self.assertTrue(d.should_build)
        self.assertEqual(d.last_published_sha, SHA_A)

    def test_head_behind_published_refuses_downgrade(self) -> None:
        d = self._eval(ancestors={(SHA_B, SHA_A)})
        self.assertFalse(d.should_build)
        self.assertIn("downgrade", d.reason)

    def test_diverged_history_rebuilds(self) -> None:
        d = self._eval(ancestors=set())
        self.assertTrue(d.should_build)
        self.assertIn("diverged", d.reason)

    def test_only_excluded_files_changed_skips(self) -> None:
        d = self._eval(
            changed=[
                "docs/RELEASE_DISTRIBUTION.md",
                "clients/android/app/MainActivity.kt",
                "clients/web/src/main.ts",
                "server/internal/api/audio_mix_test.go",
            ]
        )
        self.assertFalse(d.should_build)
        self.assertEqual(d.last_published_sha, SHA_A)
        self.assertEqual(d.matched_files, ())

    def test_mixed_files_with_packaged_target_builds(self) -> None:
        d = self._eval(
            changed=[
                "docs/RELEASE_DISTRIBUTION.md",
                "clients/android/app/MainActivity.kt",
                "server/internal/api/audio_mix.go",
            ]
        )
        self.assertTrue(d.should_build)
        self.assertEqual(d.last_published_sha, SHA_A)
        self.assertEqual(d.matched_files, ("server/internal/api/audio_mix.go",))

    def test_filter_preserves_dot_github_prefix(self) -> None:
        self.assertEqual(
            gate.filter_packaged_preview_paths(
                ["./.github/workflows/rolling-preview.yml", ".github/workflows/rolling-preview.yml"]
            ),
            [".github/workflows/rolling-preview.yml"],
        )


class PushAndCooldownTests(unittest.TestCase):
    def _body(self, sha: str = SHA_A, ts: str = "2027-01-02T03:00:00Z") -> str:
        return f"Built automatically at `{ts}` from commit `{sha}`."

    def test_push_non_main_ref_skips(self) -> None:
        d = gate.evaluate_gate(
            event_name="push",
            ref="refs/heads/feature",
            head_sha=SHA_B,
            repo="mumbo-org/mumbo",
            lookup_release=lambda _r, _t: gate.ReleaseLookupResult(status="error"),
        )
        self.assertFalse(d.should_build)
        self.assertIn("non-main", d.reason)

    def test_push_non_packaged_skips_immediately_without_sleep(self) -> None:
        sleeps: list[float] = []
        now = datetime(2027, 1, 2, 3, 1, 0, tzinfo=timezone.utc)
        d = gate.evaluate_gate(
            event_name="push",
            ref="refs/heads/main",
            head_sha=SHA_B,
            repo="mumbo-org/mumbo",
            cooldown_seconds=1800,
            poll_interval_seconds=30,
            current_run_id=100,
            lookup_release=lambda _r, _t: gate.ReleaseLookupResult(status="ok", body=self._body()),
            commit_exists=lambda _s: True,
            is_ancestor=lambda o, n: (o, n) == (SHA_A, SHA_B),
            changed_files=lambda _a, _b: ["docs/RELEASE_DISTRIBUTION.md", "clients/web/src/main.ts"],
            newer_active_run=lambda _r, _w, _id: None,
            now_fn=lambda: now,
            sleep_fn=sleeps.append,
        )
        self.assertFalse(d.should_build)
        self.assertEqual(sleeps, [])

    def test_push_packaged_after_cooldown_builds_without_sleep(self) -> None:
        sleeps: list[float] = []
        now = datetime(2027, 1, 2, 3, 31, 0, tzinfo=timezone.utc)
        d = gate.evaluate_gate(
            event_name="push",
            ref="refs/heads/main",
            head_sha=SHA_B,
            repo="mumbo-org/mumbo",
            cooldown_seconds=1800,
            poll_interval_seconds=30,
            current_run_id=100,
            lookup_release=lambda _r, _t: gate.ReleaseLookupResult(status="ok", body=self._body()),
            commit_exists=lambda _s: True,
            is_ancestor=lambda o, n: (o, n) == (SHA_A, SHA_B),
            changed_files=lambda _a, _b: ["server/internal/api/audio_mix.go"],
            newer_active_run=lambda _r, _w, _id: None,
            now_fn=lambda: now,
            sleep_fn=sleeps.append,
        )
        self.assertTrue(d.should_build)
        self.assertEqual(sleeps, [])

    def test_push_waits_cooldown_polls_then_builds(self) -> None:
        clock = [datetime(2027, 1, 2, 3, 29, 0, tzinfo=timezone.utc)]
        sleeps: list[float] = []

        def fake_sleep(sec: float) -> None:
            sleeps.append(sec)
            clock[0] = clock[0] + timedelta(seconds=sec)

        d = gate.evaluate_gate(
            event_name="push",
            ref="refs/heads/main",
            head_sha=SHA_B,
            repo="mumbo-org/mumbo",
            cooldown_seconds=1800,
            poll_interval_seconds=30,
            current_run_id=100,
            lookup_release=lambda _r, _t: gate.ReleaseLookupResult(status="ok", body=self._body()),
            commit_exists=lambda _s: True,
            is_ancestor=lambda o, n: (o, n) == (SHA_A, SHA_B),
            changed_files=lambda _a, _b: ["core/Cargo.toml"],
            newer_active_run=lambda _r, _w, _id: None,
            now_fn=lambda: clock[0],
            sleep_fn=fake_sleep,
        )
        self.assertTrue(d.should_build)
        self.assertEqual(sleeps, [30.0, 30.0])

    def test_push_yields_mid_cooldown_to_newer_run(self) -> None:
        clock = [datetime(2027, 1, 2, 3, 20, 0, tzinfo=timezone.utc)]
        sleeps: list[float] = []
        checks = [0]

        def fake_newer(_r: str, _w: str, _id: int) -> int | None:
            checks[0] += 1
            return 205 if checks[0] >= 2 else None

        def fake_sleep(sec: float) -> None:
            sleeps.append(sec)
            clock[0] = clock[0] + timedelta(seconds=sec)

        d = gate.evaluate_gate(
            event_name="push",
            ref="refs/heads/main",
            head_sha=SHA_B,
            repo="mumbo-org/mumbo",
            cooldown_seconds=1800,
            poll_interval_seconds=30,
            current_run_id=100,
            lookup_release=lambda _r, _t: gate.ReleaseLookupResult(status="ok", body=self._body()),
            commit_exists=lambda _s: True,
            is_ancestor=lambda o, n: (o, n) == (SHA_A, SHA_B),
            changed_files=lambda _a, _b: ["clients/linux/src/main.rs"],
            newer_active_run=fake_newer,
            now_fn=lambda: clock[0],
            sleep_fn=fake_sleep,
        )
        self.assertFalse(d.should_build)
        self.assertIn("superseded", d.reason)
        self.assertIn("205", d.reason)
        self.assertEqual(sleeps, [30.0])

    def test_push_yields_immediately_when_newer_run_queued_after_cooldown(self) -> None:
        sleeps: list[float] = []
        now = datetime(2027, 1, 2, 4, 0, 0, tzinfo=timezone.utc)
        d = gate.evaluate_gate(
            event_name="push",
            ref="refs/heads/main",
            head_sha=SHA_B,
            repo="mumbo-org/mumbo",
            cooldown_seconds=1800,
            poll_interval_seconds=30,
            current_run_id=100,
            lookup_release=lambda _r, _t: gate.ReleaseLookupResult(status="ok", body=self._body()),
            commit_exists=lambda _s: True,
            is_ancestor=lambda o, n: (o, n) == (SHA_A, SHA_B),
            changed_files=lambda _a, _b: ["clients/windows/src/Mumbo.Windows/MainWindow.xaml.cs"],
            newer_active_run=lambda _r, _w, _id: 999,
            now_fn=lambda: now,
            sleep_fn=sleeps.append,
        )
        self.assertFalse(d.should_build)
        self.assertIn("superseded", d.reason)
        self.assertEqual(sleeps, [])

    def test_push_missing_timestamp_builds_without_sleep(self) -> None:
        sleeps: list[float] = []
        d = gate.evaluate_gate(
            event_name="push",
            ref="refs/heads/main",
            head_sha=SHA_B,
            repo="mumbo-org/mumbo",
            cooldown_seconds=1800,
            current_run_id=100,
            lookup_release=lambda _r, _t: gate.ReleaseLookupResult(
                status="ok", body=f"from commit `{SHA_A}`."
            ),
            commit_exists=lambda _s: True,
            is_ancestor=lambda o, n: (o, n) == (SHA_A, SHA_B),
            changed_files=lambda _a, _b: ["server/cmd/mumbo-server/main.go"],
            newer_active_run=lambda _r, _w, _id: None,
            sleep_fn=sleeps.append,
        )
        self.assertTrue(d.should_build)
        self.assertEqual(sleeps, [])

    def test_workflow_dispatch_bypasses_cooldown_and_lookup(self) -> None:
        sleeps: list[float] = []
        d = gate.evaluate_gate(
            event_name="workflow_dispatch",
            ref="refs/heads/main",
            head_sha=SHA_B,
            repo="mumbo-org/mumbo",
            cooldown_seconds=1800,
            current_run_id=100,
            lookup_release=lambda _r, _t: (_ for _ in ()).throw(AssertionError("should not lookup")),
            newer_active_run=lambda _r, _w, _id: 999,
            sleep_fn=sleeps.append,
        )
        self.assertTrue(d.should_build)
        self.assertEqual(sleeps, [])


class OutputAndCliTests(unittest.TestCase):
    def test_write_github_outputs_sanitizes_newlines(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "github_output.txt"
            gate.write_github_outputs(
                str(out_path),
                gate.GateDecision(
                    should_build=False,
                    last_published_sha=SHA_A,
                    reason="line1\nline2\r\nline3",
                ),
            )
            content = out_path.read_text(encoding="utf-8")
            self.assertEqual(
                content.splitlines(),
                [
                    "should_build=false",
                    f"last_published_sha={SHA_A}",
                    "reason=line1 line2  line3",
                ],
            )

    def test_cli_workflow_dispatch_writes_true_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "out.txt"
            proc = subprocess.run(
                [
                    sys.executable,
                    "-B",
                    str(GATE_SCRIPT),
                    "--event-name",
                    "workflow_dispatch",
                    "--ref",
                    "refs/heads/main",
                    "--head-sha",
                    SHA_B,
                    "--repo",
                    "mumbo-org/mumbo",
                    "--github-output",
                    str(out_path),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            lines = out_path.read_text(encoding="utf-8").splitlines()
            self.assertIn("should_build=true", lines)


if __name__ == "__main__":
    unittest.main()
