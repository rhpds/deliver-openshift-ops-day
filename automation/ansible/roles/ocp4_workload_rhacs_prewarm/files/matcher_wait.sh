#!/bin/bash
# Wait for the scanner-v4-matcher's one-time vulnerability-database import
# to finish. Args: $1 = start-detection timeout (secs), $2 = total timeout.
#
# Detection signal: Central rejects scans with "the matcher is not
# initialized" for exactly as long as the import runs. Pod readiness says
# nothing about it (the matcher reports Ready while still importing).
#
# Phase 1: the import must be observed underway. The demo workloads the
# prewarm deployed moments ago trigger enrichment attempts that fail with
# this error while the import runs. If none appear within the start
# window, the import either already finished (an older cluster) or has
# not begun - phase 2 distinguishes.
#
# Phase 2: wait for the errors to clear. A timeout is not a failure: the
# module script's matcher-aware wait and nudges finish the job.
set -o pipefail
start_deadline=$(( $(date +%s) + $1 ))
full_deadline=$(( $(date +%s) + $2 ))
errors() {
  oc -n stackrox logs deployment/central --since=3m 2>/dev/null \
    | grep -c 'the matcher is not initialized' || true
}

while [ $(date +%s) -lt "$start_deadline" ]; do
  [ "$(errors)" -gt 0 ] && break
  sleep 30
done

while [ $(date +%s) -lt "$full_deadline" ]; do
  [ "$(errors)" -eq 0 ] && echo "loaded" && exit 0
  sleep 30
done
echo "timeout"
