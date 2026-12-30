#!/usr/bin/env bash
# Destroy everything in one stage's OpenTofu state, and nothing else. Safe to
# run again: an empty or never-created state has nothing to destroy.
#
# Usage: scripts/aws-destroy.sh <stage>
#
# Needs tofu on PATH and AWS credentials.
set -euo pipefail

# shellcheck source=scripts/aws-lib.sh disable=SC1091
. "$(dirname "$0")/aws-lib.sh"

stage="${1:-}"
if [ $# -ne 1 ] || ! vms_for_stage "$stage" >/dev/null; then
  echo "usage: $0 <dev|qa|prod-east|prod-west>" >&2
  exit 2
fi

tf_init "$stage"
# ami_id is required but unused by a destroy, so it gets a placeholder.
# shellcheck disable=SC2154 # aws_tf_dir comes from aws-lib.sh
tofu -chdir="$aws_tf_dir" destroy -input=false -auto-approve -no-color \
  -var "stage=${stage}" -var ami_id=ami-00000000
