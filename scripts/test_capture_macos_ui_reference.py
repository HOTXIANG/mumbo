#!/usr/bin/env python3
"""Offline stdlib unit tests for scripts/capture-macos-ui-reference.sh.

Compatible with both Linux and macOS CI (no GUI WindowServer session required).
Uses temporary directories and mocked PATH stubs to verify .app bundle staging,
rpath injection, conditional vtool SDK normalization, Info.plist generation,
inside-out ad-hoc codesign ordering, fail-closed macOS >= 26 preflight checks,
provenance logging, and env/arg/exit-code forwarding.
"""

from __future__ import annotations

import json
import os
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "capture-macos-ui-reference.sh"
VALID_PNG_HEADER = b"\x89PNG\r\n\x1a\n" + (b"\x00" * 4096)


def _write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class CaptureMacOSUIReferenceTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="mumbo-ui-ref-test-")
        self.root = Path(self._tmp.name)
        self.mock_bin = self.root / "mock-bin"
        self.mock_bin.mkdir()
        self.bin_dir = self.root / "swift-bin"
        self.bin_dir.mkdir()
        self.out_dir = self.root / "out"
        self.log_file = self.root / "calls.jsonl"
        self.sdk_state_file = self.root / "sdk-state.json"

        self._create_fake_swift_products()
        self._install_mock_tools()

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _create_fake_swift_products(
        self,
        *,
        app_exit_code: int = 0,
        include_frameworks: bool = True,
        include_bundles: bool = True,
    ) -> None:
        # Fake MumboApp executable records env/argv and writes a valid PNG.
        mumbo_app = self.bin_dir / "MumboApp"
        _write_executable(
            mumbo_app,
            textwrap.dedent(
                f"""\
                #!{sys.executable}
                import json, os, pathlib, sys
                log_path = os.environ.get("MOCK_LOG_FILE")
                if log_path:
                    with open(log_path, "a", encoding="utf-8") as f:
                        f.write(json.dumps({{
                            "tool": "MumboApp",
                            "argv0": sys.argv[0],
                            "args": sys.argv[1:],
                            "env_capture": os.environ.get("MUMBO_UI_REFERENCE_CAPTURE"),
                            "env_mcp_disabled": os.environ.get("MUMBO_APPLE_MCP_DISABLED"),
                        }}) + "\\n")
                out_path = None
                for i, arg in enumerate(sys.argv[1:]):
                    if arg == "--ui-reference-out" and i + 2 <= len(sys.argv[1:]):
                        out_path = sys.argv[i + 2]
                code = int(os.environ.get("MOCK_APP_EXIT_CODE", "{app_exit_code}"))
                if code == 0 and out_path:
                    pathlib.Path(out_path).write_bytes({VALID_PNG_HEADER!r})
                provenance_override = os.environ.get("MOCK_PROVENANCE_JSON")
                if provenance_override is not None:
                    if provenance_override:
                        sys.stdout.write(provenance_override + "\\n")
                        sys.stdout.flush()
                elif code == 0:
                    sys.stdout.write(json.dumps({{
                        "scenario": "welcome",
                        "scheme": "light",
                        "windowNumber": 1234,
                        "appIsActive": True,
                        "windowIsKey": True,
                        "bytes": {len(VALID_PNG_HEADER)},
                    }}) + "\\n")
                    sys.stdout.flush()
                hang_seconds = float(os.environ.get("MOCK_HANG_SECONDS", "0"))
                if hang_seconds > 0:
                    import subprocess, time
                    child_pid_file = os.environ.get("MOCK_CHILD_PID_FILE")
                    child = subprocess.Popen([sys.executable, "-c", f"import time; time.sleep({{hang_seconds}})"])
                    if child_pid_file:
                        pathlib.Path(child_pid_file).write_text(str(child.pid), encoding="utf-8")
                    time.sleep(hang_seconds)
                sys.exit(code)
                """
            ),
        )

        if include_frameworks:
            fw = self.bin_dir / "LiveKitClient.framework"
            fw_bin = fw / "Versions" / "A" / "LiveKitClient"
            fw_bin.parent.mkdir(parents=True)
            fw_bin.write_text("MACHO_STUB", encoding="utf-8")
            (fw / "Info.plist").write_text("<plist/>", encoding="utf-8")

        if include_bundles:
            # Info.plist-backed bundle (should be signed).
            plist_bundle = self.bin_dir / "Backed.bundle"
            (plist_bundle / "Contents").mkdir(parents=True)
            (plist_bundle / "Contents" / "Info.plist").write_text(
                "<plist/>", encoding="utf-8"
            )
            (plist_bundle / "Contents" / "asset.txt").write_text("data", encoding="utf-8")

            # Flat SwiftPM resource bundle (copied + writable, not signed).
            flat_bundle = self.bin_dir / "Mumbo_MumboUI.bundle"
            flat_bundle.mkdir(parents=True)
            asset = flat_bundle / "colors.json"
            asset.write_text("{}", encoding="utf-8")
            # Remove owner write bit to verify chmod -R u+w.
            asset.chmod(stat.S_IRUSR)

    def _install_mock_tools(
        self,
        *,
        host_macos: str = "27.3.1",
        sdk_version: str = "27.3",
        sdk_build: str = "26C57",
        initial_minos: str = "14.0",
        initial_sdk: str = "14.0",
        has_rpath: bool = False,
        vtool_noop: bool = False,
        omit_vtool: bool = False,
    ) -> None:
        self.sdk_state_file.write_text(
            json.dumps(
                {
                    "minos": initial_minos,
                    "sdk": initial_sdk,
                    "has_rpath": has_rpath,
                }
            ),
            encoding="utf-8",
        )

        # Wrapper python3 intercepts only the CGSession check and delegates all else.
        _write_executable(
            self.mock_bin / "python3",
            textwrap.dedent(
                f"""\
                #!/usr/bin/env bash
                if [[ "$#" -ge 2 && "$1" == "-c" && "$2" == *"CGSessionCopyCurrentDictionary"* ]]; then
                  exit 0
                fi
                exec "{sys.executable}" "$@"
                """
            ),
        )

        _write_executable(
            self.mock_bin / "uname",
            "#!/usr/bin/env bash\necho Darwin\n",
        )

        _write_executable(
            self.mock_bin / "launchctl",
            "#!/usr/bin/env bash\nif [[ \"${1:-}\" == \"managername\" ]]; then echo Aqua; exit 0; fi\nexit 0\n",
        )

        _write_executable(
            self.mock_bin / "sw_vers",
            textwrap.dedent(
                f"""\
                #!/usr/bin/env bash
                if [[ "${{1:-}}" == "-productVersion" ]]; then
                  echo "{host_macos}"
                  exit 0
                fi
                exit 0
                """
            ),
        )

        _write_executable(
            self.mock_bin / "swift",
            textwrap.dedent(
                f"""\
                #!/usr/bin/env bash
                for arg in "$@"; do
                  if [[ "$arg" == "--show-bin-path" ]]; then
                    echo "{self.bin_dir}"
                    exit 0
                  fi
                done
                exit 0
                """
            ),
        )

        _write_executable(
            self.mock_bin / "xcrun",
            textwrap.dedent(
                f"""\
                #!/usr/bin/env bash
                for arg in "$@"; do
                  if [[ "$arg" == "--show-sdk-version" ]]; then
                    echo "{sdk_version}"
                    exit 0
                  fi
                  if [[ "$arg" == "--show-sdk-build-version" ]]; then
                    echo "{sdk_build}"
                    exit 0
                  fi
                done
                exit 0
                """
            ),
        )

        _write_executable(
            self.mock_bin / "ditto",
            textwrap.dedent(
                f"""\
                #!{sys.executable}
                import json, os, shutil, sys
                src, dst = sys.argv[1], sys.argv[2]
                if os.path.exists(dst):
                    shutil.rmtree(dst)
                shutil.copytree(src, dst, symlinks=True)
                with open(os.environ["MOCK_LOG_FILE"], "a", encoding="utf-8") as f:
                    f.write(json.dumps({{"tool": "ditto", "args": [src, dst]}}) + "\\n")
                """
            ),
        )

        _write_executable(
            self.mock_bin / "otool",
            textwrap.dedent(
                f"""\
                #!{sys.executable}
                import json, os, sys
                state = json.loads(open(os.environ["MOCK_STATE_FILE"], encoding="utf-8").read())
                with open(os.environ["MOCK_LOG_FILE"], "a", encoding="utf-8") as f:
                    f.write(json.dumps({{"tool": "otool", "args": sys.argv[1:]}}) + "\\n")
                if state.get("has_rpath"):
                    print("Load command 12")
                    print("          cmd LC_RPATH")
                    print("      cmdsize 48")
                    print("         path @executable_path/../Frameworks (offset 12)")
                """
            ),
        )

        _write_executable(
            self.mock_bin / "install_name_tool",
            textwrap.dedent(
                f"""\
                #!{sys.executable}
                import json, os, sys
                state_path = os.environ["MOCK_STATE_FILE"]
                state = json.loads(open(state_path, encoding="utf-8").read())
                if len(sys.argv) >= 3 and sys.argv[1] == "-add_rpath":
                    if sys.argv[2] == "@executable_path/../Frameworks":
                        state["has_rpath"] = True
                        open(state_path, "w", encoding="utf-8").write(json.dumps(state))
                with open(os.environ["MOCK_LOG_FILE"], "a", encoding="utf-8") as f:
                    f.write(json.dumps({{"tool": "install_name_tool", "args": sys.argv[1:]}}) + "\\n")
                """
            ),
        )

        _write_executable(
            self.mock_bin / "file",
            textwrap.dedent(
                f"""\
                #!{sys.executable}
                import os, sys
                target = sys.argv[-1]
                if os.path.isfile(target) and open(target, "rb").read(10) == b"MACHO_STUB":
                    print("Mach-O 64-bit dynamically linked shared library arm64")
                else:
                    print("ASCII text")
                """
            ),
        )

        _write_executable(
            self.mock_bin / "codesign",
            textwrap.dedent(
                f"""\
                #!{sys.executable}
                import json, os, sys
                with open(os.environ["MOCK_LOG_FILE"], "a", encoding="utf-8") as f:
                    f.write(json.dumps({{"tool": "codesign", "args": sys.argv[1:]}}) + "\\n")
                """
            ),
        )

        vtool_path = self.mock_bin / "vtool"
        if omit_vtool:
            if vtool_path.exists():
                vtool_path.unlink()
        else:
            _write_executable(
                vtool_path,
                textwrap.dedent(
                    f"""\
                    #!{sys.executable}
                    import json, os, sys
                    state_path = os.environ["MOCK_STATE_FILE"]
                    state = json.loads(open(state_path, encoding="utf-8").read())
                    args = sys.argv[1:]
                    with open(os.environ["MOCK_LOG_FILE"], "a", encoding="utf-8") as f:
                        f.write(json.dumps({{"tool": "vtool", "args": args}}) + "\\n")
                    if args and args[0] == "-show-build":
                        print("Load command 9")
                        print("      cmd LC_BUILD_VERSION")
                        print(" platform MACOS")
                        print(f"    minos {{state['minos']}}")
                        print(f"      sdk {{state['sdk']}}")
                        sys.exit(0)
                    if args and args[0] == "-set-build-version":
                        if not {vtool_noop!r}:
                            state["minos"] = args[2]
                            state["sdk"] = args[3]
                            open(state_path, "w", encoding="utf-8").write(json.dumps(state))
                        sys.exit(0)
                    sys.exit(1)
                    """
                ),
            )

    def _run_capture(
        self,
        args: list[str],
        *,
        script: Path | None = None,
        extra_env: dict[str, str] | None = None,
        omit_vtool_from_system: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        target_script = script or SCRIPT_PATH
        env = os.environ.copy()
        path_value = str(self.mock_bin)
        if not omit_vtool_from_system:
            path_value = f"{self.mock_bin}:{env.get('PATH', '')}"
        else:
            # Build a minimal PATH directory without vtool (on macOS vtool lives in /usr/bin).
            no_vtool_bin = self.root / "no-vtool-bin"
            no_vtool_bin.mkdir(exist_ok=True)
            for cmd in (
                "awk",
                "basename",
                "bash",
                "cat",
                "chmod",
                "cp",
                "dirname",
                "env",
                "find",
                "grep",
                "mkdir",
                "mktemp",
                "rm",
                "sh",
                "sort",
            ):
                resolved = shutil.which(cmd)
                if resolved:
                    link = no_vtool_bin / cmd
                    if not link.exists():
                        link.symlink_to(resolved)
            path_value = f"{self.mock_bin}:{no_vtool_bin}"
        env["PATH"] = path_value
        env["MOCK_LOG_FILE"] = str(self.log_file)
        env["MOCK_STATE_FILE"] = str(self.sdk_state_file)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(target_script), *args],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )

    def _read_calls(self) -> list[dict[str, object]]:
        if not self.log_file.exists():
            return []
        return [
            json.loads(line)
            for line in self.log_file.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]

    def test_script_executable_and_valid_bash_syntax(self) -> None:
        self.assertTrue(os.access(SCRIPT_PATH, os.X_OK), "capture script must be executable")
        res = subprocess.run(["bash", "-n", str(SCRIPT_PATH)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, msg=res.stderr)

    def test_stages_app_normalizes_sdk_signs_inside_out_and_forwards_args(self) -> None:
        self._install_mock_tools(
            host_macos="27.3.1",
            sdk_version="27.3",
            sdk_build="26C57",
            initial_minos="14.0",
            initial_sdk="14.0",
            has_rpath=False,
        )
        res = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "light",
                "--backdrop",
                "gradient",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ]
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)

        staged_app = self.bin_dir / "MumboUIReferenceCapture.app"
        staged_bin = staged_app / "Contents" / "MacOS" / "MumboApp"
        self.assertTrue(staged_bin.is_file())
        self.assertTrue(os.access(staged_bin, os.X_OK))
        self.assertTrue((staged_app / "Contents" / "Frameworks" / "LiveKitClient.framework").is_dir())
        self.assertTrue((staged_app / "Contents" / "Resources" / "Backed.bundle").is_dir())
        flat_asset = staged_app / "Contents" / "Resources" / "Mumbo_MumboUI.bundle" / "colors.json"
        self.assertTrue(flat_asset.is_file())
        self.assertTrue(bool(flat_asset.stat().st_mode & stat.S_IWUSR))

        # Info.plist verification via plistlib.
        with open(staged_app / "Contents" / "Info.plist", "rb") as f:
            plist = plistlib.load(f)
        self.assertEqual(plist["CFBundleDevelopmentRegion"], "en")
        self.assertEqual(plist["CFBundleExecutable"], "MumboApp")
        self.assertEqual(plist["CFBundleIdentifier"], "com.mumbo.apple.ui-reference")
        self.assertEqual(plist["CFBundleInfoDictionaryVersion"], "6.0")
        self.assertEqual(plist["CFBundleName"], "MumboUIReferenceCapture")
        self.assertEqual(plist["CFBundlePackageType"], "APPL")
        self.assertEqual(plist["CFBundleShortVersionString"], "0.0.0-ui-reference")
        self.assertEqual(plist["CFBundleVersion"], "1")
        self.assertEqual(plist["LSMinimumSystemVersion"], "14.0")
        self.assertIs(plist["NSHighResolutionCapable"], True)
        self.assertEqual(plist["DTPlatformName"], "macosx")
        self.assertEqual(plist["DTPlatformVersion"], "27.3")
        self.assertEqual(plist["DTSDKName"], "macosx27.3")
        self.assertEqual(plist["DTSDKBuild"], "26C57")

        calls = self._read_calls()

        # rpath injected when missing.
        rpath_calls = [c for c in calls if c["tool"] == "install_name_tool"]
        self.assertEqual(len(rpath_calls), 1)
        self.assertEqual(
            rpath_calls[0]["args"],
            ["-add_rpath", "@executable_path/../Frameworks", str(staged_bin)],
        )

        # vtool normalized 14.0 -> 27.3 preserving minos 14.0.
        vtool_set_calls = [
            c for c in calls if c["tool"] == "vtool" and c["args"][0] == "-set-build-version"
        ]
        self.assertEqual(len(vtool_set_calls), 1)
        self.assertEqual(
            vtool_set_calls[0]["args"],
            [
                "-set-build-version",
                "macos",
                "14.0",
                "27.3",
                "-replace",
                "-output",
                str(staged_bin),
                str(staged_bin),
            ],
        )

        # Inside-out ad-hoc codesign ordering: nested Mach-O -> .framework -> backed .bundle -> main bin -> .app.
        sign_targets = [
            c["args"][-1]
            for c in calls
            if c["tool"] == "codesign" and c["args"][:3] == ["--force", "--sign", "-"]
        ]
        expected_order = [
            str(staged_app / "Contents" / "Frameworks" / "LiveKitClient.framework" / "Versions" / "A" / "LiveKitClient"),
            str(staged_app / "Contents" / "Frameworks" / "LiveKitClient.framework"),
            str(staged_app / "Contents" / "Resources" / "Backed.bundle"),
            str(staged_bin),
            str(staged_app),
        ]
        self.assertEqual(sign_targets, expected_order)

        # Provenance printed to stderr before launch.
        self.assertIn("host_macos=27.3.1", res.stderr)
        self.assertIn("linked_sdk=27.3", res.stderr)
        self.assertIn("sdk_build=26C57", res.stderr)
        self.assertIn(f"bundle_path={staged_app}", res.stderr)

        # Launched staged binary with exact env and args.
        app_calls = [c for c in calls if c["tool"] == "MumboApp"]
        self.assertEqual(len(app_calls), 1)
        self.assertEqual(app_calls[0]["argv0"], str(staged_bin))
        self.assertEqual(app_calls[0]["env_capture"], "1")
        self.assertEqual(app_calls[0]["env_mcp_disabled"], "1")
        self.assertEqual(
            app_calls[0]["args"],
            [
                "-ApplePersistenceIgnoreState",
                "YES",
                "--ui-reference-scenario",
                "welcome",
                "--ui-reference-scheme",
                "light",
                "--ui-reference-out",
                str(self.out_dir / "welcome-light.png"),
                "--ui-reference-backdrop",
                "gradient",
            ],
        )
        self.assertTrue((self.out_dir / "welcome-light.png").is_file())
        provenance = json.loads(res.stdout.strip().splitlines()[-1])
        self.assertIs(provenance["appIsActive"], True)
        self.assertIs(provenance["windowIsKey"], True)
        self.assertGreater(provenance["windowNumber"], 0)

    def test_skips_vtool_and_rpath_when_already_current(self) -> None:
        self._install_mock_tools(
            host_macos="27.3.1",
            sdk_version="27.3",
            sdk_build="26C57",
            initial_minos="15.0",
            initial_sdk="27.3",
            has_rpath=True,
        )
        res = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "dark",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ]
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        calls = self._read_calls()
        self.assertEqual([c for c in calls if c["tool"] == "install_name_tool"], [])
        self.assertEqual(
            [c for c in calls if c["tool"] == "vtool" and c["args"][0] == "-set-build-version"],
            [],
        )
        self.assertIn("linked_sdk=27.3", res.stderr)

    def test_forwards_nonzero_exit_code_from_staged_app(self) -> None:
        self._install_mock_tools(
            host_macos="27.3.1",
            sdk_version="27.3",
            sdk_build="26C57",
            initial_minos="14.0",
            initial_sdk="27.3",
            has_rpath=True,
        )
        res = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "light",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ],
            extra_env={"MOCK_APP_EXIT_CODE": "42"},
        )
        self.assertEqual(res.returncode, 42, msg=res.stderr)

    def test_fail_closed_on_macos_26_plus_when_linked_sdk_below_26(self) -> None:
        self._install_mock_tools(
            host_macos="26.1",
            sdk_version="26.1",
            sdk_build="25B10",
            initial_minos="14.0",
            initial_sdk="14.0",
            vtool_noop=True,
        )
        res = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "light",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ]
        )
        self.assertEqual(res.returncode, 1)
        self.assertIn("LC_BUILD_VERSION.sdk", res.stderr)
        self.assertEqual([c for c in self._read_calls() if c["tool"] == "MumboApp"], [])

    def test_fail_closed_on_macos_26_plus_when_sdk_version_empty(self) -> None:
        self._install_mock_tools(
            host_macos="27.3.1",
            sdk_version="",
            sdk_build="",
            initial_minos="14.0",
            initial_sdk="14.0",
        )
        res = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "light",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ]
        )
        self.assertEqual(res.returncode, 1)
        self.assertIn("MACOS_SDK_VERSION", res.stderr)
        self.assertEqual([c for c in self._read_calls() if c["tool"] == "MumboApp"], [])

    def test_fail_closed_on_macos_26_plus_when_vtool_missing(self) -> None:
        self._install_mock_tools(
            host_macos="27.3.1",
            sdk_version="27.3",
            sdk_build="26C57",
            omit_vtool=True,
        )
        res = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "light",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ],
            omit_vtool_from_system=True,
        )
        self.assertEqual(res.returncode, 1)
        self.assertIn("vtool", res.stderr)
        self.assertEqual([c for c in self._read_calls() if c["tool"] == "MumboApp"], [])

    def test_fail_closed_on_macos_26_plus_when_dtsdkname_mismatches(self) -> None:
        self._install_mock_tools(
            host_macos="27.3.1",
            sdk_version="27.3",
            sdk_build="26C57",
            initial_minos="14.0",
            initial_sdk="27.3",
        )
        mutated = self.root / "capture-mutated.sh"
        src = SCRIPT_PATH.read_text(encoding="utf-8")
        needle = "<string>macosx${MACOS_SDK_VERSION}</string>"
        self.assertIn(needle, src)
        mutated.write_text(src.replace(needle, "<string>macosx14.0</string>", 1), encoding="utf-8")
        mutated.chmod(mutated.stat().st_mode | stat.S_IXUSR)

        res = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "light",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ],
            script=mutated,
        )
        self.assertEqual(res.returncode, 1)
        self.assertIn("DTSDKName", res.stderr)
        self.assertEqual([c for c in self._read_calls() if c["tool"] == "MumboApp"], [])

    def test_allows_lower_sdk_on_host_macos_below_26(self) -> None:
        self._install_mock_tools(
            host_macos="15.7",
            sdk_version="15.5",
            sdk_build="24F74",
            initial_minos="14.0",
            initial_sdk="15.5",
            has_rpath=True,
        )
        res = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "light",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ]
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        self.assertIn("host_macos=15.7", res.stderr)
        self.assertIn("linked_sdk=15.5", res.stderr)

    def test_timeout_watchdog_kills_hung_stub_process_group_and_exits_nonzero(self) -> None:
        self._install_mock_tools(
            host_macos="27.3.1",
            sdk_version="27.3",
            sdk_build="26C57",
            initial_minos="14.0",
            initial_sdk="27.3",
            has_rpath=True,
        )
        child_pid_file = self.root / "hung-child.pid"
        res = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "dark",
                "--timeout",
                "1",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ],
            extra_env={
                "MOCK_HANG_SECONDS": "30",
                "MOCK_CHILD_PID_FILE": str(child_pid_file),
                "MOCK_PROVENANCE_JSON": "",
            },
        )
        self.assertEqual(res.returncode, 124, msg=res.stderr)
        self.assertIn("watchdog timed out", res.stderr)
        self.assertFalse((self.out_dir / "welcome-dark.png").exists())
        if child_pid_file.exists():
            child_pid = int(child_pid_file.read_text(encoding="utf-8").strip())
            with self.assertRaises(ProcessLookupError):
                os.kill(child_pid, 0)

    def test_timeout_env_var_and_invalid_timeout_rejected(self) -> None:
        self._install_mock_tools(
            host_macos="27.3.1",
            sdk_version="27.3",
            sdk_build="26C57",
            initial_minos="14.0",
            initial_sdk="27.3",
            has_rpath=True,
        )
        res_env = self._run_capture(
            [
                "--scenario",
                "welcome",
                "--scheme",
                "light",
                "--no-build",
                "--out-dir",
                str(self.out_dir),
            ],
            extra_env={
                "MUMBO_CAPTURE_TIMEOUT_SECONDS": "1",
                "MOCK_HANG_SECONDS": "30",
                "MOCK_PROVENANCE_JSON": "",
            },
        )
        self.assertEqual(res_env.returncode, 124, msg=res_env.stderr)

        for bad in ("0", "-5", "abc"):
            res_bad = self._run_capture(
                [
                    "--scenario",
                    "welcome",
                    "--scheme",
                    "light",
                    "--timeout",
                    bad,
                    "--no-build",
                    "--out-dir",
                    str(self.out_dir),
                ]
            )
            self.assertEqual(res_bad.returncode, 2, msg=f"timeout={bad}: {res_bad.stderr}")

    def test_provenance_validation_rejects_unfocused_or_invalid_and_removes_png(self) -> None:
        self._install_mock_tools(
            host_macos="27.3.1",
            sdk_version="27.3",
            sdk_build="26C57",
            initial_minos="14.0",
            initial_sdk="27.3",
            has_rpath=True,
        )
        cases = [
            ("app_inactive", json.dumps({"appIsActive": False, "windowIsKey": True, "windowNumber": 100})),
            ("window_not_key", json.dumps({"appIsActive": True, "windowIsKey": False, "windowNumber": 100})),
            ("both_false", json.dumps({"appIsActive": False, "windowIsKey": False, "windowNumber": 100})),
            ("window_zero", json.dumps({"appIsActive": True, "windowIsKey": True, "windowNumber": 0})),
            ("bool_string", json.dumps({"appIsActive": "true", "windowIsKey": True, "windowNumber": 100})),
            ("window_bool", json.dumps({"appIsActive": True, "windowIsKey": True, "windowNumber": True})),
            ("missing_json", ""),
            ("malformed_json", "{not-json"),
        ]
        for label, payload in cases:
            with self.subTest(label=label):
                out_file = self.out_dir / "welcome-light.png"
                if out_file.exists():
                    out_file.unlink()
                res = self._run_capture(
                    [
                        "--scenario",
                        "welcome",
                        "--scheme",
                        "light",
                        "--no-build",
                        "--out-dir",
                        str(self.out_dir),
                    ],
                    extra_env={"MOCK_PROVENANCE_JSON": payload},
                )
                self.assertEqual(res.returncode, 1, msg=f"{label}: stdout={res.stdout} stderr={res.stderr}")
                self.assertFalse(out_file.exists(), msg=f"{label}: invalid PNG must be deleted")


if __name__ == "__main__":
    unittest.main()
