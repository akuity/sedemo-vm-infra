#!/usr/bin/env bash
# Offline check of the AWS Ansible config: inventory/aws_ec2.yml's keyed_groups
# and compose against a canned instances (RFC 5737 documentation addresses only),
# its filters, aws.cfg and aws-requirements.yml. Makes no AWS call.
# Requires yq (mikefarah), jq and python3.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../inventory/aws_ec2.yml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

[ -f "$src" ] || { echo "FAIL: inventory/aws_ec2.yml is missing"; exit 1; }

# What the amazon.aws.aws_ec2 plugin supplies for one instance.
cat > "$tmp/hosts.yml" <<'YAML'
all:
  hosts:
    deploy-anywhere-vm-dev:
      tags: {stage: dev, demo: deploy-anywhere-vm, Name: deploy-anywhere-vm-dev}
      private_ip_address: 192.0.2.10
      instance_id: i-0123456789abcdef0
    deploy-anywhere-vm-prod-east:
      tags: {stage: prod-east, demo: deploy-anywhere-vm, Name: deploy-anywhere-vm-prod-east}
      private_ip_address: 192.0.2.11
      instance_id: i-0123456789abcdef1
YAML

# Same keyed_groups/compose as the EC2 inventory, via the constructed plugin.
yq '{"plugin": "ansible.builtin.constructed", "strict": true,
     "keyed_groups": .keyed_groups, "compose": .compose}' \
  "$src" > "$tmp/inv.constructed.yml"

ANSIBLE_INVENTORY_ENABLED=ansible.builtin.yaml,ansible.builtin.constructed \
  ansible-inventory -i "$tmp/hosts.yml" -i "$tmp/inv.constructed.yml" --list \
  | jq 'walk(if type == "object" and has("__ansible_unsafe") then .__ansible_unsafe else . end)' > "$tmp/inv.json"

fail=0
check() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1 (got '$2', want '$3')"; fail=1; fi; }
hostvar() { jq -r --arg v "$1" '._meta.hostvars["deploy-anywhere-vm-dev"][$v] // ""' "$tmp/inv.json"; }

check "group tag_stage_dev" "$(jq -c '.tag_stage_dev.hosts' "$tmp/inv.json")" '["deploy-anywhere-vm-dev"]'
check "stage=prod-east is group tag_stage_prod_east" "$(jq -c '.tag_stage_prod_east.hosts' "$tmp/inv.json")" '["deploy-anywhere-vm-prod-east"]'
check "ansible_host" "$(hostvar ansible_host)" "192.0.2.10"
check "ansible_aws_ssm_instance_id" "$(hostvar ansible_aws_ssm_instance_id)" "i-0123456789abcdef0"
check "ansible_connection" "$(hostvar ansible_connection)" "amazon.aws.aws_ssm"
check "ansible_aws_ssm_bucket_name" "$(hostvar ansible_aws_ssm_bucket_name)" "sedemo-deploy-anywhere-vm-ssm-218691292270"
check "ansible_aws_ssm_region" "$(hostvar ansible_aws_ssm_region)" "us-west-2"

# The canned host skips the EC2 query, so read these settings from the file.
yq -o=json '.' "$src" > "$tmp/src.json"
check "plugin and region" "$(jq -c '[.plugin, .regions]' "$tmp/src.json")" '["amazon.aws.aws_ec2",["us-west-2"]]'
check "hosts named by tag Name" "$(jq -c '.hostnames' "$tmp/src.json")" '["tag:Name"]'
check "filter tag:demo" "$(jq -c '.filters["tag:demo"]' "$tmp/src.json")" '"deploy-anywhere-vm"'
check "filter instance-state-name" "$(jq -c '.filters["instance-state-name"]' "$tmp/src.json")" '["running"]'

cfg() { python3 -c 'import configparser, sys; c = configparser.ConfigParser(); c.read(sys.argv[1]); print(c.get(sys.argv[2], sys.argv[3], fallback=""))' "$here/../aws.cfg" "$1" "$2"; }
check "aws.cfg inventory" "$(cfg defaults inventory)" "inventory/aws_ec2.yml"
check "aws.cfg enable_plugins" "$(cfg inventory enable_plugins)" "amazon.aws.aws_ec2"
# Effective settings, as Ansible resolves them. Session Manager's shell runs as
# its own user (ssm-user) and the SSM plugin ignores remote_user, so temp files
# must not go under a home directory, and a remote_user would only mislead.
ansible_config() { env -u ANSIBLE_REMOTE_TMP -u ANSIBLE_REMOTE_TEMP -u ANSIBLE_REMOTE_USER \
  ANSIBLE_CONFIG="$here/../aws.cfg" ANSIBLE_DEPRECATION_WARNINGS=False ansible-config dump --format json "$@"; }
ansible_config -t shell > "$tmp/shell.json"
ansible_config > "$tmp/base.json"
check "aws.cfg effective remote_tmp" "$(jq -r '.[] | .sh? // empty | .[] | select(.name == "remote_tmp").value' "$tmp/shell.json")" "/tmp"
check "aws.cfg effective remote_user" "$(jq -c '.[] | select(.name == "DEFAULT_REMOTE_USER").value' "$tmp/base.json")" "null"
check "aws-requirements.yml pin" "$(yq -o=json '.collections' "$here/../aws-requirements.yml" | jq -c '.')" '[{"name":"amazon.aws","version":"12.1.0"}]'

[ "$fail" -eq 0 ] && echo "PASS"
exit "$fail"
