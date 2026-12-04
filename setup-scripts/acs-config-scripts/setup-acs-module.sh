#!/usr/bin/env bash
#
# Setup for the OpenShift Ops Day ACS module.
#
# Deploys the workshop workloads, then configures the RHACS 5 pieces that
# module uses:
#   - file activity monitoring and a deployment file-activity policy
#   - the ACS MCP server, and Lightspeed wiring when OLSConfig already exists
#   - Lightspeed-assisted risk enrichment (Central query access, a Central-only
#     network policy, and ROX_LIGHTSPEED_ENDPOINT)
#
# Does not enable init-container policy evaluation.
#
# Re-run after the Lightspeed module if the first run reports that OLSConfig
# or the Lightspeed operator was missing. Workloads and RHACS settings that
# are already in place are left alone.
#
# Usage (from a bastion that is already logged in with oc; the full run
# also needs ~/demo-applications cloned -- the module's setup step does
# this):
#   ./setup-scripts/acs-config-scripts/setup-acs-module.sh
#
# Pass --mcp-only to skip workload deployment and FAM/policy setup and only
# run the MCP/Lightspeed registration step. Use this for the "register MCP
# after completing the Lightspeed module" case instead of a full re-run --
# a full re-run re-applies the workload manifests, which re-triggers Sensor's
# image-scan backlog for those deployments even though nothing changed.
#   ./setup-scripts/acs-config-scripts/setup-acs-module.sh --mcp-only

set -euo pipefail

# Only needed when deploying workloads. --mcp-only never touches these
# manifests, so the existence check lives in deploy_workloads instead of at
# the top of the script (the module's Lightspeed section runs --mcp-only on
# bastions where the clone may not exist).
readonly ROOT="${DEMO_APPLICATIONS_ROOT:-${HOME}/demo-applications}"

readonly MCP_NAMESPACE="rhacs-mcp"
readonly MCP_DEPLOYMENT="stackrox-mcp"
readonly LIGHTSPEED_NAMESPACE="openshift-lightspeed"
readonly LIGHTSPEED_SECRET="acs-mcp-api-token"
# Exported because the Python helpers read them from the environment.
# A prefix assignment (NAME="${NAME}" cmd) fails when the variable is readonly.
declare -rx TOKEN_NAME="ols-mcp-integration"

ACS_NS=""
CENTRAL_NAME=""
SECURED_NAME=""
LIGHTSPEED_STATUS=""
# Documented RHACS 5.0 default. Empty leaves Central unchanged.
RISK_ENRICHMENT_ENDPOINT=""

info() { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

TOKEN_FILE=""
cleanup() {
  [[ -n "${TOKEN_FILE}" ]] && rm -f "${TOKEN_FILE}"
}
trap cleanup EXIT

# oc rejects a non-seekable --patch-file on some versions, so write a temp file.
merge_patch() {
  local file rc=0
  file="$(mktemp)"
  cat > "${file}"
  oc patch "$@" --type=merge --patch-file="${file}" >/dev/null || rc=$?
  rm -f "${file}"
  return "${rc}"
}

require_tools() {
  local missing=()
  local cmd
  for cmd in oc python3 curl; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if ((${#missing[@]} > 0)); then
    die "Missing required commands: ${missing[*]}"
  fi
  oc whoami >/dev/null 2>&1 || die "Not logged in to OpenShift. Run oc login, then re-run this script."
}

apply_path() {
  local path="$1"
  if [[ -d "${path}" ]]; then
    oc apply -f "${path}" --recursive
  else
    oc apply -f "${path}"
  fi
}

deploy_workloads() {
  local rel
  [[ -d "${ROOT}" ]] \
    || die "${ROOT} not found. Clone https://github.com/mfosterrox/demo-applications.git first (the module's setup step does this), or set DEMO_APPLICATIONS_ROOT."
  info "Deploying workshop workloads..."
  local -a paths=(
    k8s-deployment-manifests/-namespaces/namespace-emojivoto.yaml
    k8s-deployment-manifests/-namespaces/namespace-apache-struts.yaml
    k8s-deployment-manifests/-namespaces/namespace-dvwa.yaml
    k8s-deployment-manifests/-namespaces/namespace-log4shell.yaml
    k8s-deployment-manifests/-namespaces/namespace-webgoat.yaml
    k8s-deployment-manifests/-namespaces/namespace-patient-portal.yaml
    k8s-deployment-manifests/emojivoto
    k8s-deployment-manifests/apache-struts
    k8s-deployment-manifests/dvwa
    k8s-deployment-manifests/log4shell
    k8s-deployment-manifests/webgoat
    k8s-deployment-manifests/acs-fam-demo
    skupper-demo
  )
  for rel in "${paths[@]}"; do
    [[ -e "${ROOT}/${rel}" ]] || die "Missing ${rel} under ${ROOT}"
    apply_path "${ROOT}/${rel}"
  done
}

detect_acs() {
  if oc get central -n stackrox >/dev/null 2>&1; then
    ACS_NS="stackrox"
  else
    ACS_NS="$(oc get central -A -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)"
  fi
  [[ -n "${ACS_NS}" ]] || die "No Central resource found. Install RHACS, then re-run this script."
  CENTRAL_NAME="$(oc get central -n "${ACS_NS}" -o jsonpath='{.items[0].metadata.name}')"
  SECURED_NAME="$(oc get securedcluster -n "${ACS_NS}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  [[ -n "${SECURED_NAME}" ]] || die "No SecuredCluster resource found in ${ACS_NS}."
  info "Central: ${ACS_NS}/${CENTRAL_NAME}"
  info "Secured cluster: ${ACS_NS}/${SECURED_NAME}"
}

# Read a live object, merge file-activity monitoring and the Lightspeed
# endpoint, and patch only when the object would change.
patch_stackrox_cr() {
  local kind="$1"
  local name="$2"
  local enable_fam="$3"
  local lightspeed_endpoint="${4:-}"
  local scanner_v4_bump="${5:-false}"
  local result
  result="$(
    oc get "$kind" "$name" -n "${ACS_NS}" -o json | \
      ENABLE_FAM="${enable_fam}" LIGHTSPEED_ENDPOINT="${lightspeed_endpoint}" SCANNER_V4_BUMP="${scanner_v4_bump}" python3 -c '
import json, os, sys
doc = json.load(sys.stdin)
spec = doc.setdefault("spec", {})
patch = {"spec": {}}
changed = False

updates = {}
endpoint = os.environ.get("LIGHTSPEED_ENDPOINT", "")
if endpoint:
    updates["ROX_LIGHTSPEED_ENDPOINT"] = endpoint
if updates:
    customize = spec.get("customize") or {}
    env = list(customize.get("envVars") or [])
    by_name = {item.get("name"): item for item in env if isinstance(item, dict)}
    for key, value in updates.items():
        current = by_name.get(key)
        if current is None:
            env.append({"name": key, "value": value})
            changed = True
        elif current.get("value") != value:
            current["value"] = value
            changed = True
    patch["spec"]["customize"] = {"envVars": env}

if os.environ.get("ENABLE_FAM") == "true":
    per_node = spec.get("perNode") or {}
    fam = (per_node.get("fileActivityMonitoring") or {})
    if fam.get("mode") != "Enabled":
        changed = True
    patch["spec"]["perNode"] = {"fileActivityMonitoring": {"mode": "Enabled"}}

if os.environ.get("SCANNER_V4_BUMP") == "true":
    def to_mi(v):
        v = str(v or "").strip()
        if v.endswith("Gi"):
            return int(float(v[:-2])) * 1024
        if v.endswith("Mi"):
            return int(float(v[:-2]))
        if v.endswith("Ki"):
            return int(float(v[:-2])) // 1024
        try:
            return int(float(v))
        except ValueError:
            return 0
    sv4 = json.loads(json.dumps(spec.get("scannerV4") or {}))
    sv4_changed = False
    # scanner-v4-db OOMKills at the default 2Gi while Postgres loads the
    # CVE database on first connect (peak measured at 3520Mi; 4Gi verified
    # stable). This is a safety net for clusters deployed before the role
    # template carried the raised value -- on current clusters it is a
    # no-op. The indexer is deliberately NOT bumped: its measured peak
    # during a full cold-cluster drain is ~322Mi against the 2Gi limit,
    # and any scannerV4 CR change makes the operator re-render the whole
    # scanner-v4 family, which resets the matcher one-time vulnerability
    # database import (~30 minutes, blocks all scans). Do not add indexer
    # resources here.
    for comp, new_lim, new_req in (("db", "4Gi", "2Gi"),):
        cur = sv4.get(comp) or {}
        res = cur.get("resources") or {}
        lims = dict(res.get("limits") or {})
        if to_mi(lims.get("memory")) < to_mi(new_lim):
            cur["resources"] = {
                "requests": dict(res.get("requests") or {}, memory=new_req),
                "limits": dict(lims, memory=new_lim),
            }
            sv4[comp] = cur
            sv4_changed = True
    if sv4_changed:
        patch["spec"]["scannerV4"] = sv4
        changed = True

if not changed:
    print("unchanged")
else:
    print("changed")
    json.dump(patch, sys.stdout)
'
  )"
  local status="${result%%$'\n'*}"
  local patch_body="${result#*$'\n'}"
  if [[ "${status}" == "unchanged" ]]; then
    return 0
  fi
  printf '%s' "${patch_body}" | merge_patch "$kind" "$name" -n "${ACS_NS}"
  return 0
}

apply_fam_policy() {
  oc apply -f - <<EOF
apiVersion: config.stackrox.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: deployment-file-activity
  namespace: ${ACS_NS}
spec:
  policyName: Deployment File Activity
  categories:
    - File Activity Monitoring
  lifecycleStages:
    - RUNTIME
  eventSource: DEPLOYMENT_EVENT
  exclusions:
    - deployment:
        scope:
          namespace: openshift-.*
  severity: LOW_SEVERITY
  policySections:
    - sectionName: Rule 1
      policyGroups:
        - fieldName: File Path
          booleanOperator: OR
          values:
            - value: /etc/**/*
  criteriaLocked: false
  mitreVectorsLocked: false
  isDefault: false
EOF
  info "File activity monitoring: Enabled"
}

central_route_host() {
  local host
  host="$(oc get route central -n "${ACS_NS}" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
  if [[ -n "${host}" ]]; then
    printf '%s\n' "${host}"
    return 0
  fi
  oc get route -n "${ACS_NS}" -o json | python3 -c '
import json, sys
doc = json.load(sys.stdin)
for item in doc.get("items", []):
    name = item["metadata"]["name"]
    host = (item.get("spec") or {}).get("host", "")
    if "central" in name and host:
        print(host)
        break
'
}

wait_for_central() {
  local host="$1"
  local i
  info "Waiting for Central at https://${host} ..."
  for i in $(seq 1 60); do
    if curl -sk --max-time 10 "https://${host}/v1/ping" >/dev/null; then
      info "Central is ready."
      return 0
    fi
    sleep 10
  done
  warn "Central did not answer /v1/ping in time."
  return 1
}

# Classify the scanner-v4-indexer pods: "healthy" (all containers ready),
# "starting" (not ready but young and not crash-looping), "crashloop"
# (restart storm or back-off state), or "down" (not ready and no longer
# young). The starting/down distinction matters because restarting a pod
# that is mid-startup discards its progress: on a fresh install the
# indexer legitimately takes minutes to load its vulnerability
# definitions, and only crashloop/down pods are worth recycling.
indexer_pod_state() {
  oc get pods -n "${ACS_NS}" -l app=scanner-v4-indexer -o json 2>/dev/null | python3 -c '
import datetime, json, sys

try:
    doc = json.load(sys.stdin)
except Exception:
    print("down")
    raise SystemExit

pods = doc.get("items") or []
if not pods:
    print("down")
    raise SystemExit

now = datetime.datetime.now(datetime.timezone.utc)
states = []
for p in pods:
    statuses = (p.get("status") or {}).get("containerStatuses") or []
    created = ((p.get("metadata") or {}).get("creationTimestamp") or "")
    age = 0
    if created:
        try:
            age = (now - datetime.datetime.fromisoformat(created.replace("Z", "+00:00"))).total_seconds()
        except ValueError:
            age = 0
    restarting = any((c.get("restartCount") or 0) >= 2 for c in statuses)
    backoff = any(((c.get("state") or {}).get("waiting") or {}).get("reason") in
                  ("CrashLoopBackOff", "ImagePullBackOff", "CreateContainerConfigError")
                  for c in statuses)
    ready = bool(statuses) and all(c.get("ready") for c in statuses)
    if restarting or backoff:
        states.append("crashloop")
    elif not ready and age < 300:
        states.append("starting")
    elif not ready:
        states.append("down")
    else:
        states.append("healthy")

# One healthy, serving pod is enough for scans to proceed, so healthy
# wins outright; among bad outcomes crashloop (clearly actionable) beats
# down beats starting (which means "wait", not "restart").
if "healthy" in states:
    print("healthy")
elif "crashloop" in states:
    print("crashloop")
elif "down" in states:
    print("down")
else:
    print("starting")
'
}

# The "Ask Lightspeed about a RHACS finding" section needs CVE data on the
# log4shell image in Central. /v1/ping going green says nothing about that:
# Sensor has to register every deployment's images, Central's reprocessor
# has to ingest them, the indexer has to scan them, and the matcher has to
# match CVEs -- and each stage can lag minutes on a fresh install.
#
# So poll the actual image record (per-image GET: the list endpoint does
# not include scan data) and report WHICH stage the target image is at.
# The wait is progress-driven, not deadline-driven: every batch of newly
# registered images buys more waiting time (up to an absolute cap),
# because a queue that is visibly draining is healthy and needs patience,
# not restarts. Component restarts happen only on evidence of a stall in
# the stage that owns it, and each component is restarted at most once:
#   - absent image + flat registration queue  -> Central (reprocessor)
#   - registered image + indexer crashloop/down -> scanner-v4-indexer
#   - registered image + indexer still starting -> wait it out
#   - indexed image + no CVEs matched         -> scanner-v4-matcher
# A restart intervention invalidates the remaining budget: the rollout
# wait alone can consume several minutes of wall clock, and the fresh
# Central then needs time to re-list and re-drain. Give the wait a new
# window (same cap as progress) whenever a component is restarted.
bump_hard_cap() {
  if (( hard_cap < max_cap )); then
    local new_cap=$(( SECONDS + 300 ))
    if (( new_cap > max_cap )); then
      new_cap="${max_cap}"
    fi
    hard_cap="${new_cap}"
  fi
}

# True while the scanner-v4-matcher is still performing its one-time
# vulnerability-database import. That import takes 30-60 minutes on a
# fresh install and backpressures the whole pipeline -- enrichment
# blocks on it, which stalls Sensor message processing, which freezes
# image registration -- so the registered count can sit flat for most
# of an hour with everything healthy. Pod readiness says nothing about
# it (the matcher reports Ready while still importing), so the signal
# is Central itself: it rejects scans with "the matcher is not
# initialized" for as long as the import runs.
matcher_still_loading() {
  local hits
  hits="$(oc logs deployment/central -n "${ACS_NS}" --since=3m 2>/dev/null \
    | grep -c 'the matcher is not initialized')" || return 1
  [[ "${hits:-0}" -gt 0 ]]
}

# The demo images the module deploys (deploy_workloads' set). The wait
# nudges these ahead of the cluster-wide scan backlog: Central's
# reprocessor drains ~300 images on a fresh install, and without a
# nudge the demo images sit behind all of them even after the matcher
# finishes loading. Everything still gets scanned -- the module just
# stops waiting behind infrastructure it does not use.
DEMO_IMAGES=(
  "quay.io/mfoster/apache-struts:0.1.0"
  "quay.io/mfoster/dvwa:0.1.0"
  "quay.io/mfoster/emojivoto-emoji-svc:0.1.0"
  "quay.io/mfoster/emojivoto-voting-svc:0.1.0"
  "quay.io/mfoster/emojivoto-web:0.1.0"
  "quay.io/mfoster/log4shell:0.1.0"
  "quay.io/mfoster/webgoat:0.1.0"
  "quay.io/skupper/patient-portal-database"
  "quay.io/skupper/patient-portal-frontend:latest"
  "quay.io/skupper/patient-portal-payment-processor"
  "registry.access.redhat.com/ubi9/ubi:latest"
)

# Fire Central's /v1/images/scan for every demo image that is registered
# but not scanned yet, once per image per run. This jumps them ahead of
# the reprocessor backlog. Only useful when the matcher's vulnerability
# store is initialized -- enrichment requests that fail while it loads
# are dropped, not retried -- so callers only invoke it at the right
# moments (matcher already loaded, or the moment its import finishes).
nudge_demo_images() {
  local password="$1"
  local host="$2"
  local nudged_any=false
  local img
  for img in "${DEMO_IMAGES[@]}"; do
    # once per image per run
    [[ " ${NUDGED_DEMO:-} " == *" ${img} "* ]] && continue
    if PASSWORD="${password}" CENTRAL_HOST="${host}" IMAGE_NAME="${img}" python3 - <<'PYEOF'
import base64, json, os, ssl, sys, urllib.request

password = os.environ["PASSWORD"]
host = os.environ["CENTRAL_HOST"]
image_name = os.environ["IMAGE_NAME"]
try:
    ctx = ssl._create_unverified_context()
    auth = base64.b64encode(f"admin:{password}".encode()).decode()

    # Only nudge images Central already knows about and has not scanned.
    req = urllib.request.Request(
        f"https://{host}/v1/images?pagination.limit=1000",
        headers={"Authorization": f"Basic {auth}"})
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        images = json.loads(resp.read().decode()).get("images", [])
    image_id = None
    for item in images:
        name = item.get("name")
        full = name.get("fullName") if isinstance(name, dict) else str(name)
        if full == image_name or full.startswith(image_name):
            image_id = item.get("id")
            break
    if not image_id:
        sys.exit(1)  # not registered yet; a later round can retry

    req = urllib.request.Request(
        f"https://{host}/v1/images/{image_id}",
        headers={"Authorization": f"Basic {auth}"})
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        doc = json.loads(resp.read().decode())
    if (doc.get("scan") or {}).get("components"):
        print(f"ALREADY_SCANNED {image_name}")
        sys.exit(0)

    req = urllib.request.Request(
        f"https://{host}/v1/images/scan",
        data=json.dumps({"imageName": image_name, "force": True}).encode(),
        headers={"Authorization": f"Basic {auth}", "Content-Type": "application/json"},
        method="POST")
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        pass
    print(f"NUDGED {image_name}")
except SystemExit:
    raise
except Exception:
    sys.exit(1)
PYEOF
    then
      NUDGED_DEMO="${NUDGED_DEMO:-} ${img}"
      nudged_any=true
    fi
  done
  [[ "${nudged_any}" == true ]] && info "Demo images nudged ahead of the cluster-wide scan backlog."
  return 0
}

nudge_target_scan() {
  # Enrichment requests that fail while the matcher's vulnerability
  # store is loading are dropped by Central, not retried, so an image
  # that registered during the import can sit unscanned forever after
  # the matcher becomes ready. Re-request the scan -- the same call
  # the timeout fallback documents as the manual workaround, fired at
  # the moment it becomes useful. Once per run.
  if [[ "${nudged_scan}" == true ]]; then
    return 0
  fi
  nudged_scan=true
  info "Re-requesting a scan of ${image_name} via Central's API (enrichments that failed during the matcher import are dropped, not retried)..."
  PASSWORD="${password}" CENTRAL_HOST="${host}" IMAGE_NAME="${image_name}" python3 - <<'PYEOF' || true
import base64, json, os, ssl, urllib.request

password = os.environ["PASSWORD"]
host = os.environ["CENTRAL_HOST"]
image_name = os.environ["IMAGE_NAME"]
try:
    ctx = ssl._create_unverified_context()
    auth = base64.b64encode(f"admin:{password}".encode()).decode()
    req = urllib.request.Request(
        f"https://{host}/v1/images/scan",
        data=json.dumps({"imageName": image_name, "force": True}).encode(),
        headers={"Authorization": f"Basic {auth}", "Content-Type": "application/json"},
        method="POST")
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        pass
except Exception:
    pass  # the poll loop reports whether it worked
PYEOF
}

wait_for_demo_scan_data() {
  local host password image_name
  local line stage count last_count=-1 last_progress=0 last_msg=0 last_mmsg=0
  local nudged_scan=false matcher_was_loading=false demo_nudge_attempted=false NUDGED_DEMO=''
  local intervened_indexer=false intervened_central=false intervened_matcher=false
  local starting_noted=false
  # hard_cap starts at the full worst-case matcher import window (30-60 min
  # observed; see matcher_still_loading) rather than a short default raised
  # later on evidence of loading: that evidence (a 3-minute log grep) goes
  # quiet during the import's own retry backoff, so a stall in the
  # "registered" stage with a healthy indexer -- exactly what the import
  # looks like from here -- was timing out at the unraised default (600s)
  # instead of waiting out the import, because the stall-intervention path
  # for that stage (nudge_target_scan, below) never called bump_hard_cap.
  local hard_cap=3600 max_cap=3600 stall_secs=120
  image_name="quay.io/mfoster/log4shell:0.1.0"
  password="$(read_admin_password)" \
    || { warn "Could not read the ACS admin password; skipping scan verification for ${image_name}."; return 0; }
  host="$(central_route_host || true)"
  if [[ -z "${host}" ]]; then
    warn "Could not resolve the Central route; skipping scan verification for ${image_name}."
    return 0
  fi

  info "Waiting for CVE data on ${image_name} (needed by the Lightspeed section)."
  info "This can take a few minutes on the first run while Sensor registers deployments and the scanner indexes them."
  SECONDS=0
  while (( SECONDS < hard_cap )); do
    line="$(PASSWORD="${password}" CENTRAL_HOST="${host}" IMAGE_NAME="${image_name}" python3 - <<'PYEOF'
import base64, json, os, ssl, sys, urllib.request

password = os.environ["PASSWORD"]
host = os.environ["CENTRAL_HOST"]
image_name = os.environ["IMAGE_NAME"]

try:
    ctx = ssl._create_unverified_context()
    auth = base64.b64encode(f"admin:{password}".encode()).decode()

    req = urllib.request.Request(
        f"https://{host}/v1/images?pagination.limit=1000",
        headers={"Authorization": f"Basic {auth}"})
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        images = json.loads(resp.read().decode()).get("images", [])
    count = len(images)

    image_id = None
    for item in images:
        name = item.get("name")
        full = name.get("fullName") if isinstance(name, dict) else str(name)
        if full == image_name:
            image_id = item.get("id")
            break
    if not image_id:
        print(f"absent|{count}")
        sys.exit(0)

    req = urllib.request.Request(
        f"https://{host}/v1/images/{image_id}",
        headers={"Authorization": f"Basic {auth}"})
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        doc = json.loads(resp.read().decode())

    scan = doc.get("scan") or {}
    components = scan.get("components") or []
    cves = [v.get("cve") for c in components for v in (c.get("vulns") or [])]
    if "CVE-2021-44228" in cves:
        print(f"matched|{count}")
    elif components:
        print(f"indexed|{count}")
    else:
        print(f"registered|{count}")
except Exception:
    # Transient errors (Central restarting, 503s from the route) are
    # expected while the stack settles; just poll again.
    print("error|0")
PYEOF
)" || line="error|0"
    stage="${line%%|*}"
    count="${line#*|}"

    # Once Central is answering: on a warm cluster (matcher already
    # initialized) nudge the demo images ahead of any remaining backlog
    # right away. On a cold cluster the matcher-finished transition
    # below fires the nudge instead, at the moment it can succeed.
    if [[ "${demo_nudge_attempted}" == false && "${stage}" != "error" && "${stage}" != "matched" ]]; then
      demo_nudge_attempted=true
      if ! matcher_still_loading; then
        nudge_demo_images "${password}" "${host}"
      fi
    fi

    if [[ "${stage}" == "matched" ]]; then
      info "Image scan verified: ${image_name} has CVE data (CVE-2021-44228 present)."
      return 0
    fi

    # Progress = new images registered since the last poll. A draining
    # queue is a healthy queue: it buys another waiting window (capped).
    # A count REGRESSION (fewer images than the last poll) means Central
    # itself restarted and is re-listing from its database: re-baseline
    # instead of treating the subsequent re-drain as "no progress"
    # forever, which burned the whole budget on a phantom stall (the
    # pre-restart high-water mark can exceed the re-draining count for
    # the rest of the wait).
    if [[ "${count}" =~ ^[0-9]+$ ]]; then
      if (( count < last_count )); then
        info "Central's registered-image count went backwards (${last_count} -> ${count}) -- Central likely restarted; re-baselining..."
        last_count="${count}"
        last_progress="${SECONDS}"
      elif (( count > last_count )); then
        last_count="${count}"
        last_progress="${SECONDS}"
        bump_hard_cap
      fi
    fi
    # A non-answering Central is not a stalled queue: do not accumulate
    # stall time while the API itself is unavailable (it is usually mid-
    # restart after the CR patch). The hard cap still bounds the total
    # wait, and the operator's liveness probe handles a truly dead pod.
    if [[ "${stage}" == "error" ]]; then
      last_progress="${SECONDS}"
    fi
    # The matcher one-time vulnerability-database import is a known,
    # bounded, self-resolving condition (see matcher_still_loading): the
    # whole pipeline is backpressured behind it, so progress signals go
    # quiet even though everything is healthy. While it runs, keep the
    # stall clock reset and keep renewing the deadline for as long as
    # the import lasts (the ceiling is raised to cover the import
    # window) instead of timing out just before the data arrives.
    if [[ "${stage}" != "matched" ]] && matcher_still_loading; then
      matcher_was_loading=true
      last_progress="${SECONDS}"
      if (( max_cap < 3600 )); then
        max_cap=3600
      fi
      bump_hard_cap
      if (( SECONDS - last_mmsg >= 60 )); then
        last_mmsg="${SECONDS}"
        info "scanner-v4-matcher is still importing its vulnerability database (one-time load on a fresh install) - waiting it out (${SECONDS}s elapsed)..."
      fi
    elif [[ "${matcher_was_loading}" == true && "${stage}" != "matched" ]]; then
      # The matcher import just finished. Enrichments that failed while
      # it ran were dropped, so re-request the demo image scans now --
      # ahead of the cluster-wide backlog -- rather than hoping a
      # requeue happens on its own.
      matcher_was_loading=false
      nudge_demo_images "${password}" "${host}"
      nudge_target_scan
      last_progress="${SECONDS}"
      bump_hard_cap
    fi
    local stalled=$(( SECONDS - last_progress ))

    if (( SECONDS - last_msg >= 30 )); then
      last_msg="${SECONDS}"
      case "${stage}" in
        absent)
          info "Waiting for Central to register demo images (${count} registered so far, ${SECONDS}s elapsed)..." ;;
        registered)
          info "Image registered; waiting for the scanner to index it (${SECONDS}s elapsed)..." ;;
        indexed)
          info "Image indexed; waiting for vulnerability matching (${SECONDS}s elapsed)..." ;;
        *)
          info "Waiting for the Central API to answer (${SECONDS}s elapsed)..." ;;
      esac
    fi

    # Evidence-based intervention: only when the owning stage has made no
    # progress for stall_secs, and never during the first minute.
    if (( stalled >= stall_secs && SECONDS >= 60 )); then
      case "${stage}" in
        absent)
          if [[ "${intervened_central}" == false ]] \
             && oc rollout status deployment/central -n "${ACS_NS}" --timeout=10s >/dev/null 2>&1; then
            warn "No new images registered for ${stalled}s with the stack up -- restarting Central once to clear a possible reprocessor stall..."
            oc rollout restart deployment/central -n "${ACS_NS}" >/dev/null 2>&1 || true
            oc rollout status deployment/central -n "${ACS_NS}" --timeout=180s >/dev/null 2>&1 || true
            intervened_central=true
            last_progress="${SECONDS}"
            bump_hard_cap
          fi
          ;;
        registered)
          if [[ "${intervened_indexer}" == false ]]; then
            local idx_state
            idx_state="$(indexer_pod_state)"
            case "${idx_state}" in
              crashloop|down)
                warn "scanner-v4-indexer is not serving (${idx_state}) -- restarting it (image scans cannot complete while it is down)..."
                oc rollout restart deployment/scanner-v4-indexer -n "${ACS_NS}" >/dev/null 2>&1 || true
                oc rollout status deployment/scanner-v4-indexer -n "${ACS_NS}" --timeout=180s >/dev/null 2>&1 || true
                intervened_indexer=true
                last_progress="${SECONDS}"
                bump_hard_cap
                ;;
              starting)
                if [[ "${starting_noted}" == false ]]; then
                  info "scanner-v4-indexer pods are still starting up; waiting rather than restarting mid-startup..."
                  starting_noted=true
                fi
                ;;
              *)
                # Healthy indexer with a registered-but-unindexed image:
                # the queue should be flowing. If it is not, the most
                # likely cause is an enrichment that was dropped while
                # the matcher was still loading -- re-request the scan
                # once before settling into patience.
                nudge_target_scan
                ;;
            esac
          fi
          ;;
        indexed)
          if [[ "${intervened_matcher}" == false ]] \
             && oc rollout status deployment/scanner-v4-matcher -n "${ACS_NS}" --timeout=10s >/dev/null 2>&1; then
            warn "Image indexed but no CVEs matched for ${stalled}s -- restarting the matcher once..."
            oc rollout restart deployment/scanner-v4-matcher -n "${ACS_NS}" >/dev/null 2>&1 || true
            oc rollout status deployment/scanner-v4-matcher -n "${ACS_NS}" --timeout=180s >/dev/null 2>&1 || true
            intervened_matcher=true
            last_progress="${SECONDS}"
            bump_hard_cap
          fi
          ;;
      esac
    fi
    sleep 10
  done
  warn "Timed out waiting for CVE data on ${image_name}."
  warn "The Lightspeed section of this module may show no vulnerabilities until the image is scanned."
  warn "Manual workaround: force a rescan via Central's API (password from:"
  warn "  oc -n ${ACS_NS} get secret acs-password -o go-template='{{index .data \"password\" | base64decode}}')"
  warn "  curl -sk -u admin:<password> -X POST https://${host}/v1/images/scan -H 'Content-Type: application/json' -d '{\"imageName\":\"${image_name}\",\"force\":true}'"
  return 1
}

read_admin_password() {
  local secret key encoded
  for secret in acs-password central-htpasswd central-admin-password; do
    oc get secret "${secret}" -n "${ACS_NS}" >/dev/null 2>&1 || continue
    for key in password admin-password; do
      encoded="$(oc get secret "${secret}" -n "${ACS_NS}" -o jsonpath="{.data.${key}}" 2>/dev/null || true)"
      if [[ -n "${encoded}" ]]; then
        printf '%s' "${encoded}" | python3 -c 'import sys,base64; data=base64.b64decode(sys.stdin.read().strip()); sys.stdout.buffer.write(data.rstrip(b"\n"))'
        return 0
      fi
    done
  done
  return 1
}

generate_api_token() {
  local host="$1"
  local token_file="$2"
  local password
  password="$(read_admin_password)" || return 1
  PASSWORD="${password}" CENTRAL_HOST="${host}" TOKEN_PATH="${token_file}" \
    python3 - <<'PY'
import base64, json, os, ssl, sys, urllib.request
password = os.environ["PASSWORD"]
host = os.environ["CENTRAL_HOST"]
token_name = os.environ["TOKEN_NAME"]
token_path = os.environ["TOKEN_PATH"]
ctx = ssl._create_unverified_context()
auth = base64.b64encode(f"admin:{password}".encode()).decode()

def request(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(
        f"https://{host}{path}",
        data=data,
        method=method,
        headers={"Authorization": f"Basic {auth}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        raw = resp.read().decode()
    return json.loads(raw) if raw.strip() else {}

listing = request("GET", "/v1/apitokens")
for item in listing.get("tokens") or []:
    if item.get("name") == token_name and not item.get("revoked", False):
        request("PATCH", f"/v1/apitokens/revoke/{item['id']}")
        break

created = request("POST", "/v1/apitokens/generate", {"name": token_name, "roles": ["Analyst"]})
token = created.get("token")
if not token:
    print("Central did not return an API token.", file=sys.stderr)
    print(json.dumps({k: v for k, v in created.items() if k != "token"}), file=sys.stderr)
    sys.exit(1)
with open(token_path, "w", encoding="utf-8") as handle:
    handle.write(token)
os.chmod(token_path, 0o600)
PY
}

deploy_mcp() {
  local token_file="$1"
  # stackrox-mcp dials this as a gRPC target and appends its own default
  # port, so a value with a URL scheme and explicit port (e.g.
  # "https://central.stackrox.svc:443") becomes
  # "https://central.stackrox.svc:443:443" ("too many colons in address").
  # It must be a bare host:port, no scheme.
  local central_url="central.${ACS_NS}.svc:443"
  oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${MCP_NAMESPACE}
  labels:
    app.kubernetes.io/name: stackrox-mcp
EOF
  oc create secret generic stackrox-mcp-api-token -n "${MCP_NAMESPACE}" \
    --from-file=token="${token_file}" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
  oc apply -f - <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: stackrox-mcp
  namespace: ${MCP_NAMESPACE}
  labels:
    app.kubernetes.io/name: stackrox-mcp
automountServiceAccountToken: false
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: stackrox-mcp-config
  namespace: ${MCP_NAMESPACE}
  labels:
    app.kubernetes.io/name: stackrox-mcp
data:
  config.yaml: |
    central:
      url: "${central_url}"
      auth_type: "static"
      insecure_skip_tls_verify: true
      force_http1: false
      request_timeout: "30s"
      max_retries: 3
      initial_backoff: "1s"
      max_backoff: "10s"
    global:
      read_only_tools: true
    server:
      type: "streamable-http"
      address: "0.0.0.0"
      port: 8080
    tools:
      vulnerability:
        enabled: true
      config_manager:
        enabled: true
---
apiVersion: v1
kind: Service
metadata:
  name: stackrox-mcp
  namespace: ${MCP_NAMESPACE}
  labels:
    app.kubernetes.io/name: stackrox-mcp
spec:
  type: ClusterIP
  ports:
    - port: 8080
      targetPort: 8080
      protocol: TCP
      name: http
  selector:
    app.kubernetes.io/name: stackrox-mcp
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: stackrox-mcp
  namespace: ${MCP_NAMESPACE}
  labels:
    app.kubernetes.io/name: stackrox-mcp
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: stackrox-mcp
  template:
    metadata:
      labels:
        app.kubernetes.io/name: stackrox-mcp
    spec:
      serviceAccountName: stackrox-mcp
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: stackrox-mcp
          image: quay.io/stackrox-io/mcp:latest
          imagePullPolicy: IfNotPresent
          args: ["--config", "/config/config.yaml"]
          ports:
            - name: http
              containerPort: 8080
              protocol: TCP
          env:
            - name: STACKROX_MCP__CENTRAL__AUTH_TYPE
              value: static
            - name: STACKROX_MCP__CENTRAL__API_TOKEN
              valueFrom:
                secretKeyRef:
                  name: stackrox-mcp-api-token
                  key: token
          livenessProbe:
            httpGet:
              path: /health
              port: http
            initialDelaySeconds: 10
            periodSeconds: 10
          readinessProbe:
            httpGet:
              path: /health
              port: http
            initialDelaySeconds: 5
            periodSeconds: 5
          resources:
            requests:
              cpu: 200m
              memory: 500Mi
            limits:
              memory: 500Mi
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            runAsNonRoot: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: config
              mountPath: /config
              readOnly: true
      volumes:
        - name: config
          configMap:
            name: stackrox-mcp-config
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: stackrox-mcp
  namespace: ${MCP_NAMESPACE}
  labels:
    app.kubernetes.io/name: stackrox-mcp
  annotations:
    haproxy.router.openshift.io/balance: source
spec:
  to:
    kind: Service
    name: stackrox-mcp
    port:
      targetPort: http
  tls:
    termination: edge
    insecureEdgeTerminationPolicy: Redirect
EOF
  oc rollout restart "deployment/${MCP_DEPLOYMENT}" -n "${MCP_NAMESPACE}" >/dev/null
  if ! oc rollout status "deployment/${MCP_DEPLOYMENT}" -n "${MCP_NAMESPACE}" --timeout=180s; then
    warn "ACS MCP server is not ready yet. Check: oc get pods -n ${MCP_NAMESPACE}"
  fi
  info "ACS MCP server: ${MCP_NAMESPACE}/${MCP_DEPLOYMENT}"
}

patch_lightspeed() {
  local token_file="$1"
  local mcp_url="http://${MCP_DEPLOYMENT}.${MCP_NAMESPACE}.svc:8080/mcp"
  if ! oc get namespace "${LIGHTSPEED_NAMESPACE}" >/dev/null 2>&1; then
    LIGHTSPEED_STATUS="Lightspeed: namespace ${LIGHTSPEED_NAMESPACE} not found; re-run this script after the Lightspeed module"
    info "${LIGHTSPEED_STATUS}"
    return 0
  fi
  oc create secret generic "${LIGHTSPEED_SECRET}" -n "${LIGHTSPEED_NAMESPACE}" \
    --from-literal=header="Bearer $(cat "${token_file}")" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null

  local scope_args=()
  if oc get olsconfig cluster >/dev/null 2>&1; then
    scope_args=()
  elif oc get olsconfig cluster -n "${LIGHTSPEED_NAMESPACE}" >/dev/null 2>&1; then
    scope_args=(-n "${LIGHTSPEED_NAMESPACE}")
  else
    LIGHTSPEED_STATUS="Lightspeed: OLSConfig not found; re-run this script after the Lightspeed module"
    info "${LIGHTSPEED_STATUS}"
    return 0
  fi

  local result
  result="$(
    oc get olsconfig cluster ${scope_args[@]+"${scope_args[@]}"} -o json | MCP_URL="${mcp_url}" python3 -c '
import json, os, sys
doc = json.load(sys.stdin)
spec = doc.get("spec") or {}
gates = list(spec.get("featureGates") or [])
if "MCPServer" not in gates:
    gates.append("MCPServer")
servers = [item for item in (spec.get("mcpServers") or []) if not (isinstance(item, dict) and item.get("name") == "acs-mcp")]
servers.append({
    "name": "acs-mcp",
    "url": os.environ["MCP_URL"],
    "timeout": 120,
    "headers": [{
        "name": "Authorization",
        "valueFrom": {"type": "secret", "secretRef": {"name": "acs-mcp-api-token"}},
    }],
})
previous_gates = list(spec.get("featureGates") or [])
previous_servers = spec.get("mcpServers") or []
changed = previous_gates != gates or json.dumps(previous_servers, sort_keys=True) != json.dumps(servers, sort_keys=True)
sys.stdout.write("changed\n" if changed else "unchanged\n")
json.dump({"spec": {"featureGates": gates, "mcpServers": servers}}, sys.stdout)
'
  )"
  local status="${result%%$'\n'*}"
  local patch_body="${result#*$'\n'}"
  if [[ "${status}" == "changed" ]]; then
    printf '%s' "${patch_body}" | merge_patch olsconfig cluster ${scope_args[@]+"${scope_args[@]}"}
    if oc get deployment lightspeed-app-server -n "${LIGHTSPEED_NAMESPACE}" >/dev/null 2>&1; then
      info "Restarting Lightspeed so it reloads the ACS MCP server."
      oc rollout restart deployment/lightspeed-app-server -n "${LIGHTSPEED_NAMESPACE}" >/dev/null || \
        warn "Could not restart lightspeed-app-server."
    fi
  fi
  LIGHTSPEED_STATUS="Lightspeed: OLSConfig updated with acs-mcp"
  info "${LIGHTSPEED_STATUS}"
}

configure_lightspeed_risk_enrichment() {
  local role="lightspeed-operator-query-access"
  local binding="central-lightspeed-query-access"
  local policy="allow-rhacs-central-lightspeed"
  local ns="${LIGHTSPEED_NAMESPACE}"
  local sa port app_name
  if ! oc get clusterrole "${role}" >/dev/null 2>&1; then
    info "Lightspeed risk enrichment: skipped (OpenShift Lightspeed is not installed). Re-run this script after the Lightspeed module."
    return 0
  fi
  if ! oc get svc lightspeed-app-server -n "${ns}" >/dev/null 2>&1; then
    info "Lightspeed risk enrichment: skipped (lightspeed-app-server is not ready). Re-run this script after the Lightspeed module."
    return 0
  fi
  port="$(oc get svc lightspeed-app-server -n "${ns}" -o jsonpath='{.spec.ports[?(@.port==8443)].port}' 2>/dev/null || true)"
  if [[ -z "${port}" ]]; then
    port="$(oc get svc lightspeed-app-server -n "${ns}" -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || true)"
  fi
  port="${port:-8443}"
  RISK_ENRICHMENT_ENDPOINT="https://lightspeed-app-server.${ns}.svc:${port}"

  sa="$(oc get deploy central -n "${ACS_NS}" -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null || true)"
  sa="${sa:-central}"
  oc apply -f - >/dev/null <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${binding}
  labels:
    app.kubernetes.io/part-of: lightspeed-operator
    app.kubernetes.io/component: rhacs-risk-enrichment
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ${role}
subjects:
  - kind: ServiceAccount
    name: ${sa}
    namespace: ${ACS_NS}
EOF

  app_name="$(oc get deploy lightspeed-app-server -n "${ns}" -o jsonpath='{.spec.selector.matchLabels.app\.kubernetes\.io/name}' 2>/dev/null || true)"
  if [[ -z "${app_name}" ]]; then
    app_name="$(oc get svc lightspeed-app-server -n "${ns}" -o jsonpath='{.spec.selector.app\.kubernetes\.io/name}' 2>/dev/null || true)"
  fi
  app_name="${app_name:-lightspeed-app-server}"
  # RHACS 5.0 requires a policy that admits only Central. Other clients stay
  # on the network policy the Lightspeed operator already created.
  oc apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${policy}
  namespace: ${ns}
  labels:
    app.kubernetes.io/part-of: lightspeed-operator
    app.kubernetes.io/component: rhacs-risk-enrichment
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: ${app_name}
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: ${ACS_NS}
          podSelector:
            matchLabels:
              app: central
      ports:
        - protocol: TCP
          port: ${port}
EOF
  info "Lightspeed risk enrichment: enabled"
}

configure_mcp_and_lightspeed() {
  local host
  host="$(central_route_host || true)"
  if [[ -z "${host}" ]]; then
    warn "Could not find the Central route in ${ACS_NS}. MCP setup was skipped."
    info "ACS MCP server: skipped (Central route not found)"
    return 0
  fi
  if ! wait_for_central "${host}"; then
    info "ACS MCP server: skipped (Central was not ready)"
    return 0
  fi
  TOKEN_FILE="$(mktemp)"
  chmod 600 "${TOKEN_FILE}"
  if ! generate_api_token "${host}" "${TOKEN_FILE}"; then
    warn "Could not generate a Central API token. MCP setup was skipped."
    info "ACS MCP server: skipped (API token was not created)"
    return 0
  fi
  deploy_mcp "${TOKEN_FILE}"
  patch_lightspeed "${TOKEN_FILE}"
}

main() {
  local mcp_only=false
  if [[ "${1:-}" == "--mcp-only" ]]; then
    mcp_only=true
  fi

  require_tools
  if [[ "${mcp_only}" == false ]]; then
    deploy_workloads
  fi
  detect_acs
  configure_lightspeed_risk_enrichment
  if [[ "${mcp_only}" == false ]]; then
    # The securitypolicy is a plain API object - no rollout.
    apply_fam_policy
  fi
  configure_mcp_and_lightspeed
  if [[ "${mcp_only}" == false ]]; then
    # Wait for the demo scan data BEFORE touching any CR: the wait runs
    # on a completely undisturbed stack, so a cold cluster drains as
    # fast as it can with nothing restarting underneath it.
    wait_for_demo_scan_data || true

    # The remaining CR changes (the Lightspeed endpoint envVar and file
    # activity monitoring) restart pods - env vars only take effect at
    # container start, and any scannerV4 or perNode change makes the
    # operator re-render parts of the stack. Neither is needed until
    # later in the module, so apply them now, after the data is verified
    # and as the last step of the script: fire and forget, with no
    # rollout waits. The operator converges in the background over the
    # next few minutes while the learner is reading the module - the
    # RHACS console tab may blip once.
    info "Applying final Central and Sensor configuration (the RHACS console tab may blip once in the next few minutes)..."
    local scanner_v4_bump=false
    if oc get deployment scanner-v4-db -n "${ACS_NS}" >/dev/null 2>&1; then
      scanner_v4_bump=true
    fi
    # All Central CR changes -- envVar and the scanner-v4 db memory safety
    # net -- go through one patch so the operator reconciles once (or not
    # at all on a re-run where everything is already in place). The indexer
    # is intentionally left alone; see the comment in patch_stackrox_cr.
    patch_stackrox_cr central "${CENTRAL_NAME}" false "${RISK_ENRICHMENT_ENDPOINT}" "${scanner_v4_bump}"
    patch_stackrox_cr securedcluster "${SECURED_NAME}" true
    info "Setup complete."
  fi
}

main "$@"
