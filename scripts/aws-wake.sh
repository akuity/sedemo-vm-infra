#!/usr/bin/env bash
# Start one stage's existing EC2 instances and wait until the app answers.
#
# Usage: scripts/aws-wake.sh <stage>
#
# Waking never changes what is deployed and never creates a VM: only a Kargo
# promotion does. The app's systemd unit is enabled, so it starts with the VM.
# Run it under the stage's lock, which converge and sleep also take.
#
# Exits 0 when every VM of the stage is healthy, or when the stage has no VMs;
# exits 1 when a VM is missing or unhealthy.
#
# Environment:
#   aws, ansible and session-manager-plugin on PATH; AWS credentials
#   SSM_WAIT_TRIES (30), SSM_WAIT_DELAY (10)
#   HEALTH_WAIT_SECONDS (300), HEALTH_WAIT_DELAY (10)
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/aws-lib.sh disable=SC1091
. "${root}/scripts/aws-lib.sh"

stage="${1:-}"
if [ $# -ne 1 ] || ! vm_list="$(vms_for_stage "$stage")"; then
  echo "usage: $0 <dev|qa|sit|uat|prod>" >&2
  exit 2
fi
read -r -a vms <<<"$vm_list"
ansible_dir="${root}/ansible"
existing=pending,running,stopping,stopped

# Lookups are plain assignments, so set -e stops the run when one fails.
found="$(instance_ids "$stage" "$existing")"
if [ -z "$found" ]; then
  message="nothing to wake for ${stage}: no VMs. Promote the stage first."
  echo "$message"
  [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$message" >>"$GITHUB_STEP_SUMMARY"
  exit 0
fi
read -r -a all <<<"$found"

# --- start --------------------------------------------------------------------
stopping="$(instance_ids "$stage" stopping)"
if [ -n "$stopping" ]; then
  read -r -a ids <<<"$stopping"
  echo "waiting for ${stopping} to stop"
  aws ec2 wait instance-stopped --instance-ids "${ids[@]}"
fi
stopped="$(instance_ids "$stage" stopped)"
if [ -n "$stopped" ]; then
  read -r -a ids <<<"$stopped"
  echo "starting ${stopped}"
  aws ec2 start-instances --instance-ids "${ids[@]}" --output text
fi
aws ec2 wait instance-running --instance-ids "${all[@]}"

# --- check every VM -----------------------------------------------------------
wait_for_ssm() { # <short> <instance id>
  local tries="${SSM_WAIT_TRIES:-30}" delay="${SSM_WAIT_DELAY:-10}" i status
  for ((i = 1; i <= tries; i++)); do
    status="$(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$2" \
      --query 'InstanceInformationList[0].PingStatus' --output text || true)"
    if [ "$status" = "Online" ]; then
      echo "$1: SSM reports $2 Online"
      return 0
    fi
    echo "$1: $2 not Online in SSM yet (${i}/${tries})"
    sleep "$delay"
  done
  echo "$1: $2 never came Online in SSM" >&2
  return 1
}

# The VM asks itself, because a hosted runner cannot reach private addresses.
# By default Ansible exits 0 when no host matches; that must be a failure here.
wait_for_health() { # <short>
  local limit="${HEALTH_WAIT_SECONDS:-300}" delay="${HEALTH_WAIT_DELAY:-10}" start=$SECONDS
  until (cd "$ansible_dir" && ANSIBLE_CONFIG="${ansible_dir}/aws.cfg" ANSIBLE_HOST_PATTERN_MISMATCH=error \
    ansible "deploy-anywhere-vm-$1" -m ansible.builtin.uri -a 'url=http://127.0.0.1:8080/env status_code=200'); do
    if ((SECONDS - start + delay >= limit)); then
      echo "$1: /env never answered 200" >&2
      return 1
    fi
    echo "$1: /env does not answer 200 yet"
    sleep "$delay"
  done
  echo "$1: healthy"
}

# One bad VM does not stop the checks of the others.
failed=false
for short in "${vms[@]}"; do
  id="$(instance_ids "$stage" "$existing" "$short")"
  if [ -z "$id" ]; then
    echo "${short} is missing: promote ${stage} again" >&2
    failed=true
  elif [[ "$id" == *" "* ]]; then
    echo "${short}: expected one instance, found '${id}'" >&2
    failed=true
  elif ! wait_for_ssm "$short" "$id" || ! wait_for_health "$short"; then
    failed=true
  fi
done
[ "$failed" = false ] || exit 1

# Sleep leaves a stage alone for a while after this time. Here the tag records
# the wake, not a deploy: a wake just before the nightly sleep keeps its grace.
aws ec2 create-tags --resources "${all[@]}" --tags "Key=last-converged,Value=$(date +%s)"
