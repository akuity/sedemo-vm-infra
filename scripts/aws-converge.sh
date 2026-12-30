#!/usr/bin/env bash
# Converge one stage on EC2: OpenTofu (VM lifecycle) then Ansible over SSM (app
# deploy), one VM at a time so a stage is replaced and redeployed VM by VM.
#
# Usage: scripts/aws-converge.sh <stage> <platform_dir>
#
# <platform_dir> is a checkout of rendered/deploy-anywhere-vm/<stage> with
# rollouts-demo.env and deploy.yaml (app_version, artifact, ami_id,
# base_template, vm_count) at its root.
#
# Stopped VMs are started first: a release can arrive while the demo sleeps.
# When every VM succeeded, the stage's instances are tagged last-converged.
#
# Environment:
#   aws, tofu, crane, file, yq, jq, ansible and session-manager-plugin on PATH
#   AWS credentials; registry auth via crane auth login
#   SSM_WAIT_TRIES (30), SSM_WAIT_DELAY (10)
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/aws-lib.sh
. "${root}/scripts/aws-lib.sh"

usage() {
  echo "usage: $0 <dev|qa|prod-east|prod-west> <platform_dir>" >&2
  exit 2
}

[ $# -eq 2 ] || usage
stage="$1"
vm_list="$(vms_for_stage "$stage")" || { echo "unknown stage: ${stage}" >&2; usage; }
read -r -a vms <<<"$vm_list"
platform_dir="$(cd "$2" && pwd)"

ansible_dir="${root}/ansible"
artifact_dir="${ansible_dir}/artifact"
deploy_yaml="${platform_dir}/deploy.yaml"
env_file="${platform_dir}/rollouts-demo.env"

# --- validate the pin ---------------------------------------------------------
for f in "$deploy_yaml" "$env_file"; do
  [ -f "$f" ] || { echo "missing ${f}" >&2; exit 1; }
done

field() { yq -r ".$1 // \"\"" "$deploy_yaml"; }
app_version="$(field app_version)"
artifact="$(field artifact)"
ami_id="$(field ami_id)"
base_template="$(field base_template)"
vm_count="$(field vm_count)"

for v in app_version artifact ami_id base_template vm_count; do
  [ -n "${!v}" ] || { echo "deploy.yaml has no ${v}" >&2; exit 1; }
done
[[ "$ami_id" =~ ^ami-[0-9a-f]{8,17}$ ]] || { echo "ami_id '${ami_id}' is not an AMI id" >&2; exit 1; }
if [ "$vm_count" != "${#vms[@]}" ]; then
  echo "deploy.yaml vm_count=${vm_count} but stage ${stage} has ${#vms[@]} VM(s): ${vms[*]}" >&2
  exit 1
fi
healthz_gate=false
case "$stage" in prod-east | prod-west) healthz_gate=true ;; esac

# --- job summary (written on success and failure) -----------------------------
results=("image=extracting ${artifact}")
summary() {
  local rc=$? r
  {
    echo "### converge ${stage}: $([ "$rc" -eq 0 ] && echo success || echo FAILED)"
    echo
    echo "| | |"
    echo "|---|---|"
    echo "| stage | \`${stage}\` |"
    echo "| app_version | \`${app_version}\` |"
    echo "| artifact | \`${artifact}\` |"
    echo "| base template | \`${base_template}\` (${ami_id}) |"
    echo
    echo "| VM | result |"
    echo "|---|---|"
    for r in "${results[@]}"; do echo "| ${r%%=*} | ${r#*=} |"; done
  } >>"${GITHUB_STEP_SUMMARY:-/dev/stderr}"
}
trap summary EXIT

# --- unpack the app image (before touching any VM) ----------------------------
rm -rf "$artifact_dir"
mkdir -p "$artifact_dir"
crane export --platform linux/arm64 "$artifact" - | tar -x -C "$artifact_dir"
if [ ! -f "${artifact_dir}/rollouts-demo" ]; then
  echo "${artifact} has no /rollouts-demo" >&2
  exit 1
fi
# For a single-platform image crane may ignore --platform, so check the binary.
binary_type="$(file -b "${artifact_dir}/rollouts-demo")"
if [[ "$binary_type" != *aarch64* ]]; then
  results[0]="image=no arm64 build (${artifact})"
  echo "${artifact} has no arm64 build: ${binary_type}" >&2
  exit 1
fi
results[0]="image=ok (${artifact})"

# --- start sleeping VMs -------------------------------------------------------
# The Ansible count check only sees running instances, so wait for all of them.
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
pending="$(instance_ids "$stage" pending)"
read -r -a ids <<<"${stopped} ${pending}"
[ "${#ids[@]}" -eq 0 ] || aws ec2 wait instance-running --instance-ids "${ids[@]}"

# --- tofu ---------------------------------------------------------------------
# The record is always targeted with its instance: a replaced instance gets a
# new private IP, and the record would otherwise keep the old one.
tf_apply() {
  local targets=() n
  for n in "$@"; do
    targets+=("-target=aws_instance.vm[\"${n}\"]")
  done
  for n in "$@"; do
    targets+=("-target=aws_route53_record.vm[\"${n}\"]")
  done
  tofu -chdir="$aws_tf_dir" apply -input=false -auto-approve -no-color \
    -var "stage=${stage}" -var "ami_id=${ami_id}" "${targets[@]}"
}

tf_init "$stage"

# Missing VMs are created together first, so the Ansible count check (which
# always looks at the whole stage) holds from the first VM on. Existing VMs are
# replaced one at a time below.
missing=()
for short in "${vms[@]}"; do
  id="$(instance_ids "$stage" pending,running "$short")"
  [ -n "$id" ] || missing+=("$short")
done
if [ "${#missing[@]}" -gt 0 ]; then
  echo "::group::create ${missing[*]}"
  tf_apply "${missing[@]}"
  echo "::endgroup::"
fi

# --- per VM: tofu (replace if the AMI changed), wait for SSM, deploy ----------
wait_for_ssm() {
  local short="$1" tries="${SSM_WAIT_TRIES:-30}" delay="${SSM_WAIT_DELAY:-10}" i id status
  id="$(instance_ids "$stage" pending,running "$short")"
  if [[ ! "$id" =~ ^i-[^\ ]+$ ]]; then
    echo "${short}: expected one running instance, found '${id}'" >&2
    return 1
  fi
  for ((i = 1; i <= tries; i++)); do
    status="$(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=${id}" \
      --query 'InstanceInformationList[0].PingStatus' --output text || true)"
    if [ "$status" = "Online" ]; then
      echo "${short}: SSM reports ${id} Online"
      return 0
    fi
    echo "${short}: ${id} not Online in SSM yet (${i}/${tries})"
    sleep "$delay"
  done
  echo "${short}: ${id} never came Online in SSM" >&2
  return 1
}

extra_vars="$(jq -cn \
  --arg stage "$stage" --arg artifact "$artifact" --arg app_version "$app_version" \
  --arg env_file "$env_file" --arg artifact_dir "$artifact_dir" --argjson expected_count "$vm_count" \
  --argjson healthz_gate "$healthz_gate" \
  '{stage: $stage, artifact: $artifact, app_version: $app_version, env_file: $env_file, artifact_dir: $artifact_dir,
    expected_count: $expected_count, healthz_gate: $healthz_gate}')"

for short in "${vms[@]}"; do
  last=${#results[@]}

  echo "::group::tofu ${short}"
  results[last]="${short}=tofu failed"
  tf_apply "$short"
  echo "::endgroup::"

  results[last]="${short}=not Online in SSM"
  wait_for_ssm "$short"

  echo "::group::ansible ${short}"
  results[last]="${short}=deploy failed"
  (cd "$ansible_dir" && ANSIBLE_CONFIG="${ansible_dir}/aws.cfg" \
    ansible-playbook deploy.yml --limit "deploy-anywhere-vm-${short},localhost" -e "$extra_vars")
  echo "::endgroup::"

  results[last]="${short}=ok (${app_version})"
done

# Sleep leaves a stage alone for a while after this time, so Kargo can verify it.
all="$(instance_ids "$stage" pending,running,stopping,stopped)"
read -r -a ids <<<"$all"
aws ec2 create-tags --resources "${ids[@]}" --tags "Key=last-converged,Value=$(date +%s)"
