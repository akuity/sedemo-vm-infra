#!/usr/bin/env bash
# Stop one stage's running EC2 instances, all in one call.
#
# Usage: scripts/aws-sleep.sh <stage>
#
# Run it under the stage's lock, which converge also takes. Kargo verifies a
# release after converge gives the lock up, so a recently converged stage is
# left running until the grace since its last-converged tag is over.
#
# Environment:
#   SLEEP_GRACE_SECONDS (900), SLEEP_NOW (false; true skips the grace)
#   aws and jq on PATH; AWS credentials
set -euo pipefail

# shellcheck source=scripts/aws-lib.sh disable=SC1091
. "$(dirname "$0")/aws-lib.sh"

stage="${1:-}"
if [ $# -ne 1 ] || ! vms_for_stage "$stage" >/dev/null; then
  echo "usage: $0 <dev|qa|sit|uat|prod>" >&2
  exit 2
fi
grace="${SLEEP_GRACE_SECONDS:-900}"

# Lookups are plain assignments, so set -e stops the run when one fails.
running="$(instance_ids "$stage" running)"
if [ -z "$running" ]; then
  echo "${stage}: no running VMs"
  exit 0
fi
read -r -a ids <<<"$running"

if [ "${SLEEP_NOW:-false}" != "true" ]; then
  described="$(aws ec2 describe-instances --instance-ids "${ids[@]}" --output json)"
  # Newest tag in the stage; 0 when no VM has one.
  last="$(jq -n 'input | [.Reservations[].Instances[].Tags[]?
    | select(.Key == "last-converged").Value | select(test("^[0-9]+$")) | tonumber] | max // 0' <<<"$described")"
  remaining=$((last + grace - $(date +%s)))
  # A tag from a clock that runs ahead never makes the wait longer than the grace.
  [ "$remaining" -le "$grace" ] || remaining="$grace"
  if [ "$remaining" -gt 0 ]; then
    echo "${stage}: converged recently, waiting ${remaining}s"
    sleep "$remaining"
  fi
fi

echo "${stage}: stopping ${running}"
aws ec2 stop-instances --instance-ids "${ids[@]}" --output text
