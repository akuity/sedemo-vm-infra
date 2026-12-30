#!/usr/bin/env bash
# Offline test of aws-sleep.sh, aws-destroy.sh, aws-delete-amis.sh and
# aws-verify-empty.sh. tofu, aws and sleep are stubs that log every call; the
# aws stub answers from JSON fixtures and applies the filters it is given.
# Requires jq. Assertion letters follow the story.
# shellcheck disable=SC2329 # helpers are invoked through expect
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home"
calls="$tmp/calls"
repo="$root" # whose scripts run uses: $root or $two
stubs=(tofu aws sleep gh curl wget terraform packer kubectl kargo ssh session-manager-plugin)

# two: a copy of the repo parts under test whose two stage lists give prod-east two VMs.
# The loops over a stage's VMs are tested there, as no real stage has two.
two="$tmp/two"
mkdir -p "$two/scripts" "$two/terraform/aws-stage-vms"
cp "$root"/scripts/aws-*.sh "$two/scripts/"
sed 's/ | prod-east / /; s/^  case .* in$/& prod-east) echo "prod-east-1 prod-east-2" ;;/' "$root/scripts/aws-lib.sh" >"$two/scripts/aws-lib.sh"

# Fail closed: no credentials, and (in run) a PATH of stubs plus system dirs.
for v in $(compgen -e AWS_ || true); do unset "$v"; done
unset SLEEP_GRACE_SECONDS SLEEP_NOW SLEEP_AFTER_SECONDS
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true

for t in "${stubs[@]}"; do
  cat >"$tmp/bin/$t" <<'STUB'
#!/usr/bin/env bash
echo "UNEXPECTED ${0##*/} $*" >>"$CALLS"
exit 9
STUB
done
cat >"$tmp/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "sleep $*" >>"$CALLS"
STUB
# State is one file per backend key; a missing file is a never-created state.
cat >"$tmp/bin/tofu" <<'STUB'
#!/usr/bin/env bash
echo "tofu $*" >>"$CALLS"
[[ "$1" == -chdir=*/terraform/aws-stage-vms ]] || exit 9
[ -z "${FAIL:-}" ] || [[ "$*" != *"$FAIL"* ]] || { echo "Error: stubbed" >&2; exit 1; }
case "$2" in
  init)
    for a in "$@"; do
      case "$a" in -backend-config=key=*) echo "${a#-backend-config=key=}" >"$STUB_DIR/key" ;; esac
    done ;;
  destroy)
    state="$STUB_DIR/state-$(tr / _ <"$STUB_DIR/key")"
    if [ -s "$state" ]; then : >"$state"; echo "Destroy complete!"; else echo "No objects need to be destroyed."; fi ;;
  *) exit 9 ;;
esac
STUB
cat >"$tmp/bin/aws" <<'STUB'
#!/usr/bin/env bash
echo "aws $*" >>"$CALLS"
[ -z "${FAIL:-}" ] || [[ "$*" != *"$FAIL"* ]] || { echo "UnauthorizedOperation: stubbed" >&2; exit 254; }
demo=""; stage=""; states=""; ids=""; owner=""; zone=""; output=""; query=""; opt=""
for a in "$@"; do
  case "$a" in
    --*) opt="$a"; continue ;;
    Name=tag:demo,Values=*) demo="${a##*=}" ;;
    Name=tag:stage,Values=*) stage="${a##*=}" ;;
    Name=instance-state-name,Values=*) states="${a##*=}" ;;
  esac
  case "$opt" in
    --instance-ids) ids="$ids $a" ;;
    --owners) owner="$a" ;;
    --hosted-zone-id) zone="$a" ;;
    --output) output="$a" ;;
    --query) query="$a" ;;
  esac
done
pick() { # <jq filter>, on the fixture
  jq --arg demo "$demo" --arg stage "$stage" --arg states "$states" --arg ids "$ids" --arg owner "$owner" --arg zone "$zone" \
    'def tag($k; $v): $v == "" or any(.Tags[]?; .Key == $k and .Value == $v); '"$1" "$STUB_DIR/world.json"
}
case "$1 $2" in
  "ec2 describe-instances")
    json="$(pick '{Reservations: [{Instances: [.Instances[] | select(tag("demo"; $demo) and tag("stage"; $stage))
      | select($states == "" or (.State.Name | IN($states | split(",")[])))
      | select($ids == "" or (.InstanceId | IN($ids | split(" ")[])))]}]}')"
    if [ "$output" = json ]; then echo "$json"; exit; fi
    [ "$output $query" = 'text Reservations[].Instances[].InstanceId' ] || exit 9
    jq -r '[.Reservations[].Instances[].InstanceId] | @tsv' <<<"$json" ;;
  "ec2 describe-volumes") pick '{Volumes: [.Volumes[] | select(tag("demo"; $demo))]}' ;;
  "ec2 describe-images")
    pick '{Images: [.Images[] | select(tag("demo"; $demo)) | select($owner == "" or .OwnerId == $owner)]}' ;;
  "route53 list-hosted-zones-by-name") pick '{HostedZones: .HostedZones}' ;;
  "route53 list-resource-record-sets") pick '{ResourceRecordSets: .Records[$zone]}' ;;
  "ec2 stop-instances" | "ec2 deregister-image" | "ec2 delete-snapshot") ;;
  *) echo "unexpected aws call" >&2; exit 9 ;;
esac
STUB
chmod +x "$tmp"/bin/*
ln -s "$(command -v jq)" "$tmp/bin/jq"

path="$tmp/bin:/usr/bin:/bin"
for t in "${stubs[@]}"; do
  [ "$(PATH="$path" command -v "$t")" = "$tmp/bin/$t" ] || { echo "FAIL: ${t} is not stubbed"; exit 1; }
done

fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
expect_not() { local name="$1"; shift; if "$@"; then bad "$name"; else ok "$name"; fi; }

# run <script> [arg] [VAR=value...]: fresh call log; exit code in $rc.
run() {
  local script="$1" args=() vars=(); shift
  while [ $# -gt 0 ]; do
    case "$1" in *=*) vars+=("$1") ;; *) args+=("$1") ;; esac
    shift
  done
  : >"$calls"
  rc=0
  env ${vars[@]+"${vars[@]}"} PATH="$path" HOME="$tmp/home" CALLS="$calls" STUB_DIR="$tmp" \
    "$repo/scripts/$script" ${args[@]+"${args[@]}"} >"$tmp/out" 2>&1 || rc=$?
}
has() { grep -qF -- "$1" "$calls"; }
says() { grep -qF -- "$1" "$tmp/out"; }
count() { grep -cF -- "$1" "$calls" || true; }
stops() { [ "$rc" -eq 0 ] && [ "$(count stop-instances)" -eq 1 ] && grep -Eq "^aws ec2 stop-instances --instance-ids $1( --output text)?\$" "$calls"; }
stops_at_once() { stops "$1" && ! has 'sleep '; }
# slept <min> <max>: one sleep in that range, before stop-instances.
slept() {
  local n
  [ "$(grep -c '^sleep ' "$calls")" -eq 1 ] || return 1
  n="$(sed -n 's/^sleep //p' "$calls")"
  [ "$n" -ge "$1" ] && [ "$n" -le "$2" ] && [ "$(tail -n 2 "$calls" | cut -d' ' -f1 | xargs)" = "sleep aws" ]
}

# --- fixtures -----------------------------------------------------------------
# world [jq edit]: an account holding only things that are not this demo's.
world() {
  jq -n '{
    Instances: [{InstanceId: "i-other", State: {Name: "running"}, Tags: [{Key: "stage", Value: "dev"}]}],
    Volumes: [{VolumeId: "vol-other", State: "in-use"}],
    Images: [
      {ImageId: "ami-untagged", OwnerId: "self", BlockDeviceMappings: [{Ebs: {SnapshotId: "snap-untagged"}}]},
      {ImageId: "ami-foreign", OwnerId: "other", Tags: [{Key: "demo", Value: "deploy-anywhere-vm"}],
       BlockDeviceMappings: [{Ebs: {SnapshotId: "snap-foreign"}}]}],
    HostedZones: [{Id: "/hostedzone/Z1", Name: "deploy-anywhere-vm.internal."}, {Id: "/hostedzone/Z2", Name: "other.internal."}],
    Records: {"/hostedzone/Z1": [{Name: "deploy-anywhere-vm.internal.", Type: "SOA"}],
              "/hostedzone/Z2": [{Name: "app.other.internal.", Type: "A"}]}
  } | def vm($short; $stage; $state; $last; $launch): {InstanceId: "i-\($short)", State: {Name: $state}, LaunchTime: $launch,
        Tags: ([{Key: "demo", Value: "deploy-anywhere-vm"}, {Key: "stage", Value: $stage}]
          + if $last == "" then [] else [{Key: "last-converged", Value: $last}] end)};
      def vm($short; $stage; $state; $last): vm($short; $stage; $state; $last; "2026-01-01T00:00:00+00:00");
  '"${1:-.}" >"$tmp/world.json"
}
ago() { echo $(($(date +%s) - $1)); }
dev_vm() { world ".Instances += [vm(\"dev\"; \"dev\"; \"$1\"; \"$2\"), vm(\"qa\"; \"qa\"; \"running\"; \"\")]"; }

# --- sleep --------------------------------------------------------------------
dev_vm running "$(ago 100)"
run aws-sleep.sh dev
expect "a: tag 100s old, defaults: sleeps about 800s first" slept 790 810
expect "a: then stops the stage's instance only" stops i-dev
run aws-sleep.sh dev SLEEP_GRACE_SECONDS=300
expect "a: SLEEP_GRACE_SECONDS sets the grace" slept 190 210
run aws-sleep.sh dev SLEEP_NOW=true
expect "d: SLEEP_NOW=true stops at once" stops_at_once i-dev
dev_vm running "$(ago -5000)"
run aws-sleep.sh dev
expect "a tag in the future waits no longer than the grace" slept 900 900
dev_vm running "$(ago 1000)"
run aws-sleep.sh dev
expect "b: tag 1000s old: stops at once" stops_at_once i-dev
dev_vm running ""
run aws-sleep.sh dev
expect "c: tag missing: stops at once" stops_at_once i-dev
dev_vm stopped "$(ago 100)"
run aws-sleep.sh dev
expect "e: no running VMs: exits 0" test "$rc" -eq 0
expect "e: and says so" says "no running VMs"
expect_not "e: and stops nothing" has stop-instances
repo="$two"
expect "two-VM copy: prod-east is prod-east-1, prod-east-2" test "$(bash -c '. "$1" && vms_for_stage prod-east' _ "$two/scripts/aws-lib.sh")" = "prod-east-1 prod-east-2"
world ".Instances += [vm(\"prod-east-1\"; \"prod-east\"; \"running\"; \"$(ago 2000)\"), vm(\"prod-east-2\"; \"prod-east\"; \"running\"; \"$(ago 100)\")]"
run aws-sleep.sh prod-east
expect "f: prod-east: both instances in one stop-instances call" stops "i-prod-east-1 i-prod-east-2"
expect "f: prod-east: the newest tag counts" slept 790 810

repo="$root"
run aws-sleep.sh prod-east FAIL="Name=instance-state-name"
expect_not "sleep: a failed instance lookup fails" test "$rc" -eq 0
expect_not "sleep: a failed instance lookup is not 'no running VMs'" says "no running VMs"
run aws-sleep.sh prod-east FAIL="--instance-ids"
expect_not "sleep: a failed tag lookup fails" test "$rc" -eq 0
expect_not "sleep: a failed tag lookup stops nothing" has stop-instances
run aws-sleep.sh prd
expect "sleep: unknown stage exits 2 without a call" test "$rc" -eq 2 -a ! -s "$calls"
for stage in sit uat prod prod-approval; do
  for script in sleep destroy; do
    run "aws-$script.sh" "$stage"
    expect "${script}: ${stage} exits 2 without a call" test "$rc" -eq 2 -a ! -s "$calls"
  done
done

# --- sleep, scheduled: only after the awake limit -----------------------------
# launched <seconds ago> [suffix]: a LaunchTime as the AWS CLI prints it.
launched() { jq -rn --argjson t "$(ago "$1")" --arg z "${2:-+00:00}" '$t | todate | rtrimstr("Z") + $z'; }
# prod_vms <tag 1> <launch 1> <tag 2> <launch 2>
prod_vms() { world ".Instances += [vm(\"prod-east-1\"; \"prod-east\"; \"running\"; \"$1\"; \"$2\"), vm(\"prod-east-2\"; \"prod-east\"; \"running\"; \"$3\"; \"$4\")]"; }
one_vm() { world ".Instances += [vm(\"dev\"; \"dev\"; \"running\"; \"$1\"; \"$2\")]"; }
scheduled() { run aws-sleep.sh "$1" SLEEP_AFTER_SECONDS=10800 "${@:2}"; }
# stays_up <min> <max>: exits 0 at once, stops nothing, and says how long is left.
stays_up() {
  local left
  [ "$rc" -eq 0 ] && ! has stop-instances && ! has 'sleep ' || return 1
  left="$(sed -n 's/.* \([0-9]*\)s left$/\1/p' "$tmp/out")"
  [ -n "$left" ] && [ "$left" -ge "$1" ] && [ "$left" -le "$2" ]
}

one_vm "$(ago 10000)" "$(launched 10100)"
scheduled dev
expect "k: under the limit: stays up, about 800s left" stays_up 790 800
one_vm "$(ago 10800)" "$(launched 10900)"
scheduled dev
expect "k: exactly at the limit: stops at once" stops_at_once i-dev
one_vm "$(ago 20000)" "$(launched 20100)"
scheduled dev
expect "k: over the limit: stops at once" stops_at_once i-dev
one_vm "$(ago 100)" "$(launched 20000)"
scheduled dev
expect "k: tag newer than launch: the tag counts" stays_up 10690 10700
one_vm "$(ago 20000)" "$(launched 100)"
scheduled dev
expect "k: launch newer than tag: the launch counts" stays_up 10690 10700
for suffix in Z .000Z; do
  one_vm "" "$(launched 100 "$suffix")"
  scheduled dev
  expect "k: launch time ending in ${suffix} is read" stays_up 10690 10700
done
one_vm "" "$(launched 100)"
scheduled dev
expect "k: no tag, just launched: stays up" stays_up 10690 10700
one_vm "" "$(launched 20000)"
scheduled dev
expect "k: no tag, launched long ago: stops at once" stops_at_once i-dev
one_vm "$(ago -50000)" "$(launched 20000)"
scheduled dev
expect "k: a tag in the future is ignored: stops at once" stops_at_once i-dev
one_vm "$(ago -50000)" "$(launched 100)"
scheduled dev
expect "k: a tag in the future is ignored: the launch counts" stays_up 10690 10700
one_vm "" "$(launched -5000)"
scheduled dev
expect "k: a launch in the future counts as now" stays_up 10800 10800
repo="$two"
prod_vms "$(ago 20000)" "$(launched 20000)" "$(ago 100)" "$(launched 20000)"
scheduled prod-east
expect "k: prod-east: the newest tag counts for both" stays_up 10690 10700
prod_vms "$(ago 20000)" "$(launched 100)" "$(ago 20000)" "$(launched 20000)"
scheduled prod-east
expect "k: prod-east: the newest launch counts for both" stays_up 10690 10700
prod_vms "$(ago 20000)" "$(launched 20000)" "$(ago 11000)" "$(launched 20000)"
scheduled prod-east
expect "k: prod-east: both over the limit: one stop-instances call" stops_at_once "i-prod-east-1 i-prod-east-2"
repo="$root"
scheduled prod-east FAIL="Name=instance-state-name"
expect_not "k: a failed instance lookup fails" test "$rc" -eq 0
scheduled prod-east FAIL="--instance-ids"
expect_not "k: a failed time lookup fails" test "$rc" -eq 0
expect_not "k: a failed time lookup stops nothing" has stop-instances
dev_vm stopped "$(ago 100)"
scheduled dev
expect "k: no running VMs: exits 0 and says so" says "no running VMs"
expect "k: no running VMs: one call, nothing stopped" test "$rc" -eq 0 -a "$(wc -l <"$calls")" -eq 1

one_vm "$(ago 100)" "$(launched 100)"
run aws-sleep.sh dev SLEEP_AFTER_SECONDS=
expect "l: on demand (empty limit): only the grace, then stops" slept 790 800
run aws-sleep.sh dev SLEEP_AFTER_SECONDS= SLEEP_NOW=true
expect "l: on demand with now: stops at once" stops_at_once i-dev

# --- destroy ------------------------------------------------------------------
echo resources >"$tmp/state-deploy-anywhere-vm_prod-east_terraform.tfstate"
echo resources >"$tmp/state-deploy-anywhere-vm_dev_terraform.tfstate"
destroys() { # <stage>: exactly init with the stage's key, then destroy
  [ "$rc" -eq 0 ] && [ "$(wc -l <"$calls")" -eq 2 ] &&
    grep -Eq "^tofu [^ ]+ init .*-backend-config=key=deploy-anywhere-vm/$1/terraform\.tfstate\$" <<<"$(sed -n 1p "$calls")" &&
    grep -Eq "^tofu [^ ]+ destroy .*-var stage=$1 -var ami_id=ami-00000000\$" <<<"$(sed -n 2p "$calls")"
}
run aws-destroy.sh prod-east
expect "g: tofu init with the stage's key, then tofu destroy, nothing else" destroys prod-east
expect_not "g: no terminate-instances call" has terminate-instances
expect "g: the stage's state is emptied" test ! -s "$tmp/state-deploy-anywhere-vm_prod-east_terraform.tfstate"
expect "g: another stage's state is untouched" test -s "$tmp/state-deploy-anywhere-vm_dev_terraform.tfstate"
run aws-destroy.sh prod-east
expect "h: second run on the empty state exits 0" destroys prod-east
run aws-destroy.sh qa
expect "h: never-created state exits 0" destroys qa
run aws-destroy.sh dev FAIL=" init "
expect_not "destroy: a failed init fails" test "$rc" -eq 0
expect_not "destroy: a failed init destroys nothing" has " destroy "
run aws-destroy.sh dev FAIL=" destroy "
expect_not "destroy: a failed destroy fails" test "$rc" -eq 0
run aws-destroy.sh
expect "destroy: no stage exits 2 without a call" test "$rc" -eq 2 -a ! -s "$calls"

# --- delete-amis --------------------------------------------------------------
world '.Images += [
  {ImageId: "ami-1", OwnerId: "self", Tags: [{Key: "demo", Value: "deploy-anywhere-vm"}],
   BlockDeviceMappings: [{Ebs: {SnapshotId: "snap-1a"}}, {VirtualName: "ephemeral0"}, {Ebs: {SnapshotId: "snap-1b"}}]},
  {ImageId: "ami-2", OwnerId: "self", Tags: [{Key: "demo", Value: "deploy-anywhere-vm"}],
   BlockDeviceMappings: [{Ebs: {SnapshotId: "snap-2"}}]}]'
run aws-delete-amis.sh
expect "i: lists only own images with the demo tag" \
  grep -Eq '^aws ec2 describe-images --owners self --filters Name=tag:demo,Values=deploy-anywhere-vm( --output json)?$' "$calls"
expect "i: deregisters each image, then deletes its snapshots, no others" test "$rc $(sed -n 's/ --output text$//; s/^aws ec2 de[a-z]*-[a-z]* --[a-z]*-id //p' "$calls" | xargs)" = \
  "0 ami-1 snap-1a snap-1b ami-2 snap-2"
run aws-delete-amis.sh FAIL=describe-images
expect_not "delete-amis: a failed lookup fails" test "$rc" -eq 0
expect_not "delete-amis: a failed lookup is not 'no AMIs'" says "no AMIs"
run aws-delete-amis.sh FAIL=deregister-image
expect_not "delete-amis: a failed deregister deletes no snapshot" has delete-snapshot
world
run aws-delete-amis.sh
expect "delete-amis: no AMIs exits 0" test "$rc" -eq 0 -a "$(wc -l <"$calls")" -eq 1

# --- verify-empty -------------------------------------------------------------
finds() { run aws-verify-empty.sh; [ "$rc" -eq 1 ] && says "$1"; }
world '.Instances += [vm("dev"; "dev"; "terminated"; "")]'
run aws-verify-empty.sh
expect "j: only a terminated instance left: exits 0" test "$rc" -eq 0
for call in describe-instances describe-volumes list-hosted-zones-by-name list-resource-record-sets; do
  run aws-verify-empty.sh FAIL="$call"
  expect_not "verify-empty: a failed ${call} fails" test "$rc" -eq 0
  expect_not "verify-empty: a failed ${call} is not 'empty'" says "empty:"
done
for state in running stopped shutting-down; do
  world ".Instances += [vm(\"prod-west\"; \"prod-west\"; \"$state\"; \"\")]"
  expect "j: ${state} instance left: exits 1 and lists it" finds "instance i-prod-west $state"
done
world '.Volumes += [{VolumeId: "vol-1", State: "available", Tags: [{Key: "demo", Value: "deploy-anywhere-vm"}]}]'
expect "j: volume left: exits 1 and lists it" finds "volume vol-1"
world '.Records["/hostedzone/Z1"] += [{Name: "dev.deploy-anywhere-vm.internal.", Type: "A"}]'
expect "j: A record left: exits 1 and lists it" finds "A record dev.deploy-anywhere-vm.internal."
expect_not "j: another zone's records are not listed" says "app.other.internal."

[ "$fail" -eq 0 ] && echo "PASS"
exit "$fail"
