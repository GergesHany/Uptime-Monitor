#!/usr/bin/env python3
"""Traffic generator for the Uptime Monitor API, to see the observability stack in action.

Standard library only: run it with any Python 3.10+, no virtualenv needed.

Modes:
  normal    browse the status page and API (2xx): fills request-rate/latency panels
  errors    bad requests (404 / 422): shows up as 4xx in API metrics and traces
  outage    adds monitors for unreachable URLs, so the worker sees them DOWN:
            uptime_monitor_up drops to 0, DOWN lines in Loki, alert UptimeMonitorDown fires
  incident  normal + errors mixed, while outage monitors are active

Monitors this script creates are named "loadgen-*" and are deleted on exit (unless --keep).
Based on loadgen/generate_traffic.py in github.com/david-wagih/yt-live-obs-stack.
"""

import argparse
import json
import random
import time
import urllib.error
import urllib.request

BASE_URL_DEFAULT = "http://localhost:8000"

# (method, path, body) with weights: mostly reads, like a real status page.
NORMAL_REQUESTS = [
    (("GET", "/", None), 3),
    (("GET", "/api/monitors", None), 3),
    (("GET", "/partials/monitors", None), 3),
    (("GET", "/healthz", None), 1),
    (("GET", "/readyz", None), 1),
]
ERROR_REQUESTS = [
    (("GET", "/does-not-exist", None), 1),  # 404 unknown route
    (("DELETE", "/api/monitors/999999999", None), 1),  # 404 unknown monitor
    (("POST", "/api/monitors", {"name": "", "url": "not-a-url"}), 1),  # 422 validation
]
# Monitors the worker will report DOWN: DNS failure (fast) and a black-holed IP (times out).
OUTAGE_MONITORS = [
    ("loadgen-dns-failure", "http://loadgen-outage.invalid/"),
    ("loadgen-timeout", "http://10.255.255.1/"),
]


class Client:
    def __init__(self, base_url: str, admin_token: str) -> None:
        self.base_url = base_url.rstrip("/")
        self.headers = {"content-type": "application/json"}
        if admin_token:
            self.headers["authorization"] = f"Bearer {admin_token}"

    def request(self, method: str, path: str, body: dict | None = None, timeout: float = 10.0):
        """Return (status or None if unreachable, seconds taken, parsed JSON body or None)."""
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(
            f"{self.base_url}{path}", data=data, method=method, headers=self.headers
        )
        start = time.monotonic()
        payload = None
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                status = resp.status
                raw = resp.read()
                if resp.headers.get_content_type() == "application/json" and raw:
                    payload = json.loads(raw)
        except urllib.error.HTTPError as exc:
            status = exc.code
        except urllib.error.URLError, TimeoutError:
            status = None
        return status, time.monotonic() - start, payload


def pick(requests: list) -> tuple:
    items, weights = zip(*requests, strict=True)
    return random.choices(items, weights=weights)[0]


def pick_request(mode: str) -> tuple:
    if mode in ("normal", "outage"):
        return pick(NORMAL_REQUESTS)
    if mode == "errors":
        return pick(ERROR_REQUESTS)
    if mode == "incident":
        return pick(NORMAL_REQUESTS) if random.random() < 0.6 else pick(ERROR_REQUESTS)
    raise ValueError(f"unknown mode: {mode}")


def create_outage_monitors(client: Client) -> list[int]:
    ids = []
    for name, url in OUTAGE_MONITORS:
        status, _, payload = client.request("POST", "/api/monitors", {"name": name, "url": url})
        if status == 201 and payload:
            ids.append(payload["id"])
            print(
                f"created monitor #{payload['id']} {name} -> {url} (the worker will mark it DOWN)"
            )
        else:
            print(f"could not create monitor {name}: HTTP {status}")
            if status == 401:
                print("  the API needs an admin token: pass --admin-token")
    return ids


def delete_monitors(client: Client, ids: list[int]) -> None:
    for monitor_id in ids:
        status, _, _ = client.request("DELETE", f"/api/monitors/{monitor_id}")
        print(f"deleted monitor #{monitor_id} (HTTP {status})")


def run(client: Client, mode: str, duration: float | None, rate: float, keep: bool) -> None:
    created = create_outage_monitors(client) if mode in ("outage", "incident") else []
    end_time = time.monotonic() + duration if duration else None
    count = 0
    by_status: dict[str, int] = {}
    try:
        while end_time is None or time.monotonic() < end_time:
            method, path, body = pick_request(mode)
            status, elapsed, _ = client.request(method, path, body)
            count += 1
            key = str(status) if status else "unreachable"
            by_status[key] = by_status.get(key, 0) + 1
            if count % 10 == 0 or status is None or status >= 500:
                print(f"[{count}] {method} {path} -> {key} ({elapsed * 1000:.0f} ms)")
            time.sleep(max(0.0, 1.0 / rate))
    except KeyboardInterrupt:
        print("\nstopped by user")
    finally:
        if created and not keep:
            delete_monitors(client, created)
    summary = ", ".join(f"{k}: {v}" for k, v in sorted(by_status.items()))
    print(f"total requests: {count} ({summary or 'none'})")


def main() -> None:
    parser = argparse.ArgumentParser(description="Traffic generator for Uptime Monitor")
    parser.add_argument("mode", choices=["normal", "errors", "outage", "incident"])
    parser.add_argument("--base-url", default=BASE_URL_DEFAULT)
    parser.add_argument(
        "--duration", type=float, default=None, help="seconds to run; omit to run until Ctrl-C"
    )
    parser.add_argument("--rate", type=float, default=5.0, help="requests per second")
    parser.add_argument(
        "--admin-token", default="", help="needed for outage/incident if UPTIME_ADMIN_TOKEN is set"
    )
    parser.add_argument(
        "--keep", action="store_true", help="keep the loadgen-* monitors after exiting"
    )
    args = parser.parse_args()

    print(f"generating '{args.mode}' traffic against {args.base_url} at {args.rate}/s")
    print("press Ctrl-C to stop")
    run(Client(args.base_url, args.admin_token), args.mode, args.duration, args.rate, args.keep)


if __name__ == "__main__":
    main()
