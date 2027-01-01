#!/usr/bin/env python3
"""Generate a LiveContainer & AltStore/SideStore compatible altstore-source.json.

Uses only the Python 3 standard library so it runs directly in GitHub Actions
and local environments with zero pip dependencies.
"""

from __future__ import annotations

import argparse
from contextlib import redirect_stderr
from datetime import datetime, timezone
from functools import cmp_to_key
import html
import io
import json
import os
from pathlib import Path
import plistlib
import re
import sys
import tempfile
from typing import Any
from urllib.parse import quote

DEFAULT_REPO = "Cart042/JMReader"
DEFAULT_APP_NAME = "JMReader"
DEFAULT_BUNDLE_ID = "com.jmcomic.JMReader"
DEFAULT_DEVELOPER_NAME = "Cart042"
DEFAULT_IPA_NAME = "JMReader-unsigned.ipa"
DEFAULT_MIN_OS_VERSION = "17.0"
DEFAULT_TINT_COLOR = "#F28F52"
DEFAULT_ICON_RELATIVE_PATH = (
    "App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
)
DEFAULT_PRIVACY_PERMISSIONS: dict[str, str] = {
    "NSFaceIDUsageDescription": "使用 Face ID 验证身份以解锁 JMReader 并保护离线漫画隐私。",
}

DEFAULT_SOURCE_NAME = "JMReader"
DEFAULT_SOURCE_SUBTITLE = "JMReader 官方发布源（LiveContainer / AltStore / SideStore）"
DEFAULT_SOURCE_DESCRIPTION = (
    "JMReader 无签名 iOS IPA 官方更新源，由 GitHub Releases 自动构建发布，"
    "支持 LiveContainer 纯容器零名额覆盖更新。"
)
DEFAULT_APP_SUBTITLE = "轻量级 iOS 原生 JMComic 漫画阅读与离线下载客户端"
DEFAULT_APP_DESCRIPTION = (
    "基于 SwiftUI 与 Swift 6 构建的轻量级 iOS 原生 JMComic 漫画阅读与离线下载客户端。"
    "客户端直连移动端加密 API，零第三方依赖，支持多线路测速容灾、图片切片反混淆、"
    "离线下载与 CBZ/PDF 归档导出。"
)

# Explicit HTML tag allowlist so Swift/C++ generics like Array<Int> or
# <JMAppUpdateChecker> are never stripped as HTML tags.
_HTML_BLOCK_END_TAGS = (
    "p",
    "div",
    "li",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "tr",
    "section",
    "summary",
    "details",
    "blockquote",
    "pre",
    "ul",
    "ol",
    "table",
    "article",
    "header",
    "footer",
)
_HTML_ALLOWED_TAGS = (
    "a",
    "abbr",
    "article",
    "b",
    "blockquote",
    "br",
    "code",
    "dd",
    "del",
    "details",
    "div",
    "dl",
    "dt",
    "em",
    "footer",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "header",
    "hr",
    "i",
    "img",
    "ins",
    "kbd",
    "li",
    "mark",
    "ol",
    "p",
    "picture",
    "pre",
    "q",
    "s",
    "samp",
    "section",
    "small",
    "source",
    "span",
    "strike",
    "strong",
    "sub",
    "summary",
    "sup",
    "table",
    "tbody",
    "td",
    "tfoot",
    "th",
    "thead",
    "tr",
    "tt",
    "u",
    "ul",
    "var",
    "wbr",
)
_RE_HTML_BR = re.compile(r"<br\s*/?>", flags=re.IGNORECASE)
_RE_HTML_BLOCK_END = re.compile(
    r"</(?:" + "|".join(_HTML_BLOCK_END_TAGS) + r")\s*>",
    flags=re.IGNORECASE,
)
_RE_HTML_ALLOWED_TAG = re.compile(
    r"</?(?:" + "|".join(_HTML_ALLOWED_TAGS) + r")(?:\s[^>]*)?\s*/?>",
    flags=re.IGNORECASE,
)
_RE_FENCE = re.compile(r"^\s*(`{3,}|~{3,})")


def normalize_version(raw: str) -> str:
    """Trim whitespace, reject bare 'v'/'V', and strip leading 'v'/'V' before digits."""
    cleaned = raw.strip()
    if cleaned in ("v", "V"):
        return ""
    if len(cleaned) > 1 and cleaned[0] in ("v", "V") and cleaned[1].isdigit():
        cleaned = cleaned[1:]
    return cleaned.strip()


def _split_version(raw: str) -> tuple[list[int], str, list[str] | None]:
    """Parse version string into (numeric_core_parts, raw_core, prerelease_parts)."""
    normalized = normalize_version(raw)
    without_build = normalized.split("+", 1)[0]
    if "-" in without_build:
        core_str, prerelease_str = without_build.split("-", 1)
        prerelease_parts = [part for part in prerelease_str.split(".") if part != ""]
    else:
        core_str = without_build
        prerelease_parts = None

    numeric_parts: list[int] = []
    for segment in core_str.split("."):
        if segment.isdigit():
            numeric_parts.append(int(segment))
        else:
            match = re.match(r"^(\d+)", segment)
            if match:
                numeric_parts.append(int(match.group(1)))
            else:
                numeric_parts = []
                break

    return numeric_parts, core_str, prerelease_parts


def is_prerelease_version(raw: str) -> bool:
    """Return True when the normalized version has a SemVer prerelease suffix."""
    _, _, prerelease_parts = _split_version(raw)
    return prerelease_parts is not None


def canonical_version_key(raw: str) -> tuple[Any, ...]:
    """Return a canonical SemVer equivalence key (e.g., 1.2 == 1.2.0 == v1.2.0+42)."""
    numeric_core, raw_core, prerelease_parts = _split_version(raw)
    if prerelease_parts is None:
        canonical_pre: tuple[tuple[int, Any], ...] | None = None
    else:
        canonical_pre = tuple(
            (0, int(part)) if part.isdigit() else (1, part)
            for part in prerelease_parts
        )

    if numeric_core:
        trimmed = list(numeric_core)
        while len(trimmed) > 1 and trimmed[-1] == 0:
            trimmed.pop()
        return ("num", tuple(trimmed), canonical_pre)
    return ("raw", raw_core, canonical_pre)


def compare_versions(lhs: str, rhs: str) -> int:
    """Compare two semantic version strings.

    Returns 1 if lhs > rhs, -1 if lhs < rhs, 0 if equivalent.
    """
    lhs_core, lhs_raw_core, lhs_pre = _split_version(lhs)
    rhs_core, rhs_raw_core, rhs_pre = _split_version(rhs)

    if lhs_core and rhs_core:
        max_len = max(len(lhs_core), len(rhs_core))
        for idx in range(max_len):
            left_num = lhs_core[idx] if idx < len(lhs_core) else 0
            right_num = rhs_core[idx] if idx < len(rhs_core) else 0
            if left_num != right_num:
                return 1 if left_num > right_num else -1
    elif lhs_core != rhs_core:
        return 1 if lhs_core else -1
    elif lhs_raw_core != rhs_raw_core:
        return 1 if lhs_raw_core > rhs_raw_core else -1

    # Equal core: stable release outranks prerelease.
    if lhs_pre is None and rhs_pre is None:
        return 0
    if lhs_pre is None:
        return 1
    if rhs_pre is None:
        return -1

    # SemVer 2.0.0 prerelease identifier comparison.
    for left_id, right_id in zip(lhs_pre, rhs_pre):
        if left_id == right_id:
            continue
        left_is_num = left_id.isdigit()
        right_is_num = right_id.isdigit()
        if left_is_num and right_is_num:
            return 1 if int(left_id) > int(right_id) else -1
        if left_is_num != right_is_num:
            # Numeric identifiers have lower precedence than non-numeric identifiers.
            return -1 if left_is_num else 1
        return 1 if left_id > right_id else -1

    if len(lhs_pre) != len(rhs_pre):
        return 1 if len(lhs_pre) > len(rhs_pre) else -1
    return 0


def parse_iso8601_datetime(raw: str | None) -> datetime | None:
    """Parse an ISO-8601 date/datetime string into an aware UTC datetime."""
    if not raw:
        return None
    text = raw.strip()
    if not text:
        return None

    candidate = text[:-1] + "+00:00" if text.endswith(("Z", "z")) else text
    try:
        dt = datetime.fromisoformat(candidate)
    except ValueError:
        try:
            dt = datetime.strptime(text[:10], "%Y-%m-%d")
        except ValueError:
            return None

    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    else:
        dt = dt.astimezone(timezone.utc)
    return dt


def normalize_iso8601_utc(raw: str | None) -> str:
    """Format a date string as strict UTC ISO-8601 without fractional seconds.

    LiveContainer's ISO8601DateFormatter() uses default options (no fractional
    seconds), so emitting YYYY-MM-DDTHH:MM:SSZ ensures compatibility with both
    LiveContainer and AltStore/SideStore.
    """
    dt = parse_iso8601_datetime(raw) or datetime.now(timezone.utc)
    return dt.replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso8601_timestamp(raw: str | None) -> float:
    dt = parse_iso8601_datetime(raw)
    return dt.timestamp() if dt is not None else 0.0


def _split_fenced_blocks(text: str) -> list[tuple[bool, list[str]]]:
    """Split text into alternating (is_fenced_code, lines) segments."""
    segments: list[tuple[bool, list[str]]] = []
    current_lines: list[str] = []
    in_code = False
    fence_char = ""
    fence_len = 0

    for line in text.split("\n"):
        fence_match = _RE_FENCE.match(line)
        if not in_code:
            if fence_match:
                if current_lines:
                    segments.append((False, current_lines))
                    current_lines = []
                marker = fence_match.group(1)
                fence_char = marker[0]
                fence_len = len(marker)
                in_code = True
                continue
            current_lines.append(line)
        else:
            stripped = line.strip()
            if (
                stripped
                and all(ch == fence_char for ch in stripped)
                and len(stripped) >= fence_len
            ):
                if current_lines:
                    segments.append((True, current_lines))
                    current_lines = []
                in_code = False
                fence_char = ""
                fence_len = 0
                continue
            current_lines.append(line)

    if current_lines:
        segments.append((in_code, current_lines))
    return segments


def _replace_markdown_links(line: str) -> str:
    """Replace Markdown links/images while handling balanced parentheses in URLs."""
    result: list[str] = []
    idx = 0
    length = len(line)

    while idx < length:
        is_image = line[idx] == "!" and idx + 1 < length and line[idx + 1] == "["
        if line[idx] == "[" or is_image:
            bracket_start = idx + 1 if is_image else idx
            bracket_depth = 0
            cursor = bracket_start
            close_bracket = -1
            while cursor < length:
                ch = line[cursor]
                if ch == "\\" and cursor + 1 < length:
                    cursor += 2
                    continue
                if ch == "[":
                    bracket_depth += 1
                elif ch == "]":
                    bracket_depth -= 1
                    if bracket_depth == 0:
                        close_bracket = cursor
                        break
                cursor += 1

            if (
                close_bracket != -1
                and close_bracket + 1 < length
                and line[close_bracket + 1] == "("
            ):
                paren_start = close_bracket + 1
                paren_depth = 0
                cursor = paren_start
                close_paren = -1
                while cursor < length:
                    ch = line[cursor]
                    if ch == "\\" and cursor + 1 < length:
                        cursor += 2
                        continue
                    if ch == "(":
                        paren_depth += 1
                    elif ch == ")":
                        paren_depth -= 1
                        if paren_depth == 0:
                            close_paren = cursor
                            break
                    cursor += 1

                if close_paren != -1:
                    label = line[bracket_start + 1 : close_bracket]
                    url = line[paren_start + 1 : close_paren].strip()
                    if is_image:
                        result.append(label)
                    else:
                        result.append(label.strip() or url)
                    idx = close_paren + 1
                    continue

        result.append(line[idx])
        idx += 1

    return "".join(result)


def _strip_allowed_html(text: str) -> str:
    """Strip HTML comments and allowlisted HTML tags while preserving generics."""
    cleaned = re.sub(r"<!--.*?-->", "", text, flags=re.DOTALL)
    cleaned = _RE_HTML_BR.sub("\n", cleaned)
    cleaned = _RE_HTML_BLOCK_END.sub("\n", cleaned)
    cleaned = _RE_HTML_ALLOWED_TAG.sub("", cleaned)
    return html.unescape(cleaned)


def _sanitize_markdown_line(line: str) -> str | None:
    """Sanitize a single non-fenced Markdown line, protecting inline code spans."""
    stripped = line.strip()
    if re.match(r"^([-*_])(?:\s*\1){2,}\s*$", stripped):
        return None

    # Strip blockquote prefix.
    line = re.sub(r"^\s*>\s?", "", line)
    # Strip Markdown heading markers while keeping heading text.
    line = re.sub(r"^\s*#{1,6}\s+", "", line)
    line = re.sub(r"\s+#+\s*$", "", line)

    # Normalize unordered list markers to readable bullets.
    bullet_match = re.match(r"^(\s*)[-*+]\s+(.*)$", line)
    if bullet_match:
        indent_len = len(bullet_match.group(1))
        prefix = "  • " if indent_len >= 2 else "• "
        line = f"{prefix}{bullet_match.group(2)}"
    else:
        line = line.strip()

    # Protect inline code spans before stripping HTML/Markdown formatting.
    code_spans: list[str] = []

    def _stash_code(match: re.Match[str]) -> str:
        token = f"\x00CODE{len(code_spans)}\x00"
        code_spans.append(match.group(1))
        return token

    line = re.sub(r"`([^`\n]+)`", _stash_code, line)

    # Strip allowlisted HTML tags on non-code segments (newlines from <br> handled by caller).
    line = _strip_allowed_html(line)

    # Links and images with balanced parentheses support.
    line = _replace_markdown_links(line)

    # Bold: **text** or __text__
    line = re.sub(r"\*\*([^*\n]+)\*\*", r"\1", line)
    line = re.sub(r"(?<!\w)__([^_\n]+)__(?!\w)", r"\1", line)
    # Strikethrough: ~~text~~
    line = re.sub(r"~~([^~\n]+)~~", r"\1", line)
    # Italic: *text* or _text_ (preserve snake_case identifiers and v* globs)
    line = re.sub(r"(?<!\*)\*(?!\s)([^*\n]+?)(?<!\s)\*(?!\*)", r"\1", line)
    line = re.sub(r"(?<!\w)_(?!\s)([^_\n]+?)(?<!\s)_(?!\w)", r"\1", line)

    # Restore protected inline code spans (without surrounding backticks).
    for idx, content in enumerate(code_spans):
        line = line.replace(f"\x00CODE{idx}\x00", content)

    return line.rstrip()


def sanitize_release_notes(raw: str | None) -> str:
    """Convert Markdown/HTML release notes into clean plain text with readable bullets."""
    if not raw:
        return ""

    text = raw.replace("\r\n", "\n").replace("\r", "\n")
    cleaned_lines: list[str] = []

    for is_code_block, seg_lines in _split_fenced_blocks(text):
        if is_code_block:
            # Preserve code block contents verbatim (e.g., Swift generics Array<Int>).
            for code_line in seg_lines:
                cleaned_lines.append(code_line.rstrip())
            continue

        segment_text = "\n".join(seg_lines)
        # Remove multi-line HTML comments outside fenced code blocks without
        # touching comments inside inline code spans.
        inline_tokens: list[str] = []

        def _protect_inline(match: re.Match[str]) -> str:
            token = f"\x00INL{len(inline_tokens)}\x00"
            inline_tokens.append(match.group(0))
            return token

        protected_segment = re.sub(r"`[^`\n]+`", _protect_inline, segment_text)
        protected_segment = re.sub(r"<!--.*?-->", "", protected_segment, flags=re.DOTALL)
        protected_segment = _RE_HTML_BR.sub("\n", protected_segment)
        protected_segment = _RE_HTML_BLOCK_END.sub("\n", protected_segment)
        for idx, raw_span in enumerate(inline_tokens):
            protected_segment = protected_segment.replace(f"\x00INL{idx}\x00", raw_span)

        for line in protected_segment.split("\n"):
            sanitized_line = _sanitize_markdown_line(line)
            if sanitized_line is not None:
                cleaned_lines.append(sanitized_line)

    joined = "\n".join(cleaned_lines)
    joined = re.sub(r"\n{3,}", "\n\n", joined)
    return joined.strip()


def load_privacy_permissions(info_plist_path: str | Path | None) -> dict[str, str]:
    """Read *UsageDescription keys from Info.plist via stdlib plistlib, with fallback."""
    if not info_plist_path:
        return dict(DEFAULT_PRIVACY_PERMISSIONS)

    path = Path(info_plist_path)
    if not path.is_file():
        print(
            f"warning: Info.plist not found ({path}); using default privacy permissions",
            file=sys.stderr,
        )
        return dict(DEFAULT_PRIVACY_PERMISSIONS)

    try:
        with path.open("rb") as handle:
            plist_data = plistlib.load(handle)
    except Exception as exc:  # noqa: BLE001
        print(
            f"warning: failed to parse Info.plist ({path}): {exc}; using default privacy permissions",
            file=sys.stderr,
        )
        return dict(DEFAULT_PRIVACY_PERMISSIONS)

    if not isinstance(plist_data, dict):
        return dict(DEFAULT_PRIVACY_PERMISSIONS)

    privacy: dict[str, str] = {}
    for key in sorted(plist_data.keys()):
        if isinstance(key, str) and key.endswith("UsageDescription"):
            value = plist_data[key]
            if isinstance(value, str) and value.strip():
                privacy[key] = value.strip()

    return privacy if privacy else dict(DEFAULT_PRIVACY_PERMISSIONS)


def build_download_url(repo: str, tag: str, ipa_name: str) -> str:
    quoted_tag = quote(tag.strip(), safe="")
    quoted_name = quote(ipa_name.strip(), safe=".-_")
    return f"https://github.com/{repo.strip('/')}/releases/download/{quoted_tag}/{quoted_name}"


def build_icon_url(repo: str, branch: str = "main") -> str:
    return (
        f"https://raw.githubusercontent.com/{repo.strip('/')}/{branch}/"
        f"{DEFAULT_ICON_RELATIVE_PATH}"
    )


def make_version_entry(
    *,
    version: str,
    build_number: str | None,
    date: str,
    localized_description: str,
    download_url: str,
    size: int,
    min_os_version: str = DEFAULT_MIN_OS_VERSION,
) -> dict[str, Any]:
    """Create a version entry compatible with both LiveContainer and AltStore/SideStore.

    When build_number is known, emit both "buildNumber" (LiveContainer) and
    "buildVersion" (AltStore/SideStore). When unknown (e.g., historical GitHub
    Releases API-only entries), omit both keys rather than fabricating "1".
    """
    norm_version = normalize_version(version)
    if not norm_version:
        raise ValueError(f"Invalid empty version: {version!r}")

    entry: dict[str, Any] = {
        "version": norm_version,
    }
    if build_number is not None and str(build_number).strip():
        build_str = str(build_number).strip()
        # LiveContainer reads "buildNumber"; AltStore/SideStore reads "buildVersion".
        entry["buildNumber"] = build_str
        entry["buildVersion"] = build_str

    entry.update(
        {
            "date": normalize_iso8601_utc(date),
            "localizedDescription": localized_description,
            "downloadURL": download_url,
            "size": max(0, int(size)),
            "minOSVersion": str(min_os_version).strip() or DEFAULT_MIN_OS_VERSION,
        }
    )
    return entry


def _select_ipa_asset(
    assets: list[Any],
    preferred_ipa_name: str,
) -> dict[str, Any] | None:
    preferred_match: dict[str, Any] | None = None
    fallback_match: dict[str, Any] | None = None
    for asset in assets:
        if not isinstance(asset, dict):
            continue
        name = str(asset.get("name") or "").strip()
        download_url = str(asset.get("browser_download_url") or "").strip()
        if not name or not download_url.startswith(("http://", "https://")):
            continue
        if name == preferred_ipa_name:
            preferred_match = asset
            break
        if fallback_match is None and name.lower().endswith(".ipa"):
            fallback_match = asset
    return preferred_match or fallback_match


def parse_existing_versions(
    payload: Any,
    *,
    bundle_id: str,
    preferred_ipa_name: str,
    min_os_version: str,
    app_name: str = DEFAULT_APP_NAME,
    include_prereleases: bool = False,
) -> list[dict[str, Any]]:
    """Extract normalized version entries from GitHub Releases JSON or existing source JSON."""
    entries: list[dict[str, Any]] = []

    if isinstance(payload, list):
        # GitHub Releases API JSON array (true CFBundleVersion is not present in API).
        for release in payload:
            if not isinstance(release, dict):
                continue
            if release.get("draft") is True:
                continue
            if release.get("prerelease") is True and not include_prereleases:
                continue

            tag_name = str(release.get("tag_name") or "").strip()
            version_str = normalize_version(tag_name)
            if not version_str:
                continue
            assets = release.get("assets")
            if not isinstance(assets, list):
                continue
            asset = _select_ipa_asset(assets, preferred_ipa_name)
            if asset is None:
                continue

            raw_notes = release.get("body")
            description = sanitize_release_notes(
                raw_notes if isinstance(raw_notes, str) else ""
            )
            if not description:
                release_name = str(release.get("name") or "").strip()
                description = release_name or f"{app_name} v{version_str}"

            date_raw = release.get("published_at") or release.get("created_at")
            size_raw = asset.get("size") or 0
            try:
                size_int = max(0, int(size_raw))
            except (TypeError, ValueError):
                size_int = 0

            entries.append(
                make_version_entry(
                    version=version_str,
                    build_number=None,
                    date=str(date_raw) if date_raw else "",
                    localized_description=description,
                    download_url=str(asset["browser_download_url"]).strip(),
                    size=size_int,
                    min_os_version=min_os_version,
                )
            )
        return entries

    if isinstance(payload, dict) and isinstance(payload.get("apps"), list):
        # Existing AltStore / LiveContainer source JSON (preserves real buildNumber/buildVersion).
        apps = [a for a in payload["apps"] if isinstance(a, dict)]
        target_app = next(
            (a for a in apps if a.get("bundleIdentifier") == bundle_id),
            apps[0] if len(apps) == 1 else None,
        )
        if target_app is None:
            return []

        raw_versions = target_app.get("versions")
        if isinstance(raw_versions, list) and raw_versions:
            for item in raw_versions:
                if not isinstance(item, dict):
                    continue
                ver = normalize_version(str(item.get("version") or ""))
                url = str(item.get("downloadURL") or "").strip()
                if not ver or not url:
                    continue
                raw_build = item.get("buildNumber")
                if raw_build is None or not str(raw_build).strip():
                    raw_build = item.get("buildVersion")
                build_str = (
                    str(raw_build).strip()
                    if raw_build is not None and str(raw_build).strip()
                    else None
                )
                desc = item.get("localizedDescription")
                clean_desc = (
                    sanitize_release_notes(desc)
                    if isinstance(desc, str)
                    else ""
                )
                try:
                    size_int = max(0, int(item.get("size") or 0))
                except (TypeError, ValueError):
                    size_int = 0
                entries.append(
                    make_version_entry(
                        version=ver,
                        build_number=build_str,
                        date=str(item.get("date") or ""),
                        localized_description=clean_desc or f"{app_name} v{ver}",
                        download_url=url,
                        size=size_int,
                        min_os_version=str(item.get("minOSVersion") or min_os_version),
                    )
                )
        else:
            # Fallback to legacy single-version fields on the app object.
            ver = normalize_version(str(target_app.get("version") or ""))
            url = str(target_app.get("downloadURL") or "").strip()
            if ver and url:
                desc = target_app.get("versionDescription") or ""
                try:
                    size_int = max(0, int(target_app.get("size") or 0))
                except (TypeError, ValueError):
                    size_int = 0
                entries.append(
                    make_version_entry(
                        version=ver,
                        build_number=None,
                        date=str(target_app.get("versionDate") or ""),
                        localized_description=sanitize_release_notes(str(desc))
                        or f"{app_name} v{ver}",
                        download_url=url,
                        size=size_int,
                        min_os_version=min_os_version,
                    )
                )
        return entries

    return []


def load_existing_versions_file(
    path: str | Path | None,
    *,
    bundle_id: str,
    preferred_ipa_name: str,
    min_os_version: str,
    app_name: str = DEFAULT_APP_NAME,
    include_prereleases: bool = False,
) -> list[dict[str, Any]]:
    if not path:
        return []
    file_path = Path(path)
    if not file_path.is_file():
        print(
            f"warning: existing releases file not found: {file_path}",
            file=sys.stderr,
        )
        return []
    raw_text = file_path.read_text(encoding="utf-8").strip()
    if not raw_text:
        return []
    try:
        payload = json.loads(raw_text)
    except json.JSONDecodeError as exc:
        print(
            f"warning: failed to parse existing releases JSON ({file_path}): {exc}",
            file=sys.stderr,
        )
        return []

    return parse_existing_versions(
        payload,
        bundle_id=bundle_id,
        preferred_ipa_name=preferred_ipa_name,
        min_os_version=min_os_version,
        app_name=app_name,
        include_prereleases=include_prereleases,
    )


def merge_versions(
    current_entry: dict[str, Any],
    historical_entries: list[dict[str, Any]],
    *,
    prior_source_entries: list[dict[str, Any]] | None = None,
) -> list[dict[str, Any]]:
    """Deduplicate by canonical SemVer equivalence and sort newest first.

    Precedence for duplicate canonical versions (e.g., "1.2" == "1.2.0"):
      1. current_entry (always pinned at index 0)
      2. prior_source_entries (preserves verified buildNumber/buildVersion)
      3. historical_entries (GitHub Releases API fallback)
    """
    current_key = canonical_version_key(current_entry["version"])
    seen: set[tuple[Any, ...]] = {current_key}
    unique_historical: list[dict[str, Any]] = []

    def _entry_richness_key(item: dict[str, Any]) -> tuple[int, float]:
        has_build = 1 if (item.get("buildVersion") or item.get("buildNumber")) else 0
        return (has_build, parse_iso8601_timestamp(item.get("date")))

    for group in (prior_source_entries or [], historical_entries):
        for entry in sorted(group, key=_entry_richness_key, reverse=True):
            key = canonical_version_key(entry["version"])
            if key in seen:
                continue
            seen.add(key)
            unique_historical.append(entry)

    version_cmp_key = cmp_to_key(compare_versions)
    unique_historical.sort(
        key=lambda item: (
            version_cmp_key(item["version"]),
            parse_iso8601_timestamp(item.get("date")),
        ),
        reverse=True,
    )

    return [current_entry, *unique_historical]


def generate_source_document(
    *,
    repo: str,
    tag: str,
    version: str,
    build_number: str,
    ipa_name: str,
    ipa_size: int,
    release_notes: str,
    date: str | None,
    historical_versions: list[dict[str, Any]] | None = None,
    prior_source_versions: list[dict[str, Any]] | None = None,
    privacy_permissions: dict[str, str] | None = None,
    bundle_id: str = DEFAULT_BUNDLE_ID,
    app_name: str = DEFAULT_APP_NAME,
    developer_name: str | None = None,
    min_os_version: str = DEFAULT_MIN_OS_VERSION,
    tint_color: str = DEFAULT_TINT_COLOR,
    icon_url: str | None = None,
    download_url: str | None = None,
) -> dict[str, Any]:
    """Build the complete altstore-source.json dictionary."""
    clean_repo = repo.strip("/")
    owner = clean_repo.split("/", 1)[0] if "/" in clean_repo else DEFAULT_DEVELOPER_NAME
    resolved_developer = (developer_name or owner or DEFAULT_DEVELOPER_NAME).strip()
    resolved_icon_url = (icon_url or build_icon_url(clean_repo)).strip()
    norm_version = normalize_version(version)
    if not norm_version:
        raise ValueError("version must not be empty")
    resolved_tag = tag.strip() or f"v{norm_version}"
    if resolved_tag in ("v", "V"):
        raise ValueError(f"invalid bare tag: {resolved_tag!r}")
    resolved_download_url = (
        download_url.strip()
        if download_url and download_url.strip()
        else build_download_url(clean_repo, resolved_tag, ipa_name)
    )

    sanitized_notes = sanitize_release_notes(release_notes)
    if not sanitized_notes:
        sanitized_notes = f"{app_name} v{norm_version} 正式发布。"

    current_entry = make_version_entry(
        version=norm_version,
        build_number=str(build_number).strip() or "1",
        date=date or "",
        localized_description=sanitized_notes,
        download_url=resolved_download_url,
        size=ipa_size,
        min_os_version=min_os_version,
    )

    versions = merge_versions(
        current_entry,
        historical_versions or [],
        prior_source_entries=prior_source_versions or [],
    )
    latest = versions[0]
    resolved_privacy = (
        dict(privacy_permissions)
        if privacy_permissions
        else dict(DEFAULT_PRIVACY_PERMISSIONS)
    )

    app_entry: dict[str, Any] = {
        "name": app_name,
        "bundleIdentifier": bundle_id,
        "developerName": resolved_developer,
        "subtitle": DEFAULT_APP_SUBTITLE,
        "localizedDescription": DEFAULT_APP_DESCRIPTION,
        "iconURL": resolved_icon_url,
        "tintColor": tint_color,
        "category": "entertainment",
        "beta": is_prerelease_version(latest["version"]),
        "screenshotURLs": [],
        "appPermissions": {
            "entitlements": [],
            "privacy": resolved_privacy,
        },
        "version": latest["version"],
        "versionDate": latest["date"],
        "versionDescription": latest["localizedDescription"],
        "downloadURL": latest["downloadURL"],
        "size": latest["size"],
        "versions": versions,
    }

    return {
        "name": DEFAULT_SOURCE_NAME,
        "identifier": f"{bundle_id}.source",
        "subtitle": DEFAULT_SOURCE_SUBTITLE,
        "description": DEFAULT_SOURCE_DESCRIPTION,
        "iconURL": resolved_icon_url,
        "tintColor": tint_color,
        "website": f"https://github.com/{clean_repo}",
        "apps": [app_entry],
        "news": [],
    }


def _resolve_ipa_size(ipa_path: str | None, fallback_size: int | None) -> int:
    if ipa_path:
        path = Path(ipa_path)
        if not path.is_file():
            raise FileNotFoundError(f"IPA file not found: {ipa_path}")
        return int(os.path.getsize(path))
    if fallback_size is not None:
        return max(0, int(fallback_size))
    return 0


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Generate a LiveContainer and AltStore/SideStore compatible "
            "altstore-source.json manifest."
        )
    )
    parser.add_argument(
        "--repo",
        default=DEFAULT_REPO,
        help=f"GitHub repository in owner/repo format (default: {DEFAULT_REPO})",
    )
    parser.add_argument(
        "--tag",
        default="",
        help="Git release tag (e.g. v1.2.0). Defaults to v<version> if omitted.",
    )
    parser.add_argument(
        "--version",
        default="",
        help="App marketing version (e.g. 1.2.0). Derived from --tag if omitted.",
    )
    parser.add_argument(
        "--build-number",
        default="1",
        help="Bundle build number written to both buildNumber and buildVersion (default: 1).",
    )
    parser.add_argument(
        "--ipa-path",
        default="",
        help="Path to the built IPA file used to determine exact byte size.",
    )
    parser.add_argument(
        "--ipa-name",
        default=DEFAULT_IPA_NAME,
        help=f"Release asset filename for the IPA (default: {DEFAULT_IPA_NAME}).",
    )
    parser.add_argument(
        "--size",
        type=int,
        default=None,
        help="Explicit IPA size in bytes (used only when --ipa-path is not provided).",
    )
    parser.add_argument(
        "--info-plist",
        default="",
        help="Path to App/Info.plist to extract *UsageDescription keys for appPermissions.privacy.",
    )
    parser.add_argument(
        "--release-notes",
        default="",
        help="Inline Markdown/plain-text release notes for the current version.",
    )
    parser.add_argument(
        "--release-notes-file",
        default="",
        help="Path to a UTF-8 file containing release notes (takes precedence over --release-notes if non-empty).",
    )
    parser.add_argument(
        "--date",
        default="",
        help="Release ISO-8601 date/time (default: current UTC time).",
    )
    parser.add_argument(
        "--output",
        default="altstore-source.json",
        help="Output JSON file path (default: altstore-source.json).",
    )
    parser.add_argument(
        "--existing-source-json",
        default="",
        help=(
            "Optional path to a prior altstore-source.json (takes precedence over "
            "--existing-releases-json so verified historical buildNumber/buildVersion "
            "values are preserved)."
        ),
    )
    parser.add_argument(
        "--existing-releases-json",
        default="",
        help=(
            "Optional path to GitHub Releases API JSON array or an existing "
            "altstore-source.json file to merge historical versions."
        ),
    )
    parser.add_argument(
        "--include-prereleases",
        action="store_true",
        help="Include historical prereleases when parsing GitHub Releases API JSON.",
    )
    parser.add_argument(
        "--bundle-id",
        default=DEFAULT_BUNDLE_ID,
        help=f"App bundle identifier (default: {DEFAULT_BUNDLE_ID}).",
    )
    parser.add_argument(
        "--developer-name",
        default="",
        help="Developer display name (default: repository owner).",
    )
    parser.add_argument(
        "--min-os-version",
        default=DEFAULT_MIN_OS_VERSION,
        help=f"Minimum iOS version (default: {DEFAULT_MIN_OS_VERSION}).",
    )
    parser.add_argument(
        "--icon-url",
        default="",
        help="Override icon URL for source and app.",
    )
    parser.add_argument(
        "--download-url",
        default="",
        help="Override downloadURL for the current release.",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run built-in unit tests and exit.",
    )
    return parser


def run_self_test() -> None:
    """Verify generator schema, sanitization, version comparison, and merge logic."""
    iso_re = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")

    # 1. Version normalization, SemVer comparison, canonical key, and bare 'v' rejection.
    assert normalize_version("v1.2.0") == "1.2.0"
    assert normalize_version(" V2.0.1 ") == "2.0.1"
    assert normalize_version("v") == ""
    assert normalize_version(" V ") == ""
    assert normalize_version("version-2.0.0") == "version-2.0.0"
    assert is_prerelease_version("v1.2.0-beta.1") is True
    assert is_prerelease_version("v1.2.0") is False
    assert is_prerelease_version("v1.2.0+42") is False
    assert compare_versions("1.10.0", "1.2.3") == 1
    assert compare_versions("1.2.0", "1.2.0-beta.1") == 1
    assert compare_versions("1.2.0-beta.10", "1.2.0-beta.2") == 1
    assert compare_versions("1.2.0+build.1", "v1.2.0+build.99") == 0
    assert compare_versions("1.2", "1.2.0") == 0
    assert canonical_version_key("1.2") == canonical_version_key("v1.2.0+42")
    assert canonical_version_key("1.2.0") != canonical_version_key("1.2.0-beta.1")

    # 2. Date normalization strips fractional seconds & converts offsets to UTC Z.
    assert normalize_iso8601_utc("2026-11-30T10:46:25.987654Z") == "2026-11-30T10:46:25Z"
    assert normalize_iso8601_utc("2026-11-30T18:46:25+08:00") == "2026-11-30T10:46:25Z"
    assert normalize_iso8601_utc("2026-11-30") == "2026-11-30T00:00:00Z"

    # 3. Markdown release notes sanitization (HTML allowlist, generics, code blocks, balanced parens).
    raw_md = (
        "<!-- internal comment -->\n"
        "## JMReader v1.2.0\n\n"
        "### 更新内容\n"
        "- 新增 **LiveContainer** 软件源 `altstore-source.json` 支持\n"
        "* 修复 `build_unsigned_ipa.sh` 中 _边缘_ 问题，兼容 `v*` 标签与 `*` 通配\n"
        "- 保留 Swift 泛型 `Array<Int>` 与 <JMAppUpdateChecker> 以及 Result<URL, Error>\n"
        "  - 嵌套条目 [Wikipedia (iOS)](https://en.wikipedia.org/wiki/IOS_(Apple)) 结束\n"
        "```swift\n"
        "let x: Array<Int> = [1, 2] // <!-- keep inside code block -->\n"
        "```\n"
        "---\n"
        "<p>支持 &amp; 保留本地数据<br/>无需 SideStore 名额</p>\n"
    )
    sanitized = sanitize_release_notes(raw_md)
    assert "<!-- internal comment -->" not in sanitized
    assert "##" not in sanitized
    assert "<p>" not in sanitized and "<br" not in sanitized
    assert "**" not in sanitized and "`" not in sanitized
    assert "• 新增 LiveContainer 软件源 altstore-source.json 支持" in sanitized
    assert "• 修复 build_unsigned_ipa.sh 中 边缘 问题，兼容 v* 标签与 * 通配" in sanitized
    assert "• 保留 Swift 泛型 Array<Int> 与 <JMAppUpdateChecker> 以及 Result<URL, Error>" in sanitized
    assert "  • 嵌套条目 Wikipedia (iOS) 结束" in sanitized
    assert "let x: Array<Int> = [1, 2] // <!-- keep inside code block -->" in sanitized
    assert "支持 & 保留本地数据\n无需 SideStore 名额" in sanitized

    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)
        dummy_ipa = tmp / "JMReader-unsigned.ipa"
        dummy_payload = b"PK\x03\x04" + b"\x00" * 4092
        dummy_ipa.write_bytes(dummy_payload)

        # Dynamic Info.plist parsing test.
        sample_plist = tmp / "Info.plist"
        with sample_plist.open("wb") as handle:
            plistlib.dump(
                {
                    "CFBundleIdentifier": "com.jmcomic.JMReader",
                    "NSFaceIDUsageDescription": "使用 Face ID 解锁 JMReader。",
                    "NSPhotoLibraryAddUsageDescription": "保存漫画图片到系统相册。",
                },
                handle,
            )

        # 4. Merge with GitHub Releases API JSON:
        #    - filters drafts & no-IPA releases
        #    - deduplicates canonical SemVer equivalents (v1.2 == v1.2.0)
        #    - omits buildVersion/buildNumber on API-only historical entries
        gh_releases = [
            {
                "tag_name": "v1.0.0",
                "name": "JMReader v1.0.0",
                "draft": False,
                "prerelease": False,
                "published_at": "2026-11-30T10:46:25Z",
                "body": "## v1.0.0\n- Initial release",
                "assets": [
                    {
                        "name": "JMReader-unsigned.ipa",
                        "size": 5271340,
                        "browser_download_url": "https://github.com/Cart042/JMReader/releases/download/v1.0.0/JMReader-unsigned.ipa",
                    }
                ],
            },
            {
                "tag_name": "v1.1.0",
                "name": "JMReader v1.1.0",
                "draft": False,
                "prerelease": False,
                "published_at": "2026-12-15T08:00:05Z",
                "body": "- Speedtest & failover",
                "assets": [
                    {
                        "name": "JMReader-unsigned.ipa",
                        "size": 5400000,
                        "browser_download_url": "https://github.com/Cart042/JMReader/releases/download/v1.1.0/JMReader-unsigned.ipa",
                    }
                ],
            },
            {
                # Canonical SemVer equivalent of current v1.2.0 (v1.2): must be deduplicated!
                "tag_name": "v1.2",
                "name": "Stale v1.2",
                "draft": False,
                "prerelease": False,
                "published_at": "2027-01-01T00:00:00Z",
                "body": "stale notes",
                "assets": [
                    {
                        "name": "JMReader-unsigned.ipa",
                        "size": 123,
                        "browser_download_url": "https://github.com/Cart042/JMReader/releases/download/v1.2/JMReader-unsigned.ipa",
                    }
                ],
            },
            {
                # Draft release must be excluded.
                "tag_name": "v9.9.9",
                "draft": True,
                "prerelease": False,
                "published_at": "2027-01-01T01:00:00Z",
                "body": "draft",
                "assets": [
                    {
                        "name": "JMReader-unsigned.ipa",
                        "size": 999,
                        "browser_download_url": "https://github.com/Cart042/JMReader/releases/download/v9.9.9/JMReader-unsigned.ipa",
                    }
                ],
            },
            {
                # Release without IPA asset must be excluded.
                "tag_name": "v1.0.5",
                "draft": False,
                "prerelease": False,
                "published_at": "2026-12-01T00:00:00Z",
                "body": "notes only",
                "assets": [
                    {
                        "name": "checksums.txt",
                        "size": 64,
                        "browser_download_url": "https://github.com/Cart042/JMReader/releases/download/v1.0.5/checksums.txt",
                    }
                ],
            },
        ]
        gh_json_path = tmp / "gh-releases.json"
        gh_json_path.write_text(json.dumps(gh_releases), encoding="utf-8")

        # Prior altstore-source.json has verified buildNumber/buildVersion "25" for v1.1.0
        # with an earlier build timestamp (08:00:00Z vs API published_at 08:00:05Z);
        # prior source must still take precedence over API-only entry for v1.1.0!
        prior_source_doc = {
            "name": "JMReader",
            "apps": [
                {
                    "name": "JMReader",
                    "bundleIdentifier": "com.jmcomic.JMReader",
                    "versions": [
                        {
                            "version": "1.1.0",
                            "buildNumber": "25",
                            "buildVersion": "25",
                            "date": "2026-12-15T08:00:00Z",
                            "localizedDescription": "• Speedtest & failover",
                            "downloadURL": "https://github.com/Cart042/JMReader/releases/download/v1.1.0/JMReader-unsigned.ipa",
                            "size": 5400000,
                            "minOSVersion": "17.0",
                        }
                    ],
                }
            ],
        }
        prior_source_path = tmp / "prior-source.json"
        prior_source_path.write_text(json.dumps(prior_source_doc), encoding="utf-8")

        notes_file = tmp / "notes.md"
        notes_file.write_text(raw_md, encoding="utf-8")
        out_path = tmp / "altstore-source.json"

        exit_code = main(
            [
                "--repo",
                "Cart042/JMReader",
                "--tag",
                "v1.2.0",
                "--version",
                "1.2.0",
                "--build-number",
                "42",
                "--ipa-path",
                str(dummy_ipa),
                "--ipa-name",
                "JMReader-unsigned.ipa",
                "--info-plist",
                str(sample_plist),
                "--release-notes-file",
                str(notes_file),
                "--date",
                "2027-01-01T12:00:00.500Z",
                "--existing-source-json",
                str(prior_source_path),
                "--existing-releases-json",
                str(gh_json_path),
                "--output",
                str(out_path),
            ]
        )
        assert exit_code == 0, f"expected exit 0, got {exit_code}"
        doc = json.loads(out_path.read_text(encoding="utf-8"))

        # Top-level source schema checks.
        for key in (
            "name",
            "identifier",
            "subtitle",
            "description",
            "iconURL",
            "tintColor",
            "website",
            "apps",
        ):
            assert key in doc and doc[key], f"missing top-level key: {key}"
        assert doc["website"] == "https://github.com/Cart042/JMReader"
        assert len(doc["apps"]) == 1

        # App schema & appPermissions checks.
        app = doc["apps"][0]
        assert app["name"] == "JMReader"
        assert app["bundleIdentifier"] == "com.jmcomic.JMReader"
        assert app["developerName"] == "Cart042"
        assert app["beta"] is False
        assert app["appPermissions"] == {
            "entitlements": [],
            "privacy": {
                "NSFaceIDUsageDescription": "使用 Face ID 解锁 JMReader。",
                "NSPhotoLibraryAddUsageDescription": "保存漫画图片到系统相册。",
            },
        }
        assert app["version"] == "1.2.0"
        assert app["versionDate"] == "2027-01-01T12:00:00Z"
        assert (
            app["downloadURL"]
            == "https://github.com/Cart042/JMReader/releases/download/v1.2.0/JMReader-unsigned.ipa"
        )
        assert app["size"] == len(dummy_payload)

        # Versions list ordering, SemVer dedup, preserved prior buildNumber/buildVersion,
        # and omitted buildVersion on API-only historical entry (1.0.0).
        versions = app["versions"]
        assert [v["version"] for v in versions] == ["1.2.0", "1.1.0", "1.0.0"], versions
        v0, v1, v2 = versions
        assert v0["buildNumber"] == "42" and v0["buildVersion"] == "42"
        assert v0["size"] == len(dummy_payload)
        assert v0["minOSVersion"] == "17.0"
        assert iso_re.match(v0["date"])
        assert "stale notes" not in v0["localizedDescription"]
        # v1.1.0 preserved real build "25" from --existing-source-json despite newer API timestamp!
        assert v1["buildNumber"] == "25" and v1["buildVersion"] == "25"
        # v1.0.0 came only from GitHub Releases API -> must NOT fabricate buildVersion="1"!
        assert "buildVersion" not in v2 and "buildNumber" not in v2
        for v in versions:
            assert isinstance(v["size"], int) and v["size"] > 0
            assert iso_re.match(v["date"])
            assert v["minOSVersion"] == "17.0"
            assert v["downloadURL"].startswith("https://github.com/Cart042/JMReader/releases/download/")

        # 5. Prerelease tag sets beta=True, default appPermissions fallback works,
        #    and current release stays pinned at index 0 even on backport/hotfix.
        out_path_2 = tmp / "altstore-source-beta.json"
        exit_code_2 = main(
            [
                "--repo",
                "Cart042/JMReader",
                "--tag",
                "v1.1.5-beta.1",
                "--build-number",
                "55",
                "--ipa-path",
                str(dummy_ipa),
                "--release-notes",
                "- Beta preview build",
                "--date",
                "2027-01-10T09:30:00Z",
                "--existing-source-json",
                str(out_path),
                "--output",
                str(out_path_2),
            ]
        )
        assert exit_code_2 == 0
        doc2 = json.loads(out_path_2.read_text(encoding="utf-8"))
        app2 = doc2["apps"][0]
        assert app2["beta"] is True
        assert app2["appPermissions"] == {
            "entitlements": [],
            "privacy": DEFAULT_PRIVACY_PERMISSIONS,
        }
        versions2 = app2["versions"]
        assert [v["version"] for v in versions2] == ["1.1.5-beta.1", "1.2.0", "1.1.0", "1.0.0"]
        assert versions2[0]["buildNumber"] == "55" and versions2[0]["buildVersion"] == "55"
        assert versions2[1]["buildNumber"] == "42" and versions2[1]["buildVersion"] == "42"
        assert versions2[2]["buildNumber"] == "25" and versions2[2]["buildVersion"] == "25"
        assert "buildVersion" not in versions2[3]

        # 6. Graceful handling of malformed existing JSON file & rejection of bare 'v' tag.
        bad_json = tmp / "bad.json"
        bad_json.write_text("{not valid json", encoding="utf-8")
        out_path_3 = tmp / "altstore-source-3.json"
        stderr_buf = io.StringIO()
        with redirect_stderr(stderr_buf):
            exit_code_3 = main(
                [
                    "--tag",
                    "v1.0.1",
                    "--ipa-path",
                    str(dummy_ipa),
                    "--existing-releases-json",
                    str(bad_json),
                    "--output",
                    str(out_path_3),
                ]
            )
        assert exit_code_3 == 0
        assert "warning: failed to parse existing releases JSON" in stderr_buf.getvalue()
        doc3 = json.loads(out_path_3.read_text(encoding="utf-8"))
        assert [v["version"] for v in doc3["apps"][0]["versions"]] == ["1.0.1"]

        bare_v_rejected = False
        err_buf = io.StringIO()
        try:
            with redirect_stderr(err_buf):
                main(["--tag", "v", "--ipa-path", str(dummy_ipa), "--output", str(out_path_3)])
        except SystemExit as exc:
            bare_v_rejected = exc.code != 0
        assert bare_v_rejected, "expected bare '--tag v' to be rejected"

    print("PASS: generate_altstore_source.py self-test succeeded (6/6 suites).")


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if args.self_test:
        run_self_test()
        return 0

    tag = args.tag.strip()
    if tag in ("v", "V"):
        parser.error("invalid bare tag 'v': must include a version number (e.g. v1.2.0)")

    version = (
        normalize_version(args.version)
        if args.version.strip()
        else normalize_version(tag)
    )
    if not version:
        parser.error("either --version or --tag must be provided with a non-empty version")
    if not tag:
        tag = f"v{version}"

    release_notes = args.release_notes
    if args.release_notes_file:
        notes_path = Path(args.release_notes_file)
        if notes_path.is_file():
            file_notes = notes_path.read_text(encoding="utf-8")
            if file_notes.strip():
                release_notes = file_notes

    ipa_size = _resolve_ipa_size(args.ipa_path or None, args.size)
    privacy_permissions = load_privacy_permissions(args.info_plist or None)

    prior_source_versions = load_existing_versions_file(
        args.existing_source_json or None,
        bundle_id=args.bundle_id,
        preferred_ipa_name=args.ipa_name,
        min_os_version=args.min_os_version,
        include_prereleases=args.include_prereleases,
    )
    historical_versions = load_existing_versions_file(
        args.existing_releases_json or None,
        bundle_id=args.bundle_id,
        preferred_ipa_name=args.ipa_name,
        min_os_version=args.min_os_version,
        include_prereleases=args.include_prereleases,
    )

    document = generate_source_document(
        repo=args.repo,
        tag=tag,
        version=version,
        build_number=args.build_number,
        ipa_name=args.ipa_name,
        ipa_size=ipa_size,
        release_notes=release_notes,
        date=args.date or None,
        historical_versions=historical_versions,
        prior_source_versions=prior_source_versions,
        privacy_permissions=privacy_permissions,
        bundle_id=args.bundle_id,
        developer_name=args.developer_name or None,
        min_os_version=args.min_os_version,
        icon_url=args.icon_url or None,
        download_url=args.download_url or None,
    )

    output_path = Path(args.output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(
        json.dumps(document, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
