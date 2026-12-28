#!/usr/bin/env bash
# Deregister this demo's own AMIs and delete their snapshots.
#
# Usage: scripts/aws-delete-amis.sh
#
# Needs aws and jq on PATH and AWS credentials.
set -euo pipefail

# shellcheck source=scripts/aws-lib.sh disable=SC1091
. "$(dirname "$0")/aws-lib.sh"

[ $# -eq 0 ] || { echo "usage: $0" >&2; exit 2; }

# Lookups are plain assignments, so set -e stops the run when one fails.
images="$(aws ec2 describe-images --owners self \
  --filters Name=tag:demo,Values=deploy-anywhere-vm --output json)"
# One line per image: <ami id> <snapshot id>...
list="$(jq -rn 'input | .Images[]
  | [.ImageId, (.BlockDeviceMappings[]?.Ebs.SnapshotId // empty)] | join(" ")' <<<"$images")"
if [ -z "$list" ]; then
  echo "no AMIs"
  exit 0
fi

while read -r ami snapshots; do
  # Logged first: once the AMI is gone, only this line links it to its snapshots.
  echo "deleting ${ami}, snapshots: ${snapshots:-none}"
  aws ec2 deregister-image --image-id "$ami" --output text
  for snapshot in $snapshots; do
    aws ec2 delete-snapshot --snapshot-id "$snapshot" --output text
  done
done <<<"$list"
