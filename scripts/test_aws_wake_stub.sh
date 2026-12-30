#!/usr/bin/env bash
# Offline test of aws-wake.sh. aws, ansible and sleep are stubs that log every
# call; so are the deploy tools, which wake must never run. The aws stub keeps a
# small table of instances. Assertion letters follow the story.
# shellcheck disable=SC2329 # helpers are invoked through expect
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home"
calls="$tmp/calls"
repo="$root" # whose scripts wake uses: $root or $two
instances="$tmp/instances" # one line per VM: <short> <id> <state>
stubs=(aws ansible sleep tofu crane ansible-playbook gh git curl wget terraform packer ssh session-manager-plugin)

# two: a copy of the repo parts under test whose two stage lists give prod two VMs.
# The loops over a stage's VMs are tested there, as no real stage has two.
two="$tmp/two"
mkdir -p "$two/scripts" "$two/terraform/aws-stage-vms" "$two/ansible"
cp "$root"/scripts/aws-*.sh "$two/scripts/"
sed 's/ | prod) /) /; s/^  case .* in$/& prod) echo "prod-1 prod-2" ;;/' "$root/scripts/aws-lib.sh" >"$two/scripts/aws-lib.sh"

# Fail closed: no credentials, and (in run) a PATH of stubs plus system dirs.
for v in $(compgen -e AWS_ || true); do unset "$v"; done
unset SSM_WAIT_TRIES SSM_WAIT_DELAY HEALTH_WAIT_SECONDS HEALTH_WAIT_DELAY
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true

for t in "${stubs[@]}"; do
  cat >"$tmp/bin/$t" <<'STUB'
#!/usr/bin/env bash
echo "${0##*/} $*" >>"$CALLS"
exit 9
STUB
done
cat >"$tmp/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "sleep $*" >>"$CALLS"
STUB
# Fails for the VM FAIL_ON always, for FAIL_ONCE on its first call only.
cat >"$tmp/bin/ansible" <<'STUB'
#!/usr/bin/env bash
echo "ansible CONFIG=${ANSIBLE_CONFIG:-} MISMATCH=${ANSIBLE_HOST_PATTERN_MISMATCH:-} $*" >>"$CALLS"
[ "$1" != "deploy-anywhere-vm-${FAIL_ON:-}" ] || exit 2
[ "$1" != "deploy-anywhere-vm-${FAIL_ONCE:-}" ] || [ "$(grep -c "^ansible .* $1 " "$CALLS")" -gt 1 ] || exit 4
STUB
cat >"$tmp/bin/aws" <<'STUB'
#!/usr/bin/env bash
echo "aws $*" >>"$CALLS"
args="$*"
[ -z "${FAIL_AWS:-}" ] || [[ "$args" != *"$FAIL_AWS"* ]] || { echo "UnauthorizedOperation: stubbed" >&2; exit 254; }
set_state() { # <from,...> <to>, for the ids in the arguments
  local short id state
  while read -r short id state; do
    if [[ " $args " == *" $id "* ]]; then
      # Like EC2: a stopping instance cannot be started.
      [[ ",$1," == *",$state,"* ]] || { echo "IncorrectInstanceState: $id is $state" >&2; return 1; }
      state="$2"
    fi
    echo "$short $id $state"
  done <"$INSTANCES" >"$INSTANCES.new"
  mv "$INSTANCES.new" "$INSTANCES"
}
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
  "ec2 wait instance-stopped") set_state stopping,stopped stopped ;;
  "ec2 wait instance-running") set_state pending,running running ;;
  "ec2 start-instances "*) set_state stopped pending ;;
  "ec2 create-tags "*) ;;
  "ssm describe-instance-information "*)
    # The first poll of a run finds the agent not registered yet.
    if [ -n "${SSM_NEVER:-}" ] || [ "$(grep -c describe-instance-information "$CALLS")" -eq 1 ]; then echo None; else echo Online; fi ;;
  *) echo "unexpected aws call" >&2; exit 9 ;;
esac
STUB
chmod +x "$tmp"/bin/*

path="$tmp/bin:/usr/bin:/bin"
for t in "${stubs[@]}"; do
  [ "$(PATH="$path" command -v "$t")" = "$tmp/bin/$t" ] || { echo "FAIL: ${t} is not stubbed"; exit 1; }
done

fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
expect_not() { local name="$1"; shift; if "$@"; then bad "$name"; else ok "$name"; fi; }

# wake [VAR=value...] -- [arg...]: fresh call log; exit code in $rc.
wake() {
  local vars=()
  while [ "$1" != "--" ]; do vars+=("$1"); shift; done
  shift
  : >"$calls"; : >"$tmp/summary.md"
  rc=0
  env PATH="$path" HOME="$tmp/home" STAGE="${1:-}" CALLS="$calls" INSTANCES="$instances" \
    SSM_WAIT_TRIES=3 SSM_WAIT_DELAY=0 HEALTH_WAIT_SECONDS=1 HEALTH_WAIT_DELAY=1 \
    GITHUB_STEP_SUMMARY="$tmp/summary.md" ${vars[@]+"${vars[@]}"} \
    "$repo/scripts/aws-wake.sh" "$@" >"$tmp/out" 2>&1 || rc=$?
}
has() { grep -qF -- "$1" "$calls"; }
says() { grep -qxF -- "$1" "$tmp/out"; }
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
uri() { echo "deploy-anywhere-vm-$1 -m ansible.builtin.uri -a url=http://127.0.0.1:8080/env status_code=200"; }
tagged() { grep -Eq "^aws ec2 create-tags --resources $1 --tags Key=last-converged,Value=[0-9]+\$" "$calls"; }
only_reads() { [ -s "$calls" ] && ! grep -vq '^aws ec2 describe-instances ' "$calls"; }
no_deploy_tool() { [ -s "$calls" ] && ! grep -Eq '^(tofu|crane|ansible-playbook) ' "$calls"; }
w7() { expect "w7: no tofu, crane or ansible-playbook call ($1)" no_deploy_tool; }

# --- w1 to w6 -----------------------------------------------------------------
echo "dev i-dev stopped" >"$instances"
wake -- dev
expect "w1: stopped VM: exits 0 ($(tail -n 1 "$tmp/out"))" test "$rc" -eq 0
expect "w1: start, wait running, SSM, /env, tag, in that order" in_order \
  'start-instances --instance-ids i-dev' 'wait instance-running --instance-ids i-dev' \
  'describe-instance-information --filters Key=InstanceIds,Values=i-dev' "$(uri dev)" 'create-tags'
expect "w1: tagged last-converged=<digits>" tagged i-dev
expect "w1: polls SSM again until Online" test "$(grep -c describe-instance-information "$calls")" -eq 2
expect "w1: aws.cfg, and an unmatched host is an error" \
  grep -Eq '^ansible CONFIG=[^ ]*/ansible/aws\.cfg MISMATCH=error ' "$calls"
w7 w1

echo "dev i-dev stopping" >"$instances"
wake -- dev
expect "w2: stopping VM: waits for stopped, then starts" in_order \
  'wait instance-stopped --instance-ids i-dev' 'start-instances --instance-ids i-dev' 'wait instance-running'
expect "w2: exits 0 and tags" test "$rc $(grep -c create-tags "$calls")" = "0 1"
w7 w2

echo "dev i-dev running" >"$instances"
wake -- dev
expect_not "w3: running VM: no start-instances" has start-instances
expect "w3: health check, then tag" in_order "$(uri dev)" 'create-tags'
expect "w3: exits 0" test "$rc" -eq 0
w7 w3

: >"$instances"
nothing="nothing to wake for dev: no VMs. Promote the stage first."
wake -- dev
expect "w4: no VMs: exits 0" test "$rc" -eq 0
expect "w4: says so" says "$nothing"
expect "w4: and in the job summary" grep -qxF "$nothing" "$tmp/summary.md"
expect "w4: only looked, no other call" only_reads
w7 w4

repo="$two"
expect "two-VM copy: prod is prod-1, prod-2" test "$(bash -c '. "$1" && vms_for_stage prod' _ "$two/scripts/aws-lib.sh")" = "prod-1 prod-2"
echo "prod-1 i-prod-1 stopped" >"$instances"
wake -- prod
expect "w5: prod-2 missing: prod-1 started and checked" in_order 'start-instances --instance-ids i-prod-1' "$(uri prod-1)"
expect "w5: exits 1" test "$rc" -eq 1
expect "w5: names prod-2" says "prod-2 is missing: promote prod again"
expect_not "w5: no tag" has create-tags
w7 w5
repo="$root"

echo "dev i-dev stopped" >"$instances"
wake FAIL_ON=dev -- dev
expect "w6: unhealthy VM was asked" has "$(uri dev)"
expect "w6: exits 1" test "$rc" -eq 1
expect_not "w6: no tag" has create-tags
w7 w6

# --- a stage with two VMs, then retries and failed lookups --------------------
repo="$two"
prod() { printf '%s\n' "prod-1 i-prod-1 $1" "prod-2 i-prod-2 $2" >"$instances"; }
prod stopped stopping
wake -- prod
expect "prod: both started in one call, checked in turn" in_order \
  'start-instances --instance-ids i-prod-1 i-prod-2' "$(uri prod-1)" "$(uri prod-2)" 'create-tags'
expect "prod: both tagged" tagged "i-prod-1 i-prod-2"
prod running running
wake FAIL_ON=prod-1 -- prod
expect "prod: an unhealthy prod-1 does not hide prod-2" has "$(uri prod-2)"
expect "prod: and still exits 1 without a tag" test "$rc $(grep -c create-tags "$calls" || true)" = "1 0"
repo="$root"
echo "prod i-prod stopped" >"$instances"
wake -- prod
expect "prod: its one VM is started, checked and tagged" in_order 'start-instances --instance-ids i-prod' "$(uri prod)" 'create-tags'
expect "prod: exits 0" test "$rc" -eq 0
echo "dev i-dev running" >"$instances"
wake FAIL_ONCE=dev HEALTH_WAIT_SECONDS=60 -- dev
expect "health check is retried" test "$rc $(grep -c '^ansible ' "$calls")" = "0 2"
wake SSM_NEVER=1 -- dev
expect "SSM never Online: exits 1" test "$rc" -eq 1
expect_not "SSM never Online: no health check" has "$(uri dev)"
expect_not "SSM never Online: no tag" has create-tags
wake FAIL_AWS=describe-instances -- dev
expect_not "a failed lookup fails" test "$rc" -eq 0
expect_not "a failed lookup is not 'nothing to wake'" says "$nothing"

# --- w8 -----------------------------------------------------------------------
usage_error() { [ "$rc" -eq 2 ] && [ ! -s "$calls" ] && grep -q '^usage: ' "$tmp/out"; }
wake -- dev "$tmp"
expect "w8: a second argument is a usage error, no call" usage_error
wake --
expect "w8: no argument is a usage error, no call" usage_error
wake -- prd
expect "w8: an unknown stage is a usage error, no call" usage_error
wake -- sit
expect "w8: sit is a usage error, no call" usage_error

[ "$fail" -eq 0 ] && echo "PASS"
exit "$fail"
