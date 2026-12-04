#!/usr/bin/env python3
"""Scan the demo images ahead of Central's backlog so the CVE data the
ACS module needs exists before a learner reaches it.

Deliberately simple: every round, re-request scans for the demo images
that are registered but not yet scanned, until the sentinel (the
log4shell image reporting CVE-2021-44228) is confirmed or the total
bound expires. There is no attempt to detect when the matcher finishes
its one-time vulnerability-database import: scan requests that arrive
while it is still importing are dropped harmlessly, and the first round
after the import completes finishes the job, so re-requesting on a
timer is sufficient and robust against every ordering of registration,
matcher load, and dropped enrichments. On a warm cluster the first
round confirms the sentinel in seconds.

Environment: PASSWORD (Central admin password), CENTRAL_HOST,
TOTAL_TIMEOUT (bound for the whole loop, seconds; default 3600) and
ROUND_INTERVAL (seconds between rounds; default 300). Prints one
status line per round and ends with SENTINEL_CONFIRMED or
SENTINEL_PENDING. A timeout is a fallback to the module script's
validated path, never a failure.
"""
import base64
import json
import os
import ssl
import sys
import time
import urllib.request

password = os.environ["PASSWORD"]
host = os.environ["CENTRAL_HOST"]
total_timeout = int(os.environ.get("TOTAL_TIMEOUT", "3600"))
round_interval = int(os.environ.get("ROUND_INTERVAL", "300"))
ctx = ssl._create_unverified_context()
auth = base64.b64encode(f"admin:{password}".encode()).decode()

DEMO_IMAGES = [
    "quay.io/mfoster/apache-struts:0.1.0",
    "quay.io/mfoster/dvwa:0.1.0",
    "quay.io/mfoster/emojivoto-emoji-svc:0.1.0",
    "quay.io/mfoster/emojivoto-voting-svc:0.1.0",
    "quay.io/mfoster/emojivoto-web:0.1.0",
    "quay.io/mfoster/log4shell:0.1.0",
    "quay.io/mfoster/webgoat:0.1.0",
    "quay.io/skupper/patient-portal-database",
    "quay.io/skupper/patient-portal-frontend:latest",
    "quay.io/skupper/patient-portal-payment-processor",
    "registry.access.redhat.com/ubi9/ubi:latest",
]


def api(path, data=None):
    req = urllib.request.Request(
        f"https://{host}{path}",
        data=json.dumps(data).encode() if data else None,
        headers={"Authorization": f"Basic {auth}", "Content-Type": "application/json"},
        method="POST" if data else "GET")
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        body = resp.read().decode()
        return json.loads(body) if body else {}


def images():
    return api("/v1/images?pagination.limit=1000").get("images", [])


def scanned_count(items):
    return sum(1 for i in items if (i.get("scan") or {}).get("components"))


def find(items, image_name):
    for item in items:
        name = item.get("name")
        full = name.get("fullName") if isinstance(name, dict) else str(name)
        if full == image_name or full.startswith(image_name):
            return item
    return None


def sentinel_confirmed(items):
    item = find(items, "quay.io/mfoster/log4shell:0.1.0")
    if not item:
        return False
    scan = (api(f"/v1/images/{item['id']}").get("scan") or {})
    cves = [v.get("cve") for c in (scan.get("components") or [])
            for v in (c.get("vulns") or [])]
    return "CVE-2021-44228" in cves


deadline = time.time() + total_timeout
round_no = 0
while time.time() < deadline:
    round_no += 1
    try:
        current = images()
    except Exception as exc:
        print(f"round {round_no}: Central API error ({exc.__class__.__name__}); retrying")
        time.sleep(round_interval)
        continue

    nudged = failed = missing = done = 0
    for image_name in DEMO_IMAGES:
        try:
            item = find(current, image_name)
            if not item:
                missing += 1  # not registered yet; Sensor picks it up
                continue
            scan = (api(f"/v1/images/{item['id']}").get("scan") or {})
            if scan.get("components"):
                done += 1  # already scanned
                continue
            api("/v1/images/scan", {"imageName": image_name, "force": True})
            nudged += 1
        except Exception as exc:
            # One slow or hanging scan request (observed: registry
            # metadata fetches stalling past the HTTP timeout) must
            # not lose the rest of the round.
            failed += 1
            print(f"NUDGE_FAILED {image_name}: {exc.__class__.__name__}")

    try:
        if sentinel_confirmed(current):
            print(f"round {round_no}: scanned={scanned_count(current)}, "
                  f"nudged={nudged}, missing={missing}, failed={failed}")
            print("SENTINEL_CONFIRMED")
            sys.exit(0)
    except Exception:
        pass  # transient API error; the next round re-checks

    print(f"round {round_no}: scanned={scanned_count(current)}, "
          f"nudged={nudged}, missing={missing}, failed={failed}")
    time.sleep(round_interval)
print("SENTINEL_PENDING")
