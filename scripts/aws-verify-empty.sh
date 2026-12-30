#!/usr/bin/env bash
# Check that no instance, volume or A record of this demo is left. Lists what it
# finds and exits 1; a failed lookup also fails the check. AMIs are not checked.
#
# Usage: scripts/aws-verify-empty.sh
#
# Needs aws and jq on PATH and AWS credentials.
set -euo pipefail

# shellcheck source=scripts/aws-lib.sh disable=SC1091
. "$(dirname "$0")/aws-lib.sh"

[ $# -eq 0 ] || { echo "usage: $0" >&2; exit 2; }

zone=deploy-anywhere-vm.internal
demo=Name=tag:demo,Values=deploy-anywhere-vm

# Lookups are plain assignments, so set -e stops the run when one fails: an
# error must never read as "nothing left". jq's input fails on empty output.
json="$(aws ec2 describe-instances --filters "$demo" --output json)"
instances="$(jq -rn 'input | .Reservations[].Instances[] | select(.State.Name != "terminated")
  | "instance \(.InstanceId) \(.State.Name)"' <<<"$json")"

json="$(aws ec2 describe-volumes --filters "$demo" --output json)"
volumes="$(jq -rn 'input | .Volumes[] | "volume \(.VolumeId) \(.State)"' <<<"$json")"

# The listing starts at the zone's name but goes on to later ones.
json="$(aws route53 list-hosted-zones-by-name --dns-name "$zone" --output json)"
zone_ids="$(jq -rn --arg name "${zone}." 'input | .HostedZones[] | select(.Name == $name).Id' <<<"$json")"
[ -n "$zone_ids" ] || echo "zone ${zone} does not exist, so it has no records"
records=""
for id in $zone_ids; do
  json="$(aws route53 list-resource-record-sets --hosted-zone-id "$id" --output json)"
  records+="$(jq -rn 'input | .ResourceRecordSets[] | select(.Type == "A") | "A record \(.Name)"' <<<"$json")"$'\n'
done

left="$(printf '%s\n' "$instances" "$volumes" "$records" | sed '/^$/d')"
if [ -n "$left" ]; then
  echo "left over:"
  echo "$left"
  exit 1
fi
echo "empty: no instances, volumes or A records left"
