#!/usr/bin/env bash
# Stop one stage's running EC2 instances, all in one call.
#
# Usage: scripts/aws-sleep.sh <stage>
#
# Run it under the stage's lock, which converge also takes. Kargo verifies a
# release after converge gives the lock up, so a recently converged stage is
# left running until the grace since its last-converged tag is over.
#
# With SLEEP_AFTER_SECONDS set, as in the scheduled run, it never waits: it stops
# the stage only when its last converge, wake or VM start is that long ago.
#
# Environment:
#   SLEEP_GRACE_SECONDS (900), SLEEP_NOW (false; true skips the grace and the limit)
#   SLEEP_AFTER_SECONDS (empty: no limit; the schedule sets 10800)
#   aws and jq on PATH; AWS credentials
set -euo pipefail

# shellcheck source=scripts/aws-lib.sh disable=SC1091
. "$(dirname "$0")/aws-lib.sh"

stage="${1:-}"
if [ $# -ne 1 ] || ! vms_for_stage "$stage" >/dev/null; then
  echo "usage: $0 <dev|qa|prod-east|prod-west>" >&2
  exit 2
fi
grace="${SLEEP_GRACE_SECONDS:-900}"
limit="${SLEEP_AFTER_SECONDS:-}"

# Lookups are plain assignments, so set -e stops the run when one fails.
running="$(instance_ids "$stage" running)"
if [ -z "$running" ]; then
  echo "${stage}: no running VMs"
  exit 0
fi
read -r -a ids <<<"$running"

if [ "${SLEEP_NOW:-false}" != "true" ]; then
  described="$(aws ec2 describe-instances --instance-ids "${ids[@]}" --output json)"
  now="$(date +%s)"
  tags='[.Reservations[].Instances[].Tags[]?
    | select(.Key == "last-converged").Value | select(test("^[0-9]+$")) | tonumber]'
  if [ -n "$limit" ]; then
    # Newest tag or launch in the stage. A tag in the future is ignored: counted
    # as now, it would keep the VMs up until that time. A launch time is AWS's own
    # clock, so one in the future means the VM has just started.
    since="$(jq -n --argjson now "$now" 'input | ('"$tags"' | map(select(. <= $now)))
      + [.Reservations[].Instances[].LaunchTime | sub("(\\.[0-9]+)?(Z|\\+00:00)$"; "Z")
        | fromdateiso8601 | [., $now] | min] | max' <<<"$described")"
    left=$((since + limit - now))
    if [ "$left" -gt 0 ]; then
      echo "${stage}: awake for $((now - since))s, limit ${limit}s: leaving it up, ${left}s left"
      exit 0
    fi
  else
    # Newest tag in the stage; 0 when no VM has one.
    last="$(jq -n "input | $tags | max // 0" <<<"$described")"
    remaining=$((last + grace - now))
    # A tag from a clock that runs ahead never makes the wait longer than the grace.
    [ "$remaining" -le "$grace" ] || remaining="$grace"
    if [ "$remaining" -gt 0 ]; then
      echo "${stage}: converged recently, waiting ${remaining}s"
      sleep "$remaining"
    fi
  fi
fi

echo "${stage}: stopping ${running}"
aws ec2 stop-instances --instance-ids "${ids[@]}" --output text
