#!/usr/bin/env python3
"""Nudge the demo image scans ahead of Central's cluster-wide backlog and
confirm the sentinel CVE data the module's wait polls for.

Environment: PASSWORD (Central admin password), CENTRAL_HOST, and
CONFIRM_TIMEOUT (seconds). Enrichments that failed while the matcher's
vulnerability database was importing are dropped, not retried, so images
that registered during the import need their scans re-requested. Prints
NUDGED <n> of <total> and SENTINEL_CONFIRMED or SENTINEL_PENDING.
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
confirm_timeout = int(os.environ.get("CONFIRM_TIMEOUT", "600"))
ctx = ssl._create_unverified_context()
auth = base64.b64encode(f"admin:{password}".encode()).decode()


def api(path, data=None):
    req = urllib.request.Request(
        f"https://{host}{path}",
        data=json.dumps(data).encode() if data else None,
        headers={"Authorization": f"Basic {auth}", "Content-Type": "application/json"},
        method="POST" if data else "GET")
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        body = resp.read().decode()
        return json.loads(body) if body else {}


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


def find(items, image_name):
    for item in items:
        name = item.get("name")
        full = name.get("fullName") if isinstance(name, dict) else str(name)
        if full == image_name or full.startswith(image_name):
            return item
    return None


def sentinel_confirmed():
    items = api("/v1/images?pagination.limit=1000").get("images", [])
    item = next((i for i in items if "log4shell" in str(i.get("name")).lower()), None)
    if not item:
        return False
    scan = (api(f"/v1/images/{item['id']}").get("scan") or {})
    cves = [v.get("cve") for c in (scan.get("components") or [])
            for v in (c.get("vulns") or [])]
    return "CVE-2021-44228" in cves


images = api("/v1/images?pagination.limit=1000").get("images", [])
nudged = 0
failed = 0
for image_name in DEMO_IMAGES:
    try:
        item = find(images, image_name)
        if not item:
            continue  # not registered yet; the module script nudges later
        scan = (api(f"/v1/images/{item['id']}").get("scan") or {})
        if scan.get("components"):
            continue  # already scanned
        api("/v1/images/scan", {"imageName": image_name, "force": True})
        nudged += 1
    except Exception as exc:
        # One slow or hanging scan request (observed: registry metadata
        # fetches stalling past the HTTP timeout) must not lose the rest.
        failed += 1
        print(f"NUDGE_FAILED {image_name}: {exc.__class__.__name__}")
print(f"NUDGED {nudged} of {len(DEMO_IMAGES)} demo images"
      + (f" ({failed} failed)" if failed else ""))

deadline = time.time() + confirm_timeout
while time.time() < deadline:
    try:
        if sentinel_confirmed():
            print("SENTINEL_CONFIRMED")
            sys.exit(0)
    except Exception:
        pass  # transient API errors; keep polling
    time.sleep(15)
print("SENTINEL_PENDING")
