"""Unit tests for scripts/generate_update_manifest.py and update-manifest fixtures."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
GENERATOR = SCRIPT_DIR / "generate_update_manifest.py"
FIXTURE_DIR = REPO_ROOT / "protocol" / "fixtures" / "update-manifest"
SAMPLE_PATH = FIXTURE_DIR / "manifest.sample.json"
INVALID_CASES_PATH = FIXTURE_DIR / "invalid-cases.json"
SCHEMA_PATH = REPO_ROOT / "protocol" / "update-manifest.schema.json"

sys.path.insert(0, str(SCRIPT_DIR))
import generate_update_manifest as gen  # noqa: E402


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class UpdateManifestContractTests(unittest.TestCase):
    def test_schema_is_draft_2020_12_and_strict(self) -> None:
        schema = json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))
        self.assertEqual(schema["$schema"], "https://json-schema.org/draft/2020-12/schema")
        self.assertFalse(schema["additionalProperties"])
        self.assertFalse(schema["$defs"]["artifactEntry"]["additionalProperties"])
        self.assertIn("if", schema["$defs"]["artifactEntry"])
        self.assertIn("then", schema["$defs"]["artifactEntry"])
        self.assertIn("else", schema["$defs"]["artifactEntry"])

    def test_sample_manifest_valid_and_covers_all_platforms(self) -> None:
        sample = json.loads(SAMPLE_PATH.read_text(encoding="utf-8"))
        errors = gen.validate_manifest(sample)
        self.assertEqual(errors, [], msg=f"unexpected errors: {errors}")

        platforms = {a["platform"] for a in sample["artifacts"]}
        self.assertEqual(
            platforms, {"macos", "ios", "windows", "linux", "android", "web"}
        )

        # Every URL in the fixture must use RFC 2606 example.invalid domain.
        self.assertIn("example.invalid", sample["release_notes_url"])
        for artifact in sample["artifacts"]:
            self.assertIn("example.invalid", artifact["url"])
            for murl in artifact.get("mirror_urls", []):
                self.assertIn("example.invalid", murl)
            if artifact["platform"] == "ios":
                self.assertEqual(artifact["install_mode"], "external_release_link")
                self.assertNotIn("sha256", artifact)
                self.assertNotIn("size_bytes", artifact)
                self.assertNotIn("filename", artifact)

    def test_all_invalid_cases_rejected(self) -> None:
        payload = json.loads(INVALID_CASES_PATH.read_text(encoding="utf-8"))
        cases = payload["cases"]
        self.assertGreaterEqual(len(cases), 10)
        for case in cases:
            with self.subTest(case=case["name"]):
                errors = gen.validate_manifest(case["manifest"])
                self.assertTrue(
                    errors,
                    msg=f"invalid case {case['name']!r} unexpectedly passed validation",
                )

    def test_cli_verify_only_accepts_sample_and_rejects_invalid(self) -> None:
        ok_proc = subprocess.run(
            [sys.executable, "-B", str(GENERATOR), "--verify-only", str(SAMPLE_PATH)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(ok_proc.returncode, 0, msg=ok_proc.stderr)

        with tempfile.TemporaryDirectory() as tmp:
            bad_path = Path(tmp) / "bad.json"
            bad_payload = json.loads(INVALID_CASES_PATH.read_text(encoding="utf-8"))["cases"][0]["manifest"]
            bad_path.write_text(json.dumps(bad_payload), encoding="utf-8")
            bad_proc = subprocess.run(
                [sys.executable, "-B", str(GENERATOR), "--verify-only", str(bad_path)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(bad_proc.returncode, 0)

    def test_generate_end_to_end_and_skips_server_binaries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()

            files = {
                "Mumbo-0.2.0-macos-universal.dmg": b"fake-dmg-bytes",
                "mumbo-macos-arm64.zip": b"fake-mac-zip",
                "mumbo-windows-x64.zip": b"fake-win-zip",
                "mumbo-linux-x64.tar.gz": b"fake-linux-tgz",
                "mumbo-android-arm64.apk": b"fake-apk-bytes",
                # Non-client files that must be skipped cleanly:
                "mumbo-server-linux-amd64": b"server-bin",
                "mumbo-server-windows-amd64.exe": b"server-exe",
                "mumbo-core-windows-x64.zip": b"core-zip",
                "mumbo-core-linux-x64.tar.gz": b"core-tgz",
                "mumbo-apple-mcp-macos-arm64.zip": b"mcp-zip",
            }
            sums_lines = []
            for name, content in sorted(files.items()):
                (dist / name).write_bytes(content)
                sums_lines.append(f"{_sha256_bytes(content)}  {name}")
            sums_path = dist / "SHA256SUMS"
            sums_path.write_text("\n".join(sums_lines) + "\n", encoding="utf-8")

            notes_file = Path(tmp) / "notes.md"
            notes_file.write_text("## Release 0.2.0\n\nSynthetic notes.\n", encoding="utf-8")

            out1 = Path(tmp) / "manifest1.json"
            out2 = Path(tmp) / "manifest2.json"

            common_args = [
                "--artifacts-dir", str(dist),
                "--channel", "stable",
                "--version", "0.2.0",
                "--tag", "v0.2.0",
                "--base-url", "https://example.invalid/mumbo/releases/download/v0.2.0",
                "--mirror-url", "https://mirror.example.invalid/mumbo/releases/download/v0.2.0",
                "--sha256sums", str(sums_path),
                "--generated-at", "2026-12-27T01:02:03Z",
                "--min-supported-version", "0.1.0",
                "--release-notes-url", "https://example.invalid/mumbo/releases/tag/v0.2.0",
                "--release-notes-file", str(notes_file),
                "--ios-release-url", "https://example.invalid/mumbo/releases/tag/v0.2.0",
            ]

            for out in (out1, out2):
                proc = subprocess.run(
                    [sys.executable, "-B", str(GENERATOR), *common_args, "--output", str(out)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(proc.returncode, 0, msg=proc.stderr)

            # Byte-for-byte deterministic output.
            raw1 = out1.read_bytes()
            raw2 = out2.read_bytes()
            self.assertEqual(raw1, raw2)
            self.assertTrue(raw1.endswith(b"\n"))

            manifest = json.loads(raw1.decode("utf-8"))
            self.assertEqual(gen.validate_manifest(manifest), [])
            filenames = [a.get("filename") for a in manifest["artifacts"] if "filename" in a]
            self.assertEqual(
                sorted(filenames),
                sorted([
                    "Mumbo-0.2.0-macos-universal.dmg",
                    "mumbo-macos-arm64.zip",
                    "mumbo-windows-x64.zip",
                    "mumbo-linux-x64.tar.gz",
                    "mumbo-android-arm64.apk",
                ]),
            )
            ios_entries = [a for a in manifest["artifacts"] if a["platform"] == "ios"]
            self.assertEqual(len(ios_entries), 1)
            self.assertEqual(ios_entries[0]["install_mode"], "external_release_link")
            self.assertNotIn("sha256", ios_entries[0])

    def test_mismatched_and_missing_sha256sums_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            data = b"windows-zip-content"
            (dist / "mumbo-windows-x64.zip").write_bytes(data)

            bad_sums = dist / "SHA256SUMS"
            bad_sums.write_text(f"{'0' * 64}  mumbo-windows-x64.zip\n", encoding="utf-8")
            with self.assertRaisesRegex(gen.ManifestError, "SHA-256 mismatch"):
                gen.generate_manifest(
                    artifacts_dir=dist,
                    channel="preview",
                    version="0.0.0-abc1234",
                    tag="preview",
                    base_url="https://example.invalid/mumbo/releases/download/preview",
                    sha256sums_path=bad_sums,
                    generated_at="2026-12-27T00:00:00Z",
                )

            empty_sums = dist / "SHA256SUMS.empty"
            empty_sums.write_text("", encoding="utf-8")
            with self.assertRaisesRegex(gen.ManifestError, "missing SHA256SUMS entry"):
                gen.generate_manifest(
                    artifacts_dir=dist,
                    channel="preview",
                    version="0.0.0-abc1234",
                    tag="preview",
                    base_url="https://example.invalid/mumbo/releases/download/preview",
                    sha256sums_path=empty_sums,
                    generated_at="2026-12-27T00:00:00Z",
                )

    def test_rejects_http_userinfo_duplicate_and_oversized_notes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            (dist / "mumbo-linux-x64.tar.gz").write_bytes(b"linux-bundle")

            with self.assertRaises(gen.ManifestError):
                gen.generate_manifest(
                    artifacts_dir=dist,
                    channel="stable",
                    version="0.2.0",
                    tag="v0.2.0",
                    base_url="http://example.invalid/mumbo/releases/download/v0.2.0",
                    generated_at="2026-12-27T00:00:00Z",
                )

            with self.assertRaises(gen.ManifestError):
                gen.generate_manifest(
                    artifacts_dir=dist,
                    channel="stable",
                    version="0.2.0",
                    tag="v0.2.0",
                    base_url="https://user:pass@example.invalid/mumbo/releases/download/v0.2.0",
                    generated_at="2026-12-27T00:00:00Z",
                )

            with self.assertRaisesRegex(gen.ManifestError, "release_notes_markdown"):
                gen.generate_manifest(
                    artifacts_dir=dist,
                    channel="stable",
                    version="0.2.0",
                    tag="v0.2.0",
                    base_url="https://example.invalid/mumbo/releases/download/v0.2.0",
                    release_notes_markdown="x" * (gen.MAX_RELEASE_NOTES_LEN + 1),
                    generated_at="2026-12-27T00:00:00Z",
                )

            # Duplicate (platform, arch, format): two macOS universal DMGs.
            dup_dist = Path(tmp) / "dup"
            dup_dist.mkdir()
            (dup_dist / "Mumbo-0.2.0-macos-universal.dmg").write_bytes(b"a")
            (dup_dist / "Mumbo-0.2.1-macos-universal.dmg").write_bytes(b"b")
            with self.assertRaisesRegex(gen.ManifestError, "duplicate"):
                gen.generate_manifest(
                    artifacts_dir=dup_dist,
                    channel="stable",
                    version="0.2.0",
                    tag="v0.2.0",
                    base_url="https://example.invalid/mumbo/releases/download/v0.2.0",
                    generated_at="2026-12-27T00:00:00Z",
                )

    def test_rejects_trailing_newlines_in_constrained_fields(self) -> None:
        base = json.loads(SAMPLE_PATH.read_text(encoding="utf-8"))
        for field in ("version", "tag", "generated_at", "release_notes_url"):
            mutated = json.loads(json.dumps(base))
            mutated[field] = mutated[field] + "\n"
            with self.subTest(field=field):
                self.assertTrue(gen.validate_manifest(mutated))
        for field in ("url", "filename", "sha256"):
            mutated = json.loads(json.dumps(base))
            mac = next(a for a in mutated["artifacts"] if a["platform"] == "macos")
            mac[field] = mac[field] + "\n"
            with self.subTest(artifact_field=field):
                self.assertTrue(gen.validate_manifest(mutated))

    def test_allow_empty_artifacts_on_server_only_dist(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            srv = b"server-only-binary"
            (dist / "mumbo-server-linux-amd64").write_bytes(srv)
            sums = dist / "SHA256SUMS"
            sums.write_text(f"{_sha256_bytes(srv)}  mumbo-server-linux-amd64\n", encoding="utf-8")
            out = dist / "update-manifest.json"

            # Without flag: fails non-zero.
            fail_proc = subprocess.run(
                [
                    sys.executable, "-B", str(GENERATOR),
                    "--artifacts-dir", str(dist),
                    "--channel", "stable",
                    "--version", "0.2.0",
                    "--tag", "v0.2.0",
                    "--base-url", "https://example.invalid/mumbo/releases/download/v0.2.0",
                    "--sha256sums", str(sums),
                    "--output", str(out),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(fail_proc.returncode, 0)
            self.assertFalse(out.exists())

            # With --allow-empty-artifacts: exits 0 and does not emit an invalid empty manifest.
            ok_proc = subprocess.run(
                [
                    sys.executable, "-B", str(GENERATOR),
                    "--artifacts-dir", str(dist),
                    "--channel", "stable",
                    "--version", "0.2.0",
                    "--tag", "v0.2.0",
                    "--base-url", "https://example.invalid/mumbo/releases/download/v0.2.0",
                    "--sha256sums", str(sums),
                    "--allow-empty-artifacts",
                    "--output", str(out),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(ok_proc.returncode, 0, msg=ok_proc.stderr)
            self.assertFalse(out.exists())


if __name__ == "__main__":
    unittest.main()
