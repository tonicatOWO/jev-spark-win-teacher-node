import argparse
import hashlib
import http.client
import json
import re
import socket
import sqlite3
import sys
import threading
import time
from contextlib import closing
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import urlsplit
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from proxy import API_VERSION, CASE_ID, LABELS, MAX_TEXT, load_object

REQUEST_TIMEOUT = 195
DISPATCH_RESERVE = REQUEST_TIMEOUT + 15
HEX = re.compile(r"[0-9a-f]{64}")


class Pause(Exception):
    pass


def worker_url(value):
    url = urlsplit(value)
    if (url.scheme != "https" or url.port != 8443 or not url.hostname
            or not re.fullmatch(r"[a-z0-9-]+\.[a-z0-9-]+\.ts\.net", url.hostname)
            or url.username is not None or url.password is not None
            or url.path not in ("", "/") or url.query or url.fragment):
        raise Pause("expected HTTPS worker MagicDNS URL on TCP 8443")
    return url.hostname


def request(host, route, payload=None, dispatch_check=None):
    timeout = 10 if payload is None else REQUEST_TIMEOUT
    deadline = time.monotonic() + timeout
    connection = http.client.HTTPSConnection(host, 8443, timeout=timeout)
    try:
        connection.connect()
        if dispatch_check:
            dispatch_check()
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise Pause("worker request timed out before dispatch")
        stream = connection.sock

        def expire():
            try:
                stream.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

        timer = threading.Timer(remaining, expire)
        timer.daemon = True
        timer.start()
        try:
            if payload is None:
                connection.request("GET", route)
            else:
                connection.request("POST", route, json.dumps(payload).encode("ascii"),
                                   {"Content-Type": "application/json"})
            with connection.getresponse() as response:
                if response.status != 200 and not (route == "/diagnostics" and response.status == 503):
                    raise Pause(f"worker returned HTTP {response.status}; check private diagnostics")
                body = response.read(16385)
                if len(body) > 16384 or time.monotonic() >= deadline:
                    raise Pause("oversized response or worker request timed out")
                return load_object(body.decode("utf-8"))
        finally:
            timer.cancel()
    except (ValueError, OSError, http.client.HTTPException, RecursionError):
        raise Pause("worker connection, TLS, timeout or JSON failure") from None
    finally:
        connection.close()


def expected_identity(reply, args):
    if (type(reply.get("api_version")) is not int or reply["api_version"] != API_VERSION
            or reply.get("model") != args.model or reply.get("model_digest") != args.digest):
        raise Pause("worker API version, model, or exact digest differs from approval")


def approved_rows(path, expected_hash):
    with path.open("rb") as source:
        data = source.read(50 * 1024 * 1024 + 1)
    if len(data) > 50 * 1024 * 1024 or hashlib.sha256(data).hexdigest() != expected_hash:
        raise Pause("approved input SHA-256 mismatch or input larger than 50 MiB")
    rows, seen = [], set()
    for number, line in enumerate(data.decode("utf-8").removesuffix("\n").split("\n"), 1):
        try:
            row = load_object(line)
            case_id, text = row.get("case_id"), row.get("text")
            if (row.keys() != {"case_id", "text"} or not isinstance(case_id, str)
                    or not CASE_ID.fullmatch(case_id) or case_id in seen or not isinstance(text, str)
                    or not text.strip() or len(text.encode("utf-8")) > MAX_TEXT):
                raise ValueError
        except (ValueError, RecursionError):
            raise Pause(f"invalid or duplicate item on input line {number}") from None
        rows.append(row)
        seen.add(case_id)
    if not rows:
        raise Pause("empty input")
    return rows


def active_window(start_value, end_value, zone_name, now):
    zone = ZoneInfo(zone_name)
    start, end = (datetime.fromisoformat(value) for value in (start_value, end_value))
    for point in (start, end):
        if point.utcoffset() is None or point.utcoffset() != point.astimezone(zone).utcoffset():
            raise Pause("window needs explicit offsets matching the approved IANA timezone")
    if not timedelta(0) < end - start <= timedelta(hours=3, minutes=30):
        raise Pause("window duration must be positive and at most 3.5 hours")
    day = start.astimezone(zone).date()
    while day <= end.astimezone(zone).date():
        for fold in (0, 1):
            cutoff = datetime(day.year, day.month, day.day, 2, tzinfo=zone, fold=fold).astimezone(timezone.utc)
            if start < cutoff < end:
                raise Pause("owner window crosses local 02:00")
        day += timedelta(days=1)
    if not start <= now < end:
        raise Pause("current time is outside the approved window")
    return end


def run_batch(args, host):
    if not args.owner_confirmed:
        raise Pause("explicit owner-approved window and input required (--owner-confirmed)")
    for value in (args.input_sha256, args.digest):
        if not HEX.fullmatch(value):
            raise Pause("expected full lowercase SHA-256 values")
    rows = approved_rows(args.input, args.input_sha256)
    identity = json.dumps([host, args.input_sha256, API_VERSION, args.model, args.digest, args.ollama_version])
    end = active_window(args.start, args.end, args.zone, datetime.now(timezone.utc))
    start = datetime.fromisoformat(args.start)
    monotonic_end = time.monotonic() + (end - datetime.now(timezone.utc)).total_seconds()

    def check_dispatch():
        now = datetime.now(timezone.utc)
        if (now < start or (end - now).total_seconds() < DISPATCH_RESERVE
                or monotonic_end - time.monotonic() < DISPATCH_RESERVE):
            raise Pause("window reserve reached; checkpoint retained")

    if args.db.resolve() == args.input.resolve():
        raise Pause("checkpoint path must differ from approved input")
    with closing(sqlite3.connect(args.db, timeout=0, isolation_level=None)) as db:
        db.execute("CREATE TABLE IF NOT EXISTS batch (id INTEGER PRIMARY KEY CHECK(id = 1), identity TEXT NOT NULL)")
        db.execute("CREATE TABLE IF NOT EXISTS results (case_id TEXT PRIMARY KEY, label TEXT NOT NULL)")
        db.execute("BEGIN IMMEDIATE")
        db.execute("INSERT OR IGNORE INTO batch VALUES (1, ?)", (identity,))
        if db.execute("SELECT identity FROM batch WHERE id = 1").fetchone() != (identity,):
            raise Pause("checkpoint belongs to a different input, worker, model or version")
        db.commit()
        state = request(host, "/health")
        expected_identity(state, args)
        if state.get("status") != "ok" or state.get("ollama_version") != args.ollama_version:
            raise Pause("worker health or pinned Ollama version mismatch")
        for index, row in enumerate(rows, 1):
            db.execute("BEGIN IMMEDIATE")
            if db.execute("SELECT 1 FROM results WHERE case_id = ?", (row["case_id"],)).fetchone():
                db.commit()
                continue
            check_dispatch()
            reply = request(host, "/classify", row, check_dispatch)
            expected_identity(reply, args)
            if (reply.keys() != {"case_id", "label", "model", "model_digest", "api_version"}
                    or reply.get("case_id") != row["case_id"] or reply.get("label") not in LABELS):
                raise Pause(f"invalid classification for item {index}")
            db.execute("INSERT INTO results VALUES (?, ?)", (row["case_id"], reply["label"]))
            db.commit()
            print(f"Completed {index}/{len(rows)}", flush=True)
        print(f"Batch checkpoint complete: {len(rows)} items")


def main():
    parser = argparse.ArgumentParser(description="Private teacher controller")
    sub = parser.add_subparsers(dest="action", required=True)
    for cmd in ("status", "run"):
        command = sub.add_parser(cmd)
        command.add_argument("--url", required=True)
        command.add_argument("--model", choices=("qwen3:8b", "qwen3.5:4b"), default="qwen3:8b")
        command.add_argument("--digest", required=True)
        command.add_argument("--ollama-version", required=True)
    command = sub.choices["run"]
    for flag, kind in (("input", Path), ("db", Path), ("input-sha256", str), ("start", str), ("end", str), ("zone", str)):
        command.add_argument(f"--{flag}", required=True, type=kind)
    command.add_argument("--owner-confirmed", action="store_true")
    try:
        args = parser.parse_args()
        if not HEX.fullmatch(args.digest):
            raise Pause("expected full lowercase model SHA-256")
        host = worker_url(args.url)
        if args.action == "run":
            run_batch(args, host)
        else:
            state = request(host, "/diagnostics")
            expected_identity(state, args)
            if state.get("ollama_version") != args.ollama_version:
                raise Pause("Ollama version mismatch")
            print(json.dumps(state, indent=2))
            if state.get("status") != "ok":
                raise Pause("worker diagnostics report unavailable")
    except Pause as error:
        print(f"Paused: {error}", file=sys.stderr)
        return 1
    except (ValueError, OSError, sqlite3.Error, ZoneInfoNotFoundError, KeyboardInterrupt):
        print("Paused: check input encoding, window, checkpoint, or concurrent controller.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
