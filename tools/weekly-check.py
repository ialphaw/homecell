#!/usr/bin/env python3
"""Fetch and summarize Homecell relay diagnostics."""

import argparse
import base64
import hashlib
import hmac
import http.client
import ipaddress
import json
import os
import re
import ssl
import sys
import time
from datetime import datetime
from pathlib import Path
from urllib.parse import quote, urlsplit

CONFIG_PATH = Path.home() / ".config/homecell/weekly.env"
DEFAULT_TOKEN_FILE = Path.home() / ".config/tether-relay/enroll_token"
ROOM_RE = re.compile(r"^[A-Za-z0-9_-]{22}$")
PIN_RE = re.compile(r"^[A-Za-z0-9_-]{43}=?$")
DAY_MS = 24 * 60 * 60 * 1000
MAX_RESPONSE_BYTES = 4 * 1024 * 1024


class CheckError(Exception):
    pass


def read_config(path):
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return {}
    except (OSError, UnicodeError) as exc:
        raise CheckError(f"cannot read config: {exc}") from exc

    values = {}
    for number, line in enumerate(lines, 1):
        text = line.strip()
        if not text or text.startswith("#"):
            continue
        if "=" not in text:
            raise CheckError(f"invalid config line {number}")
        key, value = text.split("=", 1)
        key = key.strip()
        value = value.strip()
        if value[:1] == value[-1:] and value[:1] in ("'", '"'):
            value = value[1:-1]
        if key not in {"RELAY_URL", "ROOM", "ENROLL_TOKEN_FILE"}:
            continue
        values[key] = value
    return values


def relay_parts(relay_url):
    try:
        parts = urlsplit(relay_url)
        port = parts.port
    except ValueError as exc:
        raise CheckError("invalid RELAY_URL") from exc
    if parts.scheme not in ("http", "https") or not parts.hostname or parts.username or parts.password:
        raise CheckError("RELAY_URL must be an http(s) URL without user info")
    if parts.path not in ("", "/") or parts.query:
        raise CheckError("RELAY_URL must be a relay origin without a path or query")

    pin = None
    if parts.fragment:
        if parts.scheme != "https" or not PIN_RE.fullmatch(parts.fragment.removeprefix("sha256=") if parts.fragment.startswith("sha256=") else ""):
            raise CheckError("invalid TLS pin; expected #sha256=<base64url-sha256>")
        try:
            ipaddress.ip_address(parts.hostname)
        except ValueError as exc:
            raise CheckError("pinned URLs must use an IP address") from exc
        pin = parts.fragment.removeprefix("sha256=").rstrip("=")
    elif "#" in relay_url:
        raise CheckError("invalid TLS pin; expected #sha256=<base64url-sha256>")
    return parts, port, pin


def fetch_uploads(relay_url, room, token):
    parts, port, pin = relay_parts(relay_url)
    host = parts.hostname
    request_path = f"/v1/rooms/{quote(room, safe='')}/diag"
    timeout = 15
    if parts.scheme == "https":
        context = ssl._create_unverified_context() if pin else ssl.create_default_context()
        connection = http.client.HTTPSConnection(host, port, context=context, timeout=timeout)
    else:
        if pin:
            raise CheckError("TLS pin requires https")
        connection = http.client.HTTPConnection(host, port, timeout=timeout)

    try:
        connection.connect()
        if pin:
            certificate = connection.sock.getpeercert(binary_form=True)
            actual = base64.urlsafe_b64encode(hashlib.sha256(certificate).digest()).decode("ascii").rstrip("=")
            if not hmac.compare_digest(actual, pin):
                raise CheckError("TLS certificate pin mismatch; refusing diagnostics fetch")
        connection.request("GET", request_path, headers={"Authorization": f"Bearer {token}", "Accept": "application/json"})
        response = connection.getresponse()
        body = response.read(MAX_RESPONSE_BYTES + 1)
        if len(body) > MAX_RESPONSE_BYTES:
            raise CheckError("relay response is too large")
        if response.status != 200:
            detail = body.decode("utf-8", "replace")[:300]
            raise CheckError(f"relay returned HTTP {response.status}: {detail or response.reason}")
    except CheckError:
        raise
    except (OSError, ssl.SSLError, http.client.HTTPException) as exc:
        raise CheckError(f"diagnostics fetch failed: {exc}") from exc
    finally:
        connection.close()

    try:
        result = json.loads(body)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise CheckError("relay returned invalid JSON") from exc
    if not isinstance(result, dict) or not isinstance(result.get("uploads"), list):
        raise CheckError("relay response has no uploads array")
    return result["uploads"]


def required_integer(value, label):
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise CheckError(f"relay returned an invalid {label}")
    return value


def validate_upload(raw):
    if not isinstance(raw, dict):
        raise CheckError("relay returned an invalid upload")
    role = raw.get("role")
    app = raw.get("app")
    if role not in ("phone", "client") or not isinstance(app, str):
        raise CheckError("relay returned an invalid upload")
    received = required_integer(raw.get("received"), "received timestamp")
    sent = required_integer(raw.get("sent"), "sent timestamp")
    entries = raw.get("entries")
    if not isinstance(entries, list):
        raise CheckError("relay returned invalid upload entries")
    checked = []
    for entry in entries:
        if not isinstance(entry, dict):
            raise CheckError("relay returned an invalid diagnostic entry")
        sev, code, msg = entry.get("sev"), entry.get("code"), entry.get("msg")
        if sev not in ("error", "warn") or not isinstance(code, str) or not isinstance(msg, str):
            raise CheckError("relay returned an invalid diagnostic entry")
        first = required_integer(entry.get("first"), "first timestamp")
        last = required_integer(entry.get("t"), "last timestamp")
        count = required_integer(entry.get("n"), "occurrence count")
        if first > last or count < 1:
            raise CheckError("relay returned an invalid diagnostic entry")
        checked.append({"sev": sev, "code": code, "msg": msg, "first": first, "t": last, "n": count})
    return {"role": role, "app": app, "received": received, "sent": sent, "entries": checked}


def local_time(epoch_ms):
    if epoch_ms is None:
        return "Never"
    try:
        return datetime.fromtimestamp(epoch_ms / 1000).astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")
    except (OverflowError, OSError, ValueError) as exc:
        raise CheckError("relay returned an invalid timestamp") from exc


def build_report(raw_uploads, days, now_ms=None):
    now_ms = int(time.time() * 1000) if now_ms is None else now_ms
    cutoff = now_ms - days * DAY_MS
    uploads = [validate_upload(item) for item in raw_uploads]
    recent_entries = []
    devices = []
    stale_count = 0

    for role, name in (("phone", "Android phone"), ("client", "iPhone")):
        role_uploads = [upload for upload in uploads if upload["role"] == role]
        newest = max(role_uploads, key=lambda upload: upload["received"], default=None)
        versions = sorted({upload["app"] for upload in role_uploads if upload["received"] >= cutoff})
        stale = newest is None or now_ms - newest["received"] > 2 * DAY_MS
        if stale:
            stale_count += 1
        devices.append({
            "role": role,
            "device": name,
            "app_versions": versions,
            "last_upload": newest["received"] if newest else None,
            "warning": stale,
        })
        for upload in role_uploads:
            for entry in upload["entries"]:
                if entry["t"] >= cutoff:
                    recent_entries.append(entry)

    groups = {}
    errors = 0
    warnings = stale_count
    for entry in recent_entries:
        group = groups.setdefault(entry["code"], {
            "code": entry["code"], "severity": entry["sev"], "total": 0,
            "first": entry["first"], "last": entry["t"], "samples": [],
        })
        if entry["sev"] == "error":
            group["severity"] = "error"
            errors += entry["n"]
        else:
            warnings += entry["n"]
        group["total"] += entry["n"]
        group["first"] = min(group["first"], entry["first"])
        group["last"] = max(group["last"], entry["t"])
        if entry["msg"] not in group["samples"] and len(group["samples"]) < 3:
            group["samples"].append(entry["msg"])

    problems = sorted(groups.values(), key=lambda item: (0 if item["severity"] == "error" else 1, -item["total"], item["code"]))
    error_label = "error" if errors == 1 else "errors"
    warning_label = "warning" if warnings == 1 else "warnings"
    verdict = "OK: no errors" if errors == 0 and warnings == 0 else f"{errors} {error_label}, {warnings} {warning_label}"
    return {
        "generated": now_ms,
        "days": days,
        "devices": devices,
        "problems": problems,
        "error_count": errors,
        "warning_count": warnings,
        "verdict": verdict,
    }


def markdown_report(report):
    generated = local_time(report["generated"])
    lines = [
        f"# Weekly diagnostics — {datetime.fromtimestamp(report['generated'] / 1000).astimezone().strftime('%Y-%m-%d')}",
        "",
        f"Generated {generated}; window: last {report['days']} days.",
        "",
        "## Devices",
        "",
        "| Device | App version(s) | Last upload |",
        "| --- | --- | --- |",
    ]
    for device in report["devices"]:
        versions = ", ".join(device["app_versions"]) or "No version reported"
        last = local_time(device["last_upload"])
        lines.append(f"| {device['device']} | {versions} | {last} |")
    for device in report["devices"]:
        if not device["warning"]:
            continue
        if device["last_upload"] is None:
            lines.extend(["", f"**WARNING: {device['device']} has never uploaded diagnostics.**"])
        else:
            lines.extend(["", f"**WARNING: {device['device']} has not uploaded diagnostics in more than 2 days.**"])
    lines.extend(["", "## Problems", ""])
    if not report["problems"]:
        lines.append("No problems recorded in this window.")
    else:
        for problem in report["problems"]:
            lines.extend([
                f"### {problem['severity'].upper()} — `{problem['code']}`",
                f"- Total occurrences (n): {problem['total']}",
                f"- First seen: {local_time(problem['first'])}",
                f"- Last seen: {local_time(problem['last'])}",
            ])
            if problem["samples"]:
                lines.append("- Sample messages:")
                lines.extend(f"  - {message.replace('|', '\\|').replace(chr(10), ' ')}" for message in problem["samples"])
            lines.append("")
    lines.extend(["", f"**{report['verdict']}**", ""])
    return "\n".join(lines)


def parse_args():
    parser = argparse.ArgumentParser(description="Check Homecell relay diagnostics for the past week.")
    parser.add_argument("--relay", help="relay base URL (overrides RELAY_URL)")
    parser.add_argument("--room", help="paired room id (overrides ROOM)")
    parser.add_argument("--days", type=int, default=7, help="report window in days (default: 7)")
    parser.add_argument("--json", action="store_true", help="print structured JSON instead of Markdown")
    parser.add_argument("--write", action="store_true", help="save Markdown under reports/weekly-<date>.md")
    return parser.parse_args()


def main():
    args = parse_args()
    if args.days < 1:
        print("weekly-check: --days must be at least 1", file=sys.stderr)
        return 2
    try:
        config = read_config(CONFIG_PATH)
        relay_url = args.relay or config.get("RELAY_URL")
        room = args.room or config.get("ROOM")
        token_path = Path(os.path.expanduser(config.get("ENROLL_TOKEN_FILE", str(DEFAULT_TOKEN_FILE))))
        if not relay_url or not room:
            raise CheckError(f"set RELAY_URL and ROOM in {CONFIG_PATH} or pass --relay and --room")
        if not ROOM_RE.fullmatch(room):
            raise CheckError("ROOM must be a 22-character room id")
        try:
            token = token_path.read_text(encoding="utf-8").strip()
        except (OSError, UnicodeError) as exc:
            raise CheckError(f"cannot read enrollment token file: {exc}") from exc
        if not token:
            raise CheckError("enrollment token file is empty")

        uploads = fetch_uploads(relay_url, room, token)
        report = build_report(uploads, args.days)
        markdown = markdown_report(report)
        if args.write:
            today = datetime.fromtimestamp(report["generated"] / 1000).astimezone().strftime("%Y-%m-%d")
            report_dir = Path(__file__).resolve().parents[1] / "reports"
            try:
                report_dir.mkdir(parents=True, exist_ok=True)
                (report_dir / f"weekly-{today}.md").write_text(markdown, encoding="utf-8")
            except OSError as exc:
                raise CheckError(f"cannot write weekly report: {exc}") from exc
        if args.json:
            print(json.dumps(report, ensure_ascii=False, indent=2))
        else:
            print(markdown, end="")
        return 1 if report["error_count"] else 0
    except CheckError as exc:
        print(f"weekly-check: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
