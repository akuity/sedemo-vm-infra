#!/usr/bin/env bash
# Offline test of aws-converge.sh and aws-lib.sh. tofu, aws, crane, file and
# ansible-playbook are stubs that log every call; the aws stub keeps a small
# table of instances, so the order of start, wait and apply matters.
# Only the last check runs the real tofu: plan-only tests with a mocked provider.
# It needs the provider on disk; once per checkout, run
#   tofu -chdir=terraform/aws-stage-vms init -backend=false
# Requires hcl2json, jq, yq and tofu. Assertion letters follow the story.
# shellcheck disable=SC2329 # helpers are invoked through expect
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp" "$root/ansible/artifact"' EXIT
mkdir -p "$tmp/bin" "$tmp/plat" "$tmp/img" "$tmp/home"
calls="$tmp/calls"
repo="$root" # whose scripts run uses: $root or $two
instances="$tmp/instances" # one line per VM: <short> <id> <state>
app=ghcr.io/akuity/sedemo-monorepo-rollouts-app:50-blue
ami="ami-0123456789abcdef0"

# two: a copy of the repo parts under test whose two stage lists give prod-east two VMs.
# The loops over a stage's VMs are tested there, as no real stage has two.
two="$tmp/two"
mkdir -p "$two/scripts" "$two/terraform/aws-stage-vms"/tests "$two/ansible"
cp "$root"/scripts/aws-*.sh "$two/scripts/"
sed 's/ | prod-east / /; s/^  case .* in$/& prod-east) echo "prod-east-1 prod-east-2" ;;/' "$root/scripts/aws-lib.sh" >"$two/scripts/aws-lib.sh"
cp "$root"/terraform/aws-stage-vms/{*.tf,.terraform.lock.hcl} "$two/terraform/aws-stage-vms/"
sed 's/"prod-east" = \["prod-east"\]/"prod-east" = ["prod-east-1", "prod-east-2"]/' "$root/terraform/aws-stage-vms/locals.tf" >"$two/terraform/aws-stage-vms/locals.tf"
sed 's/vm_names == \["prod-east"\]/vm_names == ["prod-east-1", "prod-east-2"]/' "$root/terraform/aws-stage-vms/tests/stage.tftest.hcl" \
  >"$two/terraform/aws-stage-vms/tests/stage.tftest.hcl"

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
    "$repo/scripts/aws-converge.sh" "$stage" "$tmp/plat" >"$tmp/out" 2>&1 || rc=$?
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

# A stage with two VMs, both running.
repo="$two"
platform 2
running_prod() { printf '%s\n' "prod-east-1 i-prod-east-1 running" "prod-east-2 i-prod-east-2 running" >"$instances"; }
running_prod
run prod-east
expect "prod-east converges ($(tail -n 1 "$tmp/out"))" test "$rc" -eq 0
expect "a: image exported for linux/arm64" grep -qx "crane export --platform linux/arm64 $app -" "$calls"
expect "f: prod-east-1 applied and deployed, then prod-east-2" in_order \
  '-target=aws_instance.vm["prod-east-1"]' '--limit deploy-anywhere-vm-prod-east-1,localhost' \
  '-target=aws_instance.vm["prod-east-2"]' '--limit deploy-anywhere-vm-prod-east-2,localhost'
expect "g: healthz_gate true on both VMs" test "$(grep -c '"healthz_gate":true' "$calls")" -eq 2
expect "g: expected_count 2 on both VMs" test "$(grep -c '"expected_count":2' "$calls")" -eq 2
expect "env_file passed" has '"env_file":"'"$tmp"'/plat/rollouts-demo.env"'
expect "h: every prod-east instance tagged last-converged" tagged "i-prod-east-1 i-prod-east-2"
expect "h: tag written after the last deploy" in_order '--limit deploy-anywhere-vm-prod-east-2,' 'create-tags'
expect "k: SSM Online checked between apply and playbook" ssm_before_playbook 2
expect "k: polls again until Online" test "$(grep -c 'describe-instance-information' "$calls")" -eq 3
expect "l: ANSIBLE_CONFIG is ansible/aws.cfg" test "$(grep -c '^ansible-playbook ANSIBLE_CONFIG=[^ ]*/ansible/aws\.cfg ' "$calls")" -eq 2
expect "m: prod-east applies target instance and record" applies_paired 2
expect "state key and variables" in_order '-backend-config=key=deploy-anywhere-vm/prod-east/terraform.tfstate' "-var stage=prod-east -var ami_id=$ami"
expect_not "running VMs are not started" has 'start-instances'
expect "summary records success" grep -qF '| prod-east-2 | ok (50-blue) |' "$tmp/summary.md"

# prod-east, prod-east-1 deploy fails.
run prod-east FAIL_ON=prod-east-1
expect "f: prod-east-1 failure fails converge" test "$rc" -ne 0
expect "f: prod-east-1 playbook did run" has '--limit deploy-anywhere-vm-prod-east-1,'
expect_not "f: prod-east-2 not applied" has '["prod-east-2"]'
expect_not "f: prod-east-2 not deployed" has '--limit deploy-anywhere-vm-prod-east-2'
expect_not "i: no last-converged tag after a failure" has 'last-converged'
expect "summary records failure" grep -qF '| prod-east-1 | deploy failed |' "$tmp/summary.md"
run prod-east FAIL_ON=prod-east-2
expect_not "i: no last-converged tag when only prod-east-2 fails" has 'last-converged'

# SSM never comes up.
run prod-east SSM_NEVER=1
expect "k: SSM never Online fails converge" test "$rc" -ne 0
expect_not "k: no playbook without SSM" has 'ansible-playbook'

# prod-east, no VM exists, then only prod-east-2 missing.
: >"$instances"
run prod-east
expect "prod-east from nothing converges" test "$rc" -eq 0
expect "m: prod-east create targets instance and record" applies_paired 3
expect "missing VMs created in one apply first" grep -qF '["prod-east-1"] -target=aws_instance.vm["prod-east-2"]' <(grep -m1 ' apply ' "$calls")
echo "prod-east-1 i-prod-east-1 running" >"$instances"
run prod-east
expect "only the missing VM is created first" in_order '["prod-east-2"]' '["prod-east-1"]'

# prod-east as it is: one VM named prod-east.
repo="$root"
platform 1
echo "prod-east i-prod-east running" >"$instances"
run prod-east
expect "prod-east: its one VM is applied, deployed and tagged" in_order \
  '-target=aws_instance.vm["prod-east"] -target=aws_route53_record.vm["prod-east"]' '--limit deploy-anywhere-vm-prod-east,localhost' 'create-tags --resources i-prod-east --tags'
expect "prod-east: healthz gate on, one VM expected" has '"expected_count":1,"healthz_gate":true'
expect "prod-east: looked up by its stage and Name tags" has \
  'Name=tag:stage,Values=prod-east Name=instance-state-name,Values=pending,running Name=tag:Name,Values=deploy-anywhere-vm-prod-east '
expect "prod-east: converge succeeds" test "$rc" -eq 0
platform 2
run prod-east
expect "prod-east: vm_count 2 exits 1, no tofu or aws call" rejected
platform 1
echo "prod-west i-prod-west running" >"$instances"
run prod-west
expect "prod-west: its one VM is applied, deployed and tagged" in_order \
  '-target=aws_instance.vm["prod-west"]' '--limit deploy-anywhere-vm-prod-west,localhost' 'create-tags --resources i-prod-west --tags'
expect "prod-west: healthz gate on, one VM expected" has '"expected_count":1,"healthz_gate":true'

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
platform 1
for stage in sit uat prod prod-approval prod-east-1 bogus; do
  run "$stage"
  expect "${stage} is refused with the usage text, no call at all" test "$rc" -eq 2 -a ! -s "$calls" -a \
    "$(grep -c '^usage: .*<dev|qa|prod-east|prod-west> ' "$tmp/out")" -eq 1
done

# The stage lists agree, here and in the copy with two prod-east VMs.
# lists_are <repo> <prod-east's VMs>: both lists hold exactly this, dev, qa and prod-west.
lists_are() {
  local json stage want
  json="$(hcl2json "$1/terraform/aws-stage-vms/locals.tf" | jq -c '.locals[] | select(.vms).vms')"
  [ "$(jq -r 'keys | join(" ")' <<<"$json")" = "dev prod-east prod-west qa" ] || return 1
  for stage in dev qa prod-east prod-west; do
    want="$stage"
    [ "$stage" != prod-east ] || want="$2"
    [ "$(jq -r --arg s "$stage" '.[$s] | join(" ")' <<<"$json")" = "$want" ] || return 1
    [ "$(vms_of "$1" "$stage")" = "$want" ] || return 1
  done
}
vms_of() { bash -c '. "$1/scripts/aws-lib.sh" && vms_for_stage "$2"' _ "$1" "$2"; }
expect "j: locals.tf and vms_for_stage: dev, qa, prod-east, prod-west, one VM each" lists_are "$root" prod-east
expect "j: two-VM copy: both lists give prod-east-1, prod-east-2" lists_are "$two" "prod-east-1 prod-east-2"
for stage in sit uat prod prod-approval prod-east-1; do
  expect_not "j: vms_for_stage refuses ${stage}" vms_of "$root" "$stage"
done

# The OpenTofu tests hold with two prod-east VMs: names in order, different subnets.
mkdir "$two/terraform/aws-stage-vms/.terraform"
ln -s "$root/terraform/aws-stage-vms/.terraform/providers" "$two/terraform/aws-stage-vms/.terraform/providers"
tofu -chdir="$two/terraform/aws-stage-vms" test -no-color >"$tmp/out" 2>&1 || cat "$tmp/out"
expect "two-VM copy: tofu test passes" grep -Eq '^Success! [1-9][0-9]* passed, 0 failed\.$' "$tmp/out"
expect "two-VM copy: two VMs in different subnets" grep -q 'run "prod_east_vms_named_and_in_different_subnets"... pass' "$tmp/out"

[ "$fail" -eq 0 ] && echo "PASS"
exit "$fail"
