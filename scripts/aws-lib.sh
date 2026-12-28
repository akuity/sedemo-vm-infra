#!/usr/bin/env bash
# Helpers shared by the deploy-anywhere-vm scripts. Source this file.

export AWS_REGION=us-west-2
aws_tf_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../terraform/aws-stage-vms" && pwd)"

# vms_for_stage <stage>: VM short names in rollout order, on one line. Must equal
# local.vms in terraform/aws-stage-vms/locals.tf (test_aws_converge_stub.sh checks).
vms_for_stage() {
  case "$1" in
    dev | qa | sit | uat) echo "$1" ;;
    prod) echo "prod-1 prod-2" ;;
    *) return 1 ;;
  esac
}

# instance_ids <stage> <state,...> [short]: ids of the stage's instances in the
# given states, on one line; empty when there are none. A short name selects one VM.
instance_ids() {
  local filters=("Name=tag:demo,Values=deploy-anywhere-vm" "Name=tag:stage,Values=$1"
    "Name=instance-state-name,Values=$2")
  [ -z "${3:-}" ] || filters+=("Name=tag:Name,Values=deploy-anywhere-vm-$3")
  aws ec2 describe-instances --filters "${filters[@]}" \
    --query 'Reservations[].Instances[].InstanceId' --output text | xargs
}

# tf_init <stage>: select the stage's state.
tf_init() {
  tofu -chdir="$aws_tf_dir" init -input=false -reconfigure -no-color \
    "-backend-config=key=deploy-anywhere-vm/$1/terraform.tfstate"
}
