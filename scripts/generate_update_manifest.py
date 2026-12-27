#!/usr/bin/env python3
"""Generate and validate Mumbo update-manifest.json (schema v1, ADR 0007).

Zero-new-dependency Python 3 stdlib CLI used by release and rolling-preview
workflows as well as local/CI contract verification.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import sys
from typing import Any, Optional
from urllib.parse import urlsplit

SCHEMA_VERSION = 1
MAX_ARTIFACTS = 32
MAX_MIRROR_URLS = 16
MAX_ARTIFACT_SIZE_BYTES = 1_073_741_824  # 1 GiB
MAX_RELEASE_NOTES_LEN = 16_384
MAX_MIN_OS_VERSION_LEN = 32

CHANNELS = ("stable", "preview")
PLATFORMS = ("macos", "ios", "windows", "linux", "android", "web")
ARCHES = ("universal", "arm64", "x64", "noarch")
FORMATS = (
    "dmg",
    "zip",
    "tar_gz",
    "apk",
    "app_store_link",
    "release_link",
    "web_bundle",
)
INSTALL_MODES = (
    "in_app_replace",
    "apk_package_installer",
    "external_release_link",
    "web_reload",
)

ROOT_REQUIRED_KEYS = frozenset(
    {"schema_version", "channel", "version", "tag", "generated_at", "artifacts"}
)
ROOT_ALLOWED_KEYS = ROOT_REQUIRED_KEYS | frozenset(
    {"min_supported_version", "release_notes_url", "release_notes_markdown"}
)

ARTIFACT_REQUIRED_KEYS = frozenset(
    {"platform", "arch", "format", "install_mode", "url"}
)
ARTIFACT_DOWNLOAD_REQUIRED_KEYS = frozenset({"filename", "sha256", "size_bytes"})
ARTIFACT_ALLOWED_KEYS = (
    ARTIFACT_REQUIRED_KEYS
    | ARTIFACT_DOWNLOAD_REQUIRED_KEYS
    | frozenset({"mirror_urls", "min_os_version"})
)

SEMVER_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)
RELEASE_TAG_RE = re.compile(r"^[^\s\x00-\x1f\x7f]+$")
HTTPS_URL_RE = re.compile(
    r"^https://[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
    r"(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*"
    r"(?::[0-9]{1,5})?(?:[/?#][^\s]*)?$"
)
FILENAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
RFC3339_RE = re.compile(
    r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$"
)
SHA256SUMS_LINE_RE = re.compile(r"^([0-9a-f]{64})\s+\*?(.+)$")

_ARCH_PATTERN = r"(universal|arm64|x64|x86_64)"
_ARTIFACT_PATTERNS: tuple[tuple[re.Pattern[str], str, str, str], ...] = (
    # macOS DMG: Mumbo-0.2.0-macos-universal.dmg or mumbo-macos-arm64.dmg
    (
        re.compile(
            rf"^(?:Mumbo|mumbo)(?:-[A-Za-z0-9._+-]+)?-macos-{_ARCH_PATTERN}\.dmg$"
        ),
        "macos",
        "dmg",
        "in_app_replace",
    ),
    # macOS ZIP: mumbo-macos-arm64.zip
    (
        re.compile(
            rf"^(?:Mumbo|mumbo)(?:-[A-Za-z0-9._+-]+)?-macos-{_ARCH_PATTERN}\.zip$"
        ),
        "macos",
        "zip",
        "in_app_replace",
    ),
    # Windows ZIP: mumbo-windows-x64.zip
    (
        re.compile(
            rf"^(?:Mumbo|mumbo)(?:-[A-Za-z0-9._+-]+)?-windows-{_ARCH_PATTERN}\.zip$"
        ),
        "windows",
        "zip",
        "in_app_replace",
    ),
    # Linux tarball: mumbo-linux-x64.tar.gz
    (
        re.compile(
            rf"^(?:Mumbo|mumbo)(?:-[A-Za-z0-9._+-]+)?-linux-{_ARCH_PATTERN}\.tar\.gz$"
        ),
        "linux",
        "tar_gz",
        "in_app_replace",
    ),
    # Android APK: mumbo-android-arm64.apk or mumbo-0.2.0-android-arm64-v8a.apk
    (
        re.compile(
            r"^(?:Mumbo|mumbo)(?:-[A-Za-z0-9._+-]+)?-android-"
            r"(universal|arm64|arm64-v8a|x64|x86_64)\.apk$"
        ),
        "android",
        "apk",
        "apk_package_installer",
    ),
    # Web bundle: mumbo-web.tar.gz / mumbo-web-noarch.zip
    (
        re.compile(
            r"^(?:Mumbo|mumbo)(?:-[A-Za-z0-9._+-]+)?-web(?:-(noarch))?\.(?:tar\.gz|zip)$"
        ),
        "web",
        "web_bundle",
        "web_reload",
    ),
)

_SKIP_PREFIXES = (
    "mumbo-server-",
    "mumbo-core-",
    "mumbo-apple-mcp-",
    "SHA256SUMS",
)
_SKIP_FILENAMES = frozenset({"update-manifest.json"})
_SKIP_SUFFIXES = (".md", ".txt")


class ManifestError(ValueError):
    """Raised when manifest inputs or output violate the v1 contract."""


def _is_strict_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _has_control_chars(value: str) -> bool:
    return any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in value)


def _validate_https_url(value: Any, path: str, *, allow_query_or_fragment: bool = True) -> list[str]:
    if not isinstance(value, str):
        return [f"{path}: must be a string"]
    if len(value) < 10 or len(value) > 2048:
        return [f"{path}: length must be within 10..2048 characters"]
    if _has_control_chars(value):
        return [f"{path}: must not contain control characters"]
    if "@" in urlsplit(value).netloc:
        return [f"{path}: embedded URL userinfo is forbidden"]
    if not HTTPS_URL_RE.fullmatch(value):
        return [f"{path}: must be an absolute https:// URL without embedded userinfo or whitespace"]
    try:
        parsed = urlsplit(value)
        port = parsed.port
    except ValueError as exc:
        return [f"{path}: invalid URL ({exc})"]
    if parsed.scheme != "https":
        return [f"{path}: scheme must be https"]
    if parsed.username is not None or parsed.password is not None:
        return [f"{path}: embedded URL userinfo is forbidden"]
    if not parsed.hostname:
        return [f"{path}: missing hostname"]
    if port is not None and not (1 <= port <= 65535):
        return [f"{path}: port out of range (1..65535)"]
    if not allow_query_or_fragment and (parsed.query or parsed.fragment):
        return [f"{path}: base URL must not contain query or fragment components"]
    return []


def _validate_semver(value: Any, path: str) -> list[str]:
    if not isinstance(value, str):
        return [f"{path}: must be a string"]
    if len(value) < 5 or len(value) > 64 or not SEMVER_RE.fullmatch(value):
        return [f"{path}: must be valid SemVer 2.0.0 without leading 'v' (got {value!r})"]
    return []


def _validate_rfc3339(value: Any, path: str) -> list[str]:
    if not isinstance(value, str) or not RFC3339_RE.fullmatch(value):
        return [f"{path}: must be an RFC 3339 date-time string (got {value!r})"]
    normalized = value
    if normalized.endswith("Z"):
        normalized = normalized[:-1] + "+00:00"
    if "." in normalized:
        head, tail = normalized.split(".", 1)
        # Split timezone offset (+HH:MM or -HH:MM)
        sep_idx = max(tail.rfind("+"), tail.rfind("-"))
        if sep_idx != -1:
            frac = tail[:sep_idx][:6]
            tz = tail[sep_idx:]
            normalized = f"{head}.{frac}{tz}"
    try:
        parsed = datetime.fromisoformat(normalized)
    except ValueError as exc:
        return [f"{path}: invalid RFC 3339 date-time ({exc})"]
    if parsed.tzinfo is None:
        return [f"{path}: timezone offset is required"]
    return []


def _validate_filename(value: Any, path: str) -> list[str]:
    if not isinstance(value, str):
        return [f"{path}: must be a string"]
    if len(value) < 1 or len(value) > 128:
        return [f"{path}: length must be within 1..128 characters"]
    if ".." in value or "/" in value or "\\" in value:
        return [f"{path}: path traversal or directory separators are forbidden (got {value!r})"]
    if not FILENAME_RE.fullmatch(value):
        return [f"{path}: invalid artifact filename (got {value!r})"]
    return []


def validate_manifest(data: Any) -> list[str]:
    """Validate a decoded manifest object against protocol/update-manifest.schema.json."""
    errors: list[str] = []
    if not isinstance(data, dict):
        return ["/: manifest root must be a JSON object"]

    extra_root = sorted(set(data.keys()) - ROOT_ALLOWED_KEYS)
    if extra_root:
        errors.append(f"/: unexpected properties: {', '.join(extra_root)}")

    for key in sorted(ROOT_REQUIRED_KEYS):
        if key not in data:
            errors.append(f"/{key}: required property missing")

    if "schema_version" in data:
        sv = data["schema_version"]
        if not _is_strict_int(sv) or sv != SCHEMA_VERSION:
            errors.append(f"/schema_version: must be integer {SCHEMA_VERSION}")

    if "channel" in data and data["channel"] not in CHANNELS:
        errors.append(f"/channel: must be one of {CHANNELS} (got {data['channel']!r})")

    if "version" in data:
        errors.extend(_validate_semver(data["version"], "/version"))

    if "tag" in data:
        tag = data["tag"]
        if not isinstance(tag, str) or not (1 <= len(tag) <= 64) or not RELEASE_TAG_RE.fullmatch(tag):
            errors.append(f"/tag: must be 1..64 chars with no whitespace/control chars (got {tag!r})")

    if "generated_at" in data:
        errors.extend(_validate_rfc3339(data["generated_at"], "/generated_at"))

    if "min_supported_version" in data:
        errors.extend(_validate_semver(data["min_supported_version"], "/min_supported_version"))

    if "release_notes_url" in data:
        errors.extend(_validate_https_url(data["release_notes_url"], "/release_notes_url"))

    if "release_notes_markdown" in data:
        notes = data["release_notes_markdown"]
        if not isinstance(notes, str):
            errors.append("/release_notes_markdown: must be a string")
        elif len(notes) > MAX_RELEASE_NOTES_LEN:
            errors.append(
                f"/release_notes_markdown: length {len(notes)} exceeds max {MAX_RELEASE_NOTES_LEN}"
            )

    if "artifacts" in data:
        artifacts = data["artifacts"]
        if not isinstance(artifacts, list):
            errors.append("/artifacts: must be an array")
        elif len(artifacts) < 1 or len(artifacts) > MAX_ARTIFACTS:
            errors.append(f"/artifacts: must contain 1..{MAX_ARTIFACTS} entries (got {len(artifacts)})")
        else:
            seen_tuples: set[tuple[str, str, str]] = set()
            for idx, entry in enumerate(artifacts):
                epath = f"/artifacts/{idx}"
                if not isinstance(entry, dict):
                    errors.append(f"{epath}: must be a JSON object")
                    continue

                extra_keys = sorted(set(entry.keys()) - ARTIFACT_ALLOWED_KEYS)
                if extra_keys:
                    errors.append(f"{epath}: unexpected properties: {', '.join(extra_keys)}")

                for key in sorted(ARTIFACT_REQUIRED_KEYS):
                    if key not in entry:
                        errors.append(f"{epath}/{key}: required property missing")

                platform = entry.get("platform")
                arch = entry.get("arch")
                fmt = entry.get("format")
                install_mode = entry.get("install_mode")

                if "platform" in entry and platform not in PLATFORMS:
                    errors.append(f"{epath}/platform: must be one of {PLATFORMS} (got {platform!r})")
                if "arch" in entry and arch not in ARCHES:
                    errors.append(f"{epath}/arch: must be one of {ARCHES} (got {arch!r})")
                if "format" in entry and fmt not in FORMATS:
                    errors.append(f"{epath}/format: must be one of {FORMATS} (got {fmt!r})")
                if "install_mode" in entry and install_mode not in INSTALL_MODES:
                    errors.append(
                        f"{epath}/install_mode: must be one of {INSTALL_MODES} (got {install_mode!r})"
                    )

                if "url" in entry:
                    errors.extend(_validate_https_url(entry["url"], f"{epath}/url"))

                if "mirror_urls" in entry:
                    mirrors = entry["mirror_urls"]
                    if not isinstance(mirrors, list):
                        errors.append(f"{epath}/mirror_urls: must be an array")
                    else:
                        if len(mirrors) > MAX_MIRROR_URLS:
                            errors.append(
                                f"{epath}/mirror_urls: exceeds max {MAX_MIRROR_URLS} items"
                            )
                        seen_mirrors: set[str] = set()
                        for midx, murl in enumerate(mirrors):
                            mpath = f"{epath}/mirror_urls/{midx}"
                            errors.extend(_validate_https_url(murl, mpath))
                            if isinstance(murl, str):
                                if murl in seen_mirrors:
                                    errors.append(f"{epath}/mirror_urls: duplicate URL {murl!r}")
                                seen_mirrors.add(murl)

                if "min_os_version" in entry:
                    min_os = entry["min_os_version"]
                    if not isinstance(min_os, str) or not (1 <= len(min_os) <= MAX_MIN_OS_VERSION_LEN):
                        errors.append(
                            f"{epath}/min_os_version: must be a string of length 1..{MAX_MIN_OS_VERSION_LEN}"
                        )

                if install_mode == "external_release_link":
                    for forbidden in sorted(ARTIFACT_DOWNLOAD_REQUIRED_KEYS):
                        if forbidden in entry:
                            errors.append(
                                f"{epath}/{forbidden}: must be omitted for install_mode 'external_release_link'"
                            )
                elif install_mode in INSTALL_MODES:
                    for required in sorted(ARTIFACT_DOWNLOAD_REQUIRED_KEYS):
                        if required not in entry:
                            errors.append(
                                f"{epath}/{required}: required for install_mode {install_mode!r}"
                            )
                    if "filename" in entry:
                        errors.extend(_validate_filename(entry["filename"], f"{epath}/filename"))
                    if "sha256" in entry:
                        digest = entry["sha256"]
                        if not isinstance(digest, str) or not SHA256_RE.fullmatch(digest):
                            errors.append(
                                f"{epath}/sha256: must be 64-character lowercase hex (got {digest!r})"
                            )
                    if "size_bytes" in entry:
                        size = entry["size_bytes"]
                        if not _is_strict_int(size) or not (1 <= size <= MAX_ARTIFACT_SIZE_BYTES):
                            errors.append(
                                f"{epath}/size_bytes: must be integer in 1..{MAX_ARTIFACT_SIZE_BYTES} (got {size!r})"
                            )

                if (
                    isinstance(platform, str)
                    and isinstance(arch, str)
                    and isinstance(fmt, str)
                ):
                    key_tuple = (platform, arch, fmt)
                    if key_tuple in seen_tuples:
                        errors.append(
                            f"{epath}: duplicate (platform, arch, format) tuple {key_tuple}"
                        )
                    seen_tuples.add(key_tuple)

    return errors


def _normalize_arch(raw: str) -> str:
    lowered = raw.lower()
    if lowered in ("x86_64", "amd64", "x64"):
        return "x64"
    if lowered in ("arm64-v8a", "aarch64", "arm64"):
        return "arm64"
    if lowered == "noarch":
        return "noarch"
    return "universal"


def classify_artifact(filename: str) -> Optional[tuple[str, str, str, str]]:
    """Return (platform, arch, format, install_mode) for client artifacts, or None to skip."""
    if filename in _SKIP_FILENAMES:
        return None
    if any(filename.startswith(prefix) for prefix in _SKIP_PREFIXES):
        return None
    if any(filename.endswith(suffix) for suffix in _SKIP_SUFFIXES):
        return None

    for pattern, platform, fmt, install_mode in _ARTIFACT_PATTERNS:
        match = pattern.fullmatch(filename)
        if match:
            raw_arch = match.group(1) if match.lastindex else None
            if platform == "web":
                arch = "noarch"
            else:
                arch = _normalize_arch(raw_arch or "universal")
            return (platform, arch, fmt, install_mode)

    if filename.endswith(".apk"):
        lowered = filename.lower()
        if "arm64" in lowered or "aarch64" in lowered:
            arch = "arm64"
        elif "x86_64" in lowered or "x64" in lowered:
            arch = "x64"
        else:
            arch = "universal"
        return ("android", arch, "apk", "apk_package_installer")

    return None


def compute_sha256(path: Path) -> str:
    hasher = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def parse_sha256sums(path: Path) -> dict[str, str]:
    """Parse a standard sha256sum file into {basename: lowercase_hex_digest}."""
    entries: dict[str, str] = {}
    with path.open("r", encoding="utf-8") as fh:
        for line_no, raw in enumerate(fh, start=1):
            line = raw.strip()
            if not line:
                continue
            match = SHA256SUMS_LINE_RE.fullmatch(line)
            if not match:
                raise ManifestError(f"{path}:{line_no}: malformed SHA256SUMS line: {line!r}")
            digest, name = match.group(1), match.group(2).strip()
            if name.startswith("./"):
                name = name[2:]
            if name in entries and entries[name] != digest:
                raise ManifestError(f"{path}:{line_no}: conflicting digests for {name!r}")
            entries[name] = digest
    return entries


def _join_url(base_url: str, filename: str) -> str:
    return f"{base_url.rstrip('/')}/{filename}"


def _utc_now_rfc3339() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def generate_manifest(
    *,
    artifacts_dir: Path,
    channel: str,
    version: str,
    tag: str,
    base_url: str,
    mirror_base_urls: Optional[list[str]] = None,
    sha256sums_path: Optional[Path] = None,
    generated_at: Optional[str] = None,
    min_supported_version: Optional[str] = None,
    release_notes_url: Optional[str] = None,
    release_notes_markdown: Optional[str] = None,
    ios_release_url: Optional[str] = None,
) -> Optional[dict[str, Any]]:
    """Build and validate a manifest dict from artifacts_dir.

    Returns None when no client artifacts (and no --ios-release-url) are found.
    Raises ManifestError on any invalid input, checksum mismatch, or contract violation.
    """
    url_errors = _validate_https_url(base_url, "--base-url", allow_query_or_fragment=False)
    if url_errors:
        raise ManifestError("; ".join(url_errors))

    mirror_bases = list(mirror_base_urls or [])
    seen_mirror_bases: set[str] = set()
    for idx, murl in enumerate(mirror_bases):
        merrs = _validate_https_url(murl, f"--mirror-url[{idx}]", allow_query_or_fragment=False)
        if merrs:
            raise ManifestError("; ".join(merrs))
        norm = murl.rstrip("/")
        if norm in seen_mirror_bases:
            raise ManifestError(f"duplicate --mirror-url: {murl!r}")
        seen_mirror_bases.add(norm)

    if not artifacts_dir.is_dir():
        raise ManifestError(f"artifacts directory does not exist: {artifacts_dir}")

    expected_sums: Optional[dict[str, str]] = None
    if sha256sums_path is not None:
        if not sha256sums_path.is_file():
            raise ManifestError(f"SHA256SUMS file does not exist: {sha256sums_path}")
        expected_sums = parse_sha256sums(sha256sums_path)

    artifacts: list[dict[str, Any]] = []
    for entry in sorted(artifacts_dir.iterdir(), key=lambda p: p.name):
        if not entry.is_file() or entry.is_symlink():
            continue
        classification = classify_artifact(entry.name)
        if classification is None:
            continue

        fname_errors = _validate_filename(entry.name, f"artifact {entry.name!r}")
        if fname_errors:
            raise ManifestError("; ".join(fname_errors))

        platform, arch, fmt, install_mode = classification
        size_bytes = entry.stat().st_size
        if size_bytes < 1 or size_bytes > MAX_ARTIFACT_SIZE_BYTES:
            raise ManifestError(
                f"{entry.name}: size_bytes {size_bytes} out of bounds (1..{MAX_ARTIFACT_SIZE_BYTES})"
            )

        digest = compute_sha256(entry)
        if expected_sums is not None:
            if entry.name not in expected_sums:
                raise ManifestError(f"missing SHA256SUMS entry for {entry.name}")
            if expected_sums[entry.name] != digest:
                raise ManifestError(
                    f"SHA-256 mismatch for {entry.name}: "
                    f"SHA256SUMS={expected_sums[entry.name]} actual={digest}"
                )

        artifact_obj: dict[str, Any] = {
            "platform": platform,
            "arch": arch,
            "format": fmt,
            "install_mode": install_mode,
            "url": _join_url(base_url, entry.name),
            "filename": entry.name,
            "sha256": digest,
            "size_bytes": size_bytes,
        }
        if mirror_bases:
            artifact_obj["mirror_urls"] = [_join_url(m, entry.name) for m in mirror_bases]
        artifacts.append(artifact_obj)

    if ios_release_url is not None:
        ios_errors = _validate_https_url(ios_release_url, "--ios-release-url")
        if ios_errors:
            raise ManifestError("; ".join(ios_errors))
        artifacts.append(
            {
                "platform": "ios",
                "arch": "universal",
                "format": "release_link",
                "install_mode": "external_release_link",
                "url": ios_release_url,
            }
        )

    artifacts.sort(key=lambda a: (a["platform"], a["arch"], a["format"], a.get("filename", "")))

    if not artifacts:
        return None

    manifest: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "channel": channel,
        "version": version,
        "tag": tag,
        "generated_at": generated_at or _utc_now_rfc3339(),
        "artifacts": artifacts,
    }
    if min_supported_version is not None:
        manifest["min_supported_version"] = min_supported_version
    if release_notes_url is not None:
        manifest["release_notes_url"] = release_notes_url
    if release_notes_markdown is not None:
        manifest["release_notes_markdown"] = release_notes_markdown

    errors = validate_manifest(manifest)
    if errors:
        raise ManifestError("generated manifest failed validation:\n- " + "\n- ".join(errors))

    return manifest


def serialize_manifest(manifest: dict[str, Any]) -> str:
    return json.dumps(manifest, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Generate or verify Mumbo update-manifest.json (schema v1)."
    )
    parser.add_argument(
        "--verify-only",
        metavar="MANIFEST_JSON",
        help="Validate an existing update-manifest.json file and exit.",
    )
    parser.add_argument(
        "--artifacts-dir",
        type=Path,
        default=Path("dist"),
        help="Directory containing release artifacts to classify and hash (default: dist).",
    )
    parser.add_argument("--channel", choices=CHANNELS, help="Release channel (stable or preview).")
    parser.add_argument("--version", help="SemVer 2.0.0 version without leading 'v'.")
    parser.add_argument("--tag", help="Release tag slug (e.g. v0.2.0 or preview).")
    parser.add_argument(
        "--base-url",
        help="HTTPS base URL where release artifacts are hosted (no userinfo).",
    )
    parser.add_argument(
        "--mirror-url",
        action="append",
        default=[],
        help="Optional repeatable HTTPS mirror base URL (no userinfo).",
    )
    parser.add_argument(
        "--sha256sums",
        type=Path,
        help="Optional SHA256SUMS file to cross-check computed artifact digests.",
    )
    parser.add_argument(
        "--generated-at",
        help="Optional RFC 3339 UTC timestamp (defaults to current UTC time).",
    )
    parser.add_argument(
        "--min-supported-version",
        help="Optional minimum supported client SemVer 2.0.0 version (no leading 'v').",
    )
    parser.add_argument(
        "--release-notes-url",
        help="Optional HTTPS URL pointing to full release notes.",
    )
    notes_group = parser.add_mutually_exclusive_group()
    notes_group.add_argument(
        "--release-notes-file",
        type=Path,
        help="Optional UTF-8 markdown file whose contents populate release_notes_markdown.",
    )
    notes_group.add_argument(
        "--release-notes-markdown",
        help="Optional inline markdown string for release_notes_markdown.",
    )
    parser.add_argument(
        "--ios-release-url",
        help="Optional external HTTPS App Store / release link for iOS.",
    )
    parser.add_argument(
        "--allow-empty-artifacts",
        action="store_true",
        help=(
            "If no client artifacts are present (e.g. server-only release run), "
            "skip writing update-manifest.json and exit 0. Invalid artifacts or "
            "checksum mismatches still fail."
        ),
    )
    parser.add_argument(
        "--output",
        type=Path,
        help="Output path for generated update-manifest.json.",
    )
    return parser


def main(argv: Optional[list[str]] = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)

    if args.verify_only:
        path = Path(args.verify_only)
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            print(f"ERROR: failed to read {path}: {exc}", file=sys.stderr)
            return 1
        errors = validate_manifest(data)
        if errors:
            print(f"ERROR: {path} failed update-manifest v1 validation:", file=sys.stderr)
            for err in errors:
                print(f"  - {err}", file=sys.stderr)
            return 1
        print(f"OK: {path} is a valid update-manifest.json v1 ({len(data['artifacts'])} artifacts)")
        return 0

    missing = [
        flag
        for flag, value in (
            ("--channel", args.channel),
            ("--version", args.version),
            ("--tag", args.tag),
            ("--base-url", args.base_url),
            ("--output", args.output),
        )
        if not value
    ]
    if missing:
        parser.error(f"missing required arguments for generation mode: {', '.join(missing)}")

    notes_markdown = args.release_notes_markdown
    if args.release_notes_file is not None:
        try:
            notes_markdown = args.release_notes_file.read_text(encoding="utf-8")
        except OSError as exc:
            print(f"ERROR: failed to read --release-notes-file: {exc}", file=sys.stderr)
            return 1

    try:
        manifest = generate_manifest(
            artifacts_dir=args.artifacts_dir,
            channel=args.channel,
            version=args.version,
            tag=args.tag,
            base_url=args.base_url,
            mirror_base_urls=args.mirror_url,
            sha256sums_path=args.sha256sums,
            generated_at=args.generated_at,
            min_supported_version=args.min_supported_version,
            release_notes_url=args.release_notes_url,
            release_notes_markdown=notes_markdown,
            ios_release_url=args.ios_release_url,
        )
    except ManifestError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    if manifest is None:
        if args.allow_empty_artifacts:
            print(
                "NOTICE: No client artifacts found; skipping update-manifest.json generation (--allow-empty-artifacts)."
            )
            return 0
        print(
            f"ERROR: no client artifacts found in {args.artifacts_dir}",
            file=sys.stderr,
        )
        return 1

    output_path: Path = args.output
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(serialize_manifest(manifest), encoding="utf-8")
    print(
        f"Wrote {output_path} ({len(manifest['artifacts'])} artifacts, "
        f"channel={manifest['channel']}, version={manifest['version']})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
