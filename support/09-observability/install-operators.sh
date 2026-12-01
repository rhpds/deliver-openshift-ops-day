#!/bin/bash
set -euo pipefail

csv_succeeded() {
  local prefix=$1 ns=$2
  oc get csv -n "$ns" --no-headers 2>/dev/null | grep "^${prefix}" | grep -q "Succeeded"
}

snapshot_channel() {
  local name=$1
  oc get packagemanifest "$name" -n openshift-marketplace \
    -o jsonpath='{.status.defaultChannel}' 2>/dev/null
}

ensure_snapshot_sub() {
  local pkg=$1 ns=$2 subname=${3:-$1}
  if csv_succeeded "$pkg" "$ns"; then
    echo "$pkg already installed in $ns, skipping"
    return
  fi
  local channel
  channel=$(snapshot_channel "$pkg")
  if [ -z "$channel" ]; then
    echo "ERROR: $pkg not found in redhat-operators-snapshot catalog" >&2
    return 1
  fi
  echo "Installing $pkg from snapshot channel $channel..."
  oc apply -f - <<SUBEOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${subname}
  namespace: ${ns}
spec:
  channel: ${channel}
  installPlanApproval: Automatic
  name: ${pkg}
  source: redhat-operators-snapshot
  sourceNamespace: openshift-marketplace
SUBEOF
}

ensure_live_sub() {
  local pkg=$1 ns=$2 subname=${3:-$1} channel=${4:-stable}
  if csv_succeeded "$pkg" "$ns"; then
    echo "$pkg already installed in $ns, skipping"
    return
  fi
  echo "Installing $pkg from redhat-operators channel $channel..."
  oc apply -f - <<SUBEOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${subname}
  namespace: ${ns}
spec:
  channel: ${channel}
  installPlanApproval: Automatic
  name: ${pkg}
  source: redhat-operators
  sourceNamespace: openshift-marketplace
SUBEOF
}

oc create namespace openshift-logging 2>/dev/null || true

if ! oc get operatorgroup -n openshift-logging --no-headers 2>/dev/null | grep -q .; then
  oc apply -f - <<OGEOF
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-logging
  namespace: openshift-logging
spec:
  targetNamespaces:
    - openshift-logging
OGEOF
fi

# NOTE: this script deliberately creates no operator group beyond the
# openshift-logging one above. When the learner installs the Loki operator
# through the console first (module step "Install the Logging Operators"),
# the console defaults to the operator's suggested namespace
# (openshift-operators-redhat) and creates a namespace plus operator group
# there itself - that is fine and this script must not fight it. What broke
# clusters before (observed live 2026-12-01) was NOT that group: it was
# ensure_live_sub below installing a DUPLICATE cluster-observability-
# operator alongside the platform-provided one, which lands in
# InterOperatorGroupOwnerConflict and stalls the wait loop at 4/5. The
# platform-aware COO skip below is the actual fix.

# Loki may legitimately live in openshift-operators-redhat (console install
# with defaults) or openshift-operators (this script) - count either.
loki_installed() {
  csv_succeeded loki-operator openshift-operators || csv_succeeded loki-operator openshift-operators-redhat
}

# The COO ships with the platform on OpenShift 5 (installed in its own
# openshift-cluster-observability-operator namespace with its own operator
# group). Never install a second copy into openshift-operators - the
# duplicate lands in InterOperatorGroupOwnerConflict and its Failed CSV
# stalls the wait loop below at 4/5 forever.
coo_provided_by_platform() {
  oc get deployment observability-operator -n openshift-cluster-observability-operator >/dev/null 2>&1
}

if coo_provided_by_platform; then
  echo "cluster-observability-operator provided by the platform - skipping install"
else
  ensure_live_sub cluster-observability-operator openshift-operators cluster-observability-operator stable
fi

loki_installed || ensure_snapshot_sub loki-operator openshift-operators loki-operator
ensure_snapshot_sub cluster-logging    openshift-logging          cluster-logging
ensure_live_sub     tempo-product      openshift-operators        tempo-product      stable
ensure_live_sub     opentelemetry-product openshift-operators     opentelemetry-product stable

echo "Waiting for all 5 operators (this may take a few minutes)..."
TIMEOUT=600; ELAPSED=0
while [ $ELAPSED -lt $TIMEOUT ]; do
  READY=0
  loki_installed                                            && READY=$((READY+1))
  csv_succeeded cluster-logging                openshift-logging          && READY=$((READY+1))
  # COO: platform-provided (5.x) or csv-installed (either counts as ready)
  { coo_provided_by_platform || csv_succeeded cluster-observability-operator openshift-operators; } && READY=$((READY+1))
  csv_succeeded tempo-operator                 openshift-operators        && READY=$((READY+1))
  csv_succeeded opentelemetry-operator         openshift-operators        && READY=$((READY+1))
  echo "  ${READY}/5 operators ready"
  [ $READY -eq 5 ] && break
  sleep 15; ELAPSED=$((ELAPSED+15))
done
[ $READY -eq 5 ] && echo "All operators installed" || echo "ERROR: Timed out - check Ecosystem -> Installed Operators"
