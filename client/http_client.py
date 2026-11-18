"""Send file requests and log backend zones for load-balancer experiments."""

import argparse
import csv
from datetime import datetime, timezone
import http.client
import json
import math
from pathlib import Path
import random
import signal
import time
from urllib.parse import quote


FIELDS = ["request_id", "timestamp", "completed_at", "method", "path",
          "status_code", "zone", "latency_ms", "error"]


def send_request(args, filename):
    """Use a fresh connection, with no retries or redirects hiding failures."""
    parts = [part.strip("/") for part in (args.bucket, args.webdir)
             if part and part.lower() != "none"]
    prefix = "/" + "/".join(parts)
    path = prefix.rstrip("/") + "/"
    headers = {"Connection": "close"}
    if args.country:
        headers["X-country"] = args.country
    body = None
    if args.method == "POST":
        body = json.dumps({"filename": filename}).encode("utf-8")
        headers["Content-Type"] = "application/json"
    else:
        path += quote(filename, safe="/")
    connection_class = (http.client.HTTPSConnection if args.ssl
                        else http.client.HTTPConnection)
    connection = connection_class(args.domain, args.port, timeout=args.timeout)
    record = dict.fromkeys(FIELDS, "")
    record.update(timestamp=datetime.now(timezone.utc).isoformat(),
                  method=args.method, path=path)
    started = time.monotonic()
    try:
        connection.request(args.method, path, body=body, headers=headers)
        response = connection.getresponse()
        record["status_code"] = response.status
        record["zone"] = response.getheader("X-Server-Zone", "")
        if not 200 <= response.status < 300:
            record["error"] = f"HTTP {response.status}"
        # Drain the response without keeping entire files in memory.
        while response.read(65536):
            pass
    except (OSError, http.client.HTTPException) as exc:
        record["error"] = f"{type(exc).__name__}: {exc}"
    finally:
        connection.close()
    record["latency_ms"] = round((time.monotonic() - started) * 1000, 3)
    record["completed_at"] = datetime.now(timezone.utc).isoformat()
    return record


def positive_float(value):
    value = float(value)
    if not math.isfinite(value) or value <= 0:
        raise argparse.ArgumentTypeError("must be a finite positive number")
    return value


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-d", "--domain", required=True, help="Host or IP, without scheme/path")
    parser.add_argument("-p", "--port", type=int, default=8080)
    parser.add_argument("-b", "--bucket", default="none")
    parser.add_argument("-w", "--webdir", default="none")
    parser.add_argument("-s", "--ssl", action="store_true", help="Use HTTPS")
    parser.add_argument("-n", "--num_requests", type=int, default=60,
                        help="Request count; 0 runs until Ctrl+C (default: 60)")
    files = parser.add_mutually_exclusive_group(required=True)
    files.add_argument("--filename", help="Existing file, e.g. 8069.html")
    files.add_argument("-i", "--index", type=int, help="Choose random files from 0.html through INDEX.html")
    parser.add_argument("-r", "--random", type=int, default=42, help="Random seed")
    parser.add_argument("-t", "--timeout", type=positive_float, default=2.0,
                        help="Socket timeout in seconds (default: 2)")
    parser.add_argument("--interval", type=positive_float, default=1.0,
                        help="Minimum interval between request starts (default: 1)")
    parser.add_argument("--method", choices=["GET", "POST"], default="GET")
    parser.add_argument("--country", help="Optional X-country request header")
    parser.add_argument("--output", type=Path, required=True, help="New CSV file; never overwrite an experiment")
    args = parser.parse_args(argv)
    if args.num_requests < 0 or (args.index is not None and args.index < 0):
        parser.error("request count and index must be non-negative")
    if not 1 <= args.port <= 65535:
        parser.error("port must be between 1 and 65535")
    if any(c in args.domain for c in "/\r\n") or not args.domain.strip():
        parser.error("domain must be a host or IP without scheme/path")
    if args.filename is not None and not args.filename.strip():
        parser.error("filename cannot be empty")
    if args.country and any(c in args.country for c in "\r\n"):
        parser.error("country cannot contain newlines")
    return args


def main():
    args = parse_args()
    rng = random.Random(args.random)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    stopping = False

    def stop(signum, frame):
        nonlocal stopping
        stopping = True

    # Finish and flush the current request before exiting on Ctrl+C or SIGTERM.
    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)
    with args.output.open("x", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=FIELDS)
        writer.writeheader()
        handle.flush()
        request_id = 0
        next_start = time.monotonic()
        while not stopping and (args.num_requests == 0 or request_id < args.num_requests):
            while not stopping and time.monotonic() < next_start:
                time.sleep(min(0.1, max(0, next_start - time.monotonic())))
            if stopping:
                break
            started = time.monotonic()
            filename = (args.filename if args.filename is not None
                        else f"{rng.randint(0, args.index)}.html")
            record = send_request(args, filename)
            request_id += 1
            record["request_id"] = request_id
            writer.writerow(record)
            handle.flush()
            print(f"{record['timestamp']} #{request_id} {record['method']} {record['path']} "
                  f"status={record['status_code'] or '-'} zone={record['zone'] or '-'} "
                  f"latency_ms={record['latency_ms']} error={record['error'] or '-'}",
                  flush=True)
            # Slow requests reduce the rate; never send catch-up bursts.
            next_start = max(started + args.interval, time.monotonic())


if __name__ == "__main__":
    main()
