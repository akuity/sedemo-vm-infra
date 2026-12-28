#!/usr/bin/env bash
# Offline test of aws-converge.sh and aws-lib.sh. tofu, aws, crane, file and
# ansible-playbook are stubs that log every call; the aws stub keeps a small
# table of instances, so the order of start, wait and apply matters.
# Requires hcl2json, jq and yq. Assertion letters follow the story.
# shellcheck disable=SC2329 # helpers are invoked through expect
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp" "$root/ansible/artifact"' EXIT
mkdir -p "$tmp/bin" "$tmp/plat" "$tmp/img" "$tmp/home"
calls="$tmp/calls"
instances="$tmp/instances" # one line per VM: <short> <id> <state>
app=ghcr.io/akuity/sedemo-monorepo-rollouts-app:50-blue
ami="ami-0123456789abcdef0"

# Fail closed: no credentials, and (in run) a PATH of stubs plus system dirs.
for v in $(compgen -e AWS_ || true); do unset "$v"; done
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true

printf '#!/bin/sh\n' >"$tmp/img/rollouts-demo"
printf '<html></html>\n' >"$tmp/img/index.html"
tar -C "$tmp/img" -cf "$tmp/image.tar" rollouts-demo index.html

ln -s "$(command -v yq)" "$tmp/bin/yq"
ln -s "$(command -v jq)" "$tmp/bin/jq"

cat >"$tmp/bin/crane" <<'STUB'
#!/usr/bin/env bash
echo "crane $*" >>"$CALLS"
cat "$STUB_DIR/image.tar"
STUB
cat >"$tmp/bin/file" <<'STUB'
#!/usr/bin/env bash
echo "file $*" >>"$CALLS"
echo "ELF 64-bit LSB executable, ${FILE_ARCH:-ARM aarch64}, version 1 (SYSV), statically linked"
STUB
cat >"$tmp/bin/tofu" <<'STUB'
#!/usr/bin/env bash
echo "tofu $*" >>"$CALLS"
[[ " $* " == *" apply "* ]] || exit 0
for a in "$@"; do
  [[ "$a" == '-target=aws_instance.vm["'* ]] || continue
  short="${a#*\"}"; short="${short%\"*}"
  grep -q "^$short " "$INSTANCES" || echo "$short i-$short running" >>"$INSTANCES"
done
STUB
cat >"$tmp/bin/aws" <<'STUB'
#!/usr/bin/env bash
echo "aws $*" >>"$CALLS"
set_state() { # <from> <to>, for the ids in the arguments
  local short id state
  while read -r short id state; do
    if [[ " $args " == *" $id "* ]]; then
      # Like EC2: a stopping instance cannot be started.
      [ "$state" = "$1" ] || { echo "IncorrectInstanceState: $id is $state" >&2; return 1; }
      state="$2"
    fi
    echo "$short $id $state"
  done <"$INSTANCES" >"$INSTANCES.new"
  mv "$INSTANCES.new" "$INSTANCES"
}
args="$*"
case "$1 $2 ${3:-}" in
  "ec2 describe-instances "*)
    [[ "$args" == *"Name=tag:demo,Values=deploy-anywhere-vm "* ]] || exit 9
    [[ "$args" == *"Name=tag:stage,Values=$STAGE "* ]] || exit 9
    states=""; name=""
    for a in "$@"; do
      case "$a" in
        Name=instance-state-name,Values=*) states=",${a##*=}," ;;
        Name=tag:Name,Values=*) name="${a##*=}" ;;
      esac
    done
    sep=""
    while read -r short id state; do
      [[ "$states" == *",$state,"* ]] || continue
      [ -z "$name" ] || [ "$name" = "deploy-anywhere-vm-$short" ] || continue
      printf '%s%s' "$sep" "$id"; sep=$'\t'
    done <"$INSTANCES"
    echo ;;
  "ec2 wait instance-stopped") set_state stopping stopped ;;
  "ec2 wait instance-running") ;;
  "ec2 start-instances "*) set_state stopped running ;;
  "ec2 create-tags "*) ;;
  "ssm describe-instance-information "*)
    # The first poll of a run finds the agent not registered yet.
    if [ -n "${SSM_NEVER:-}" ] || [ "$(grep -c describe-instance-information "$CALLS")" -eq 1 ]; then echo None; else echo Online; fi ;;
  *) echo "unexpected aws call" >&2; exit 9 ;;
esac
STUB
cat >"$tmp/bin/ansible-playbook" <<'STUB'
#!/usr/bin/env bash
echo "ansible-playbook ANSIBLE_CONFIG=${ANSIBLE_CONFIG:-} $*" >>"$CALLS"
[ -z "${FAIL_ON:-}" ] || [[ "$*" != *"--limit deploy-anywhere-vm-$FAIL_ON,"* ]] || exit 2
STUB
for t in gh curl terraform ansible-inventory session-manager-plugin; do
  cat >"$tmp/bin/$t" <<'STUB'
#!/usr/bin/env bash
echo "UNEXPECTED ${0##*/} $*" >>"$CALLS"
exit 9
STUB
done
chmod +x "$tmp"/bin/{crane,file,tofu,aws,ansible-playbook,gh,curl,terraform,ansible-inventory,session-manager-plugin}

fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
expect_not() { local name="$1"; shift; if "$@"; then bad "$name"; else ok "$name"; fi; }

platform() { # <vm_count> [ami_id line]
  printf '%s\n' "app_version: 50-blue" "artifact: $app" "${2-ami_id: $ami}" \
    "base_template: ubuntu-2404-arm64-base-202612280000" "vm_count: $1" >"$tmp/plat/deploy.yaml"
  printf 'COLOR=blue\nSEMVER=50-blue\n' >"$tmp/plat/rollouts-demo.env"
}
# run <stage> [VAR=value...]: converge with a fresh call log; exit code in $rc.
run() {
  local stage="$1"; shift
  : >"$calls"; : >"$tmp/summary.md"
  rc=0
  env "$@" PATH="$tmp/bin:/usr/bin:/bin" HOME="$tmp/home" STAGE="$stage" CALLS="$calls" INSTANCES="$instances" \
    STUB_DIR="$tmp" SSM_WAIT_TRIES=3 SSM_WAIT_DELAY=0 GITHUB_STEP_SUMMARY="$tmp/summary.md" \
    "$root/scripts/aws-converge.sh" "$stage" "$tmp/plat" >"$tmp/out" 2>&1 || rc=$?
}
has() { grep -qF -- "$1" "$calls"; }
# Line number of the first call containing the text; empty when there is none.
pos() { grep -nF -m1 -- "$1" "$calls" | cut -d: -f1 || true; }
# in_order <text>...: every text was logged, each first seen after the one before.
in_order() {
  local prev=0 p t
  for t in "$@"; do
    p="$(pos "$t")"
    [ -n "$p" ] && [ "$p" -gt "$prev" ] || return 1
    prev="$p"
  done
}
cloud_calls() { grep -Eq '^(tofu|aws) ' "$calls"; }
rejected() { [ "$rc" -eq 1 ] && ! cloud_calls; }

# Every apply pairs the instance and record targets, and covers only $1's VMs.
applies_paired() {
  local line word inst rec n=0
  while IFS= read -r line; do
    n=$((n + 1)); inst=""; rec=""
    for word in $line; do
      case "$word" in
        '-target=aws_instance.vm["'*'"]') inst="$inst ${word#*.vm}" ;;
        '-target=aws_route53_record.vm["'*'"]') rec="$rec ${word#*.vm}" ;;
        -target*) return 1 ;;
      esac
    done
    [ -n "$inst" ] && [ "$inst" = "$rec" ] || return 1
  done < <(grep -E '^tofu .* apply ' "$calls" || true)
  [ "$n" -eq "$1" ]
}
# Each playbook run follows an SSM check of the same VM made after the last apply.
ssm_before_playbook() {
  awk -v want="$1" '
    /^tofu .* apply / { seen = "" }
    /^aws ssm describe-instance-information / { seen = $0 }
    /^ansible-playbook / {
      n++
      match($0, /--limit deploy-anywhere-vm-[a-z0-9-]+/)
      short = substr($0, RSTART + 27, RLENGTH - 27)
      if (!index(seen " ", "Values=i-" short " ")) bad = 1
    }
    END { exit !(n == want && !bad) }' "$calls"
}
tagged() { grep -Eq "^aws ec2 create-tags --resources $1 --tags Key=last-converged,Value=[0-9]+\$" "$calls"; }

# prod, both VMs running.
platform 2
running_prod() { printf '%s\n' "prod-1 i-prod-1 running" "prod-2 i-prod-2 running" >"$instances"; }
running_prod
run prod
expect "prod converges ($(tail -n 1 "$tmp/out"))" test "$rc" -eq 0
expect "a: image exported for linux/arm64" grep -qx "crane export --platform linux/arm64 $app -" "$calls"
expect "f: prod-1 applied and deployed, then prod-2" in_order \
  '-target=aws_instance.vm["prod-1"]' '--limit deploy-anywhere-vm-prod-1,localhost' \
  '-target=aws_instance.vm["prod-2"]' '--limit deploy-anywhere-vm-prod-2,localhost'
expect "g: healthz_gate true on both VMs" test "$(grep -c '"healthz_gate":true' "$calls")" -eq 2
expect "g: expected_count 2 on both VMs" test "$(grep -c '"expected_count":2' "$calls")" -eq 2
expect "env_file passed" has '"env_file":"'"$tmp"'/plat/rollouts-demo.env"'
expect "h: every prod instance tagged last-converged" tagged "i-prod-1 i-prod-2"
expect "h: tag written after the last deploy" in_order '--limit deploy-anywhere-vm-prod-2,' 'create-tags'
expect "k: SSM Online checked between apply and playbook" ssm_before_playbook 2
expect "k: polls again until Online" test "$(grep -c 'describe-instance-information' "$calls")" -eq 3
expect "l: ANSIBLE_CONFIG is ansible/aws.cfg" test "$(grep -c '^ansible-playbook ANSIBLE_CONFIG=[^ ]*/ansible/aws\.cfg ' "$calls")" -eq 2
expect "m: prod applies target instance and record" applies_paired 2
expect "state key and variables" in_order '-backend-config=key=deploy-anywhere-vm/prod/terraform.tfstate' "-var stage=prod -var ami_id=$ami"
expect_not "running VMs are not started" has 'start-instances'
expect "summary records success" grep -qF '| prod-2 | ok (50-blue) |' "$tmp/summary.md"

# prod, prod-1 deploy fails.
run prod FAIL_ON=prod-1
expect "f: prod-1 failure fails converge" test "$rc" -ne 0
expect "f: prod-1 playbook did run" has '--limit deploy-anywhere-vm-prod-1,'
expect_not "f: prod-2 not applied" has '["prod-2"]'
expect_not "f: prod-2 not deployed" has '--limit deploy-anywhere-vm-prod-2'
expect_not "i: no last-converged tag after a failure" has 'last-converged'
expect "summary records failure" grep -qF '| prod-1 | deploy failed |' "$tmp/summary.md"
run prod FAIL_ON=prod-2
expect_not "i: no last-converged tag when only prod-2 fails" has 'last-converged'

# SSM never comes up.
run prod SSM_NEVER=1
expect "k: SSM never Online fails converge" test "$rc" -ne 0
expect_not "k: no playbook without SSM" has 'ansible-playbook'

# prod, no VM exists, then only prod-2 missing.
: >"$instances"
run prod
expect "prod from nothing converges" test "$rc" -eq 0
expect "m: prod create targets instance and record" applies_paired 3
expect "missing VMs created in one apply first" grep -qF '["prod-1"] -target=aws_instance.vm["prod-2"]' <(grep -m1 ' apply ' "$calls")
echo "prod-1 i-prod-1 running" >"$instances"
run prod
expect "only the missing VM is created first" in_order '["prod-2"]' '["prod-1"]'

# dev, one VM: running, missing, stopped, stopping.
platform 1
echo "dev i-dev running" >"$instances"
run dev
expect "m: dev apply targets instance and record" applies_paired 1
expect "dev has no healthz gate" has '"expected_count":1,"healthz_gate":false'
expect "h: dev instance tagged last-converged" tagged "i-dev"
: >"$instances"
run dev
expect "m: dev create targets instance and record" applies_paired 2
echo "dev i-dev stopped" >"$instances"
run dev
expect "d: stopped VM started before the first apply" in_order 'start-instances --instance-ids i-dev' 'wait instance-running --instance-ids i-dev' ' apply '
expect "d: converge of a stopped VM succeeds" test "$rc" -eq 0
echo "dev i-dev stopping" >"$instances"
run dev
expect "e: stopping VM waited for, then started" in_order 'wait instance-stopped --instance-ids i-dev' 'start-instances --instance-ids i-dev' ' apply '
expect "e: converge of a stopping VM succeeds" test "$rc" -eq 0

# Rejected before any VM is touched.
run dev FILE_ARCH=x86-64
expect "b: non-aarch64 binary exits 1, no tofu or aws call" rejected
expect "b: the binary was checked" has 'file '
platform 1 "other: x"
run dev
expect "c: missing ami_id exits 1, no tofu or aws call" rejected
platform 1 "ami_id: 9101"
run dev
expect "c: malformed ami_id exits 1, no tofu or aws call" rejected
platform 1
rm "$tmp/plat/rollouts-demo.env"
run dev
expect "missing rollouts-demo.env exits 1, no tofu or aws call" rejected

# The stage lists agree.
locals_json="$(hcl2json "$root/terraform/aws-stage-vms/locals.tf")"
list() { bash -c '. "$1" && vms_for_stage "$2"' _ "$root/scripts/aws-lib.sh" "$1" 2>/dev/null || true; }
for stage in dev qa sit uat prod; do
  want="$(jq -r --arg s "$stage" '[.locals[] | select(.vms) | .vms[$s][]] | join(" ")' <<<"$locals_json")"
  expect "j: ${stage} list equals locals.tf (${want})" test -n "$want" -a "$(list "$stage")" = "$want"
done
expect "j: locals.tf has no other stage" test "$(jq -r '[.locals[] | select(.vms) | .vms | keys[]] | sort | join(" ")' <<<"$locals_json")" = "dev prod qa sit uat"

[ "$fail" -eq 0 ] && echo "PASS"
exit "$fail"
