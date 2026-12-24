#!/usr/bin/env python3
"""Smart municipal kiosk (Lecture 11, three IoT layers). Standard library only.

  export KIOSK_KEY=...           # see the guide: read from SSM
  python3 scripts/kiosk_simulator.py --url https://iac.cloudcourseaast221004061.dpdns.org
"""
import argparse
import hashlib
import hmac
import json
import os
import time
import urllib.error
import urllib.request

QUEUE = "kiosk_offline_queue.jsonl"
UA = "p5-municipal-kiosk/1.0"


def call(url, payload, key=None):
    body = json.dumps(payload).encode()
    headers = {"Content-Type": "application/json", "User-Agent": UA}
    if key:
        stamp = str(int(time.time()))
        headers["X-Kiosk-Time"] = stamp
        headers["X-Kiosk-Signature"] = hmac.new(key.encode(), stamp.encode() + b"." + body,
                                                hashlib.sha256).hexdigest()
    with urllib.request.urlopen(urllib.request.Request(url, body, headers), timeout=10) as r:
        return json.load(r)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--url", required=True)
    p.add_argument("--kiosk-id", default="cairo-kiosk-01")
    p.add_argument("--certificate", help="existing certificate id; default: issue a mock one")
    p.add_argument("--offline", action="store_true", help="pretend the network is down: buffer the taps")
    a = p.parse_args()
    key = os.environ.get("KIOSK_KEY") or p.error("set KIOSK_KEY first")
    base = a.url.rstrip("/")

    taps = []
    if os.path.exists(QUEUE) and not a.offline:
        with open(QUEUE) as f:
            taps = [json.loads(line) for line in f if line.strip()]
        print(f"[transport]   replaying {len(taps)} buffered tap(s)")
    cert = a.certificate
    if not cert and a.offline:
        p.error("--offline needs --certificate")
    if not cert:
        cert = call(base + "/requests", {"full_name": "Kiosk Test", "national_id": "29901011234567",
                                         "service": "digital-id"})["id"]
        print(f"[setup]       issued mock certificate {cert}")
    for kind in ("NFC", "QR"):
        taps.append({"kiosk_id": a.kiosk_id, "tap_type": kind, "certificate_id": cert,
                     "read_at": int(time.time())})
        print(f"[sensing]     {kind} tap read on {a.kiosk_id}")
    waiting = []
    for tap in taps:
        try:
            if a.offline:
                raise urllib.error.URLError("offline mode")
            print("[application]", json.dumps(call(base + "/api/kiosk/verify", tap, key)))
        except urllib.error.HTTPError as e:
            print(f"[transport]   server refused the tap: HTTP {e.code}")
        except OSError as e:
            print(f"[transport]   no connection ({e}); tap buffered on the kiosk")
            waiting.append(tap)
    with open(QUEUE, "w") as f:
        f.writelines(json.dumps(t) + "\n" for t in waiting)


if __name__ == "__main__":
    main()
