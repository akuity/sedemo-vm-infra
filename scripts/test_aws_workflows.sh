#!/usr/bin/env bash
# Offline structural test of the workflows that converge, wake, sleep and
# destroy the EC2 stages. Files are parsed with yq and asserted with jq (yq's
# own == is wrong for lists and for `and`). The two guard steps are extracted
# and run. Requires yq, jq and git. Assertion letters follow the story.
# shellcheck disable=SC2016,SC2329 # ${{ }} and jq $vars are literal; helpers run through expect
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
files=(aws-converge-stage aws-converge aws-wake aws-sleep aws-destroy)

fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

for f in "${files[@]}"; do
  yq -o=json '.' "$root/.github/workflows/$f.yml" >"$tmp/$f.json" 2>/dev/null || { bad "$f.yml missing or not YAML"; echo null >"$tmp/$f.json"; }
done
# is <file> <jq filter> [jq args...]: the filter is true for the parsed workflow.
is() { local f="$1" q="$2"; shift 2; jq -e "$@" "$defs $q" "$tmp/$f.json" >/dev/null 2>&1; }
defs='
  def steps_of($job): .jobs[$job].steps;
  def runs($text): (.run // "") | contains($text);
  def index_of($text): [to_entries[] | select(.value | runs($text)).key] | if length == 1 then .[0] else error("not exactly one") end;
  def role: "arn:aws:iam::218691292270:role/sedemo-deploy-anywhere-vm-gha";
  def three: {"actions":"write","contents":"read","id-token":"write"};
'

# --- a, b: one lock per stage, on the job -------------------------------------
lock() { # <file> <job> <stage expression>: the only lock in the file
  is "$1" '([.jobs | to_entries[] | select(.value | has("concurrency")).key] == [$job]) and
    (.jobs[$job].concurrency | .group == "deploy-anywhere-vm-" + $stage and .queue == "max"
      and (."cancel-in-progress" // false) == false)' --arg job "$2" --arg stage "$3"
}
expect "a: converge holds the stage lock, queue max" lock aws-converge-stage converge '${{ inputs.stage }}'
expect "a: wake holds the stage lock, queue max" lock aws-wake wake '${{ matrix.stage }}'
expect "a: sleep holds the stage lock, queue max" lock aws-sleep sleep '${{ matrix.stage }}'
expect "a: destroy holds the stage lock, queue max" lock aws-destroy destroy '${{ matrix.stage }}'
for f in "${files[@]}"; do
  expect "b: ${f}: no workflow lock, none on a calling job" is "$f" \
    '(has("concurrency") | not) and ([.jobs[] | select(has("uses") and has("concurrency"))] | length == 0)'
done

# --- c, c2, w: triggers, and wake cannot deploy -------------------------------
expect "c: sleep runs hourly at minute 17 and on demand" is aws-sleep \
  '(.on | keys) == ["schedule","workflow_dispatch"] and [.on.schedule[].cron] == ["17 * * * *"]'
expect "c: sleep input now is boolean, default false" is aws-sleep \
  '.on.workflow_dispatch.inputs | keys == ["now"] and .now.type == "boolean" and .now.default == false'
expect "c: sleep passes SLEEP_NOW and the stage" is aws-sleep \
  '[.jobs.sleep.steps[] | select(runs("scripts/aws-sleep.sh"))] | length == 1 and
    (.[0] | .run == "scripts/aws-sleep.sh \"$STAGE\"" and .env.SLEEP_NOW == "${{ inputs.now || false }}" and .env.STAGE == "${{ matrix.stage }}")'
expect "c: only a scheduled sleep has the awake limit, 3 hours" is aws-sleep \
  '[.. | objects | select(has("SLEEP_AFTER_SECONDS")).SLEEP_AFTER_SECONDS] ==
    ["${{ github.event_name == \u0027schedule\u0027 && \u002710800\u0027 || \u0027\u0027 }}"]'
expect "c2: wake is workflow_dispatch without inputs" is aws-wake \
  '(.on | keys) == ["workflow_dispatch"] and ((.on.workflow_dispatch.inputs // {}) | length == 0)'
expect "w: wake calls no workflow and names no deploy tool, ref or other repo" is aws-wake \
  '(.on | has("workflow_dispatch")) and ((.on.workflow_dispatch.inputs // {}) | length == 0)
    and ([.jobs[] | select(has("uses"))] | length == 0)
    and ([.jobs[].steps[] | select((.uses // "") | startswith("actions/checkout")) | (.with.repository // "")] | all(. == ""))
    and ([.. | strings | select(test("platform_ref|aws-converge|tofu|crane|ansible-playbook|sedemo-platform"))] | length == 0)
    and ([.jobs[].steps[].run // "" | select(test("scripts/aws-wake.sh"))] | length == 1)'
expect "w: wake is one job and its last step is aws-wake.sh with the stage" is aws-wake \
  '(.jobs | keys) == ["wake"] and (.jobs.wake.steps[-1] | .run == "scripts/aws-wake.sh \"$STAGE\"" and .env.STAGE == "${{ matrix.stage }}")'

# --- d: fan-out ---------------------------------------------------------------
for f in aws-sleep aws-wake aws-destroy; do
  expect "d: ${f}: one matrix, all four stages, fail-fast false" is "$f" \
    '[.jobs[] | select(.strategy != null).strategy] | length == 1 and
      all(.matrix == {"stage": ["dev","qa","prod-east","prod-west"]} and ."fail-fast" == false)'
done

# --- e: the ref step refuses everything but a commit of the rendered branch ---
is aws-converge-stage '[.jobs.converge.steps[] | select(.id == "ref")] | length == 1' &&
  jq -r '.jobs.converge.steps[] | select(.id == "ref").run' "$tmp/aws-converge-stage.json" >"$tmp/ref.sh"
expect "e: ref step takes its values from env only and cannot be skipped" is aws-converge-stage \
  '.jobs.converge.steps[] | select(.id == "ref") | (.run | contains("${{") | not)
    and .env == {"STAGE": "${{ inputs.stage }}", "PLATFORM_REF": "${{ inputs.platform_ref }}"}
    and (has("if") or has("continue-on-error") | not)'
expect "e: ref step comes before the role, tofu and converge" is aws-converge-stage \
  'steps_of("converge") | (map(.id == "ref") | index(true)) as $ref
    | $ref != null and $ref < (map((.uses // "") | startswith("aws-actions/")) | index(true)) and $ref < index_of("scripts/aws-converge.sh")'
mkdir -p "$tmp/bin"
cat >"$tmp/bin/git" <<'STUB'
#!/usr/bin/env bash
echo "git $*" >>"$CALLS"
case " $* " in
  *" fetch "*) exit "${FETCH_RC:-0}" ;;
  *" merge-base --is-ancestor "*) exit "${ANCESTOR_RC:-0}" ;;
esac
STUB
chmod +x "$tmp/bin/git"
sha=0123456789abcdef0123456789abcdef01234567
# ref_step <ref> [VAR=value...]: run the extracted step as GitHub does (bash -e).
ref_step() {
  local ref="$1"; shift
  : >"$tmp/calls"
  rc=0
  [ -s "$tmp/ref.sh" ] || { rc=missing; return 0; }
  env PATH="$tmp/bin:/usr/bin:/bin" CALLS="$tmp/calls" TMPDIR="$tmp" STAGE=dev PLATFORM_REF="$ref" "$@" \
    bash -e "$tmp/ref.sh" >"$tmp/out" 2>&1 || rc=$?
}
refused() { [ "$rc" = 1 ]; }
no_git() { refused && [ ! -s "$tmp/calls" ]; }
ref_step ""
expect "e: empty ref refused before any git call" no_git
expect "e: empty ref: says why" grep -qF "platform_ref is required: only a Kargo promotion deploys" "$tmp/out"
for ref in abc123 main "${sha}0" "${sha%7}G" "$sha"$'\n'"$sha"; do
  ref_step "$ref"
  expect "e: malformed ref $(printf %q "$ref") refused before any git call" no_git
done
ref_step "$sha" FETCH_RC=128
expect "e: missing rendered branch refused" refused
ref_step "$sha" ANCESTOR_RC=1
expect "e: ref that is not an ancestor refused" refused
ref_step "$sha"
expect "e: ref on the rendered branch accepted" test "$rc" = 0
expect "e: it fetched the stage's rendered branch" grep -q "fetch .*refs/heads/rendered/deploy-anywhere-vm/dev:" "$tmp/calls"
ref_step "$sha" STAGE=prod-east
expect "e: prod-east: it fetched rendered/deploy-anywhere-vm/prod-east" grep -q "fetch .*refs/heads/rendered/deploy-anywhere-vm/prod-east:" "$tmp/calls"

# The same step with real git, its GitHub URL rewritten to a local fixture.
g() { env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -c user.name=t -c user.email=t -c commit.gpgsign=false -C "$tmp/fixture" "$@"; }
mkdir "$tmp/fixture"
g init -q -b main
g commit -q --allow-empty -m main
main="$(g rev-parse HEAD)"
g checkout -q --orphan rendered/deploy-anywhere-vm/dev
g commit -q --allow-empty -m one
one="$(g rev-parse HEAD)"
g commit -q --allow-empty -m two
two="$(g rev-parse HEAD)"
g checkout -q -b unmerged
g commit -q --allow-empty -m unmerged
unmerged="$(g rev-parse HEAD)"
real_ref_step() { # only file URLs are allowed, so this cannot reach the network
  ref_step "$1" PATH="$(dirname "$(command -v git)"):/usr/bin:/bin" STAGE="${2:-dev}" GIT_ALLOW_PROTOCOL=file \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.file://$tmp/fixture.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/akuity/sedemo-platform.git"
}
for ref in "$one" "$two"; do
  real_ref_step "$ref"
  expect "e: real git: commit on the branch accepted" test "$rc" = 0
done
for ref in "$main" "$unmerged" "$sha"; do
  real_ref_step "$ref"
  expect "e: real git: commit not on the branch refused" refused
done
real_ref_step "$one" qa
expect "e: real git: missing branch refused" refused

# --- f: permissions -----------------------------------------------------------
for f in "${files[@]}"; do
  expect "f: ${f}: every job that assumes the role has id-token: write" is "$f" \
    '.permissions as $top | [.jobs[] | select([.steps[]? | .with."role-to-assume" // empty] | length > 0)]
      | all((.permissions // $top // {})."id-token" == "write")'
done
for f in aws-converge-stage aws-wake aws-sleep aws-destroy; do
  expect "f: ${f}: assumes the demo's role in us-west-2" is "$f" \
    '[.jobs[].steps[]? | select((.uses // "") | startswith("aws-actions/")).with]
      | length > 0 and all(."role-to-assume" == role and ."aws-region" == "us-west-2")'
done
expect "f: converge requests exactly its three permissions" is aws-converge-stage '.jobs.converge.permissions == three'
expect "f: wake declares the same three" is aws-wake '.jobs.wake.permissions == three'
expect "f: the caller grants what the called job requests" is aws-converge '
    def rank: {"none":0,"read":1,"write":2}[.];
    (.permissions // {}) as $top
    | ($called[0].jobs | to_entries | map(.value.permissions // {}) | add) as $need
    | [.jobs[] | select((.uses // "") | endswith("aws-converge-stage.yml"))
       | (.permissions // $top) as $have
       | all($need | to_entries[]; (($have[.key] // "none") | rank) >= (.value | rank))]
    | length > 0 and all' --slurpfile called "$tmp/aws-converge-stage.json"

# --- g: destroy needs a confirmation ------------------------------------------
expect "g: guard job takes confirm from env, runs one step, cannot be skipped" is aws-destroy \
  '.jobs.confirm | (.steps | length == 1) and .steps[0].env.CONFIRM == "${{ inputs.confirm }}"
    and ([., .steps[0]] | all(has("if") or has("continue-on-error") | not))'
is aws-destroy '.jobs.confirm.steps[0].run | type == "string"' &&
  jq -r '.jobs.confirm.steps[0].run' "$tmp/aws-destroy.json" >"$tmp/confirm.sh"
guard() { [ -s "$tmp/confirm.sh" ] && CONFIRM="$1" bash -e "$tmp/confirm.sh" >/dev/null 2>&1; }
expect "g: guard passes on deploy-anywhere-vm" guard deploy-anywhere-vm
for v in "" deploy-anywhere-v deploy-anywhere-vm2 DEPLOY-ANYWHERE-VM yes; do
  if [ -s "$tmp/confirm.sh" ] && ! guard "$v"; then ok "g: guard fails on '$v'"; else bad "g: guard fails on '$v'"; fi
done
expect "g: every other job needs the guard and cannot outrun it" is aws-destroy '
    .jobs as $jobs
    | def up($j): ($jobs[$j].needs // [] | if type == "string" then [.] else . end) | . + (map(up(.)) | add // []);
      [$jobs | keys[] | select(. != "confirm")]
      | length > 0 and all(. as $j | (up($j) | index("confirm") != null)
          and (($jobs[$j].if // "") | tostring | test("always\\(|cancelled\\(|failure\\(") | not))'
expect "g: destroy inputs are confirm and delete_amis" is aws-destroy \
  '(.on | keys) == ["workflow_dispatch"] and (.on.workflow_dispatch.inputs | keys == ["confirm","delete_amis"]
    and .confirm.type == "string" and (.confirm | has("default") | not) and .delete_amis.type == "boolean" and .delete_amis.default == false)'
expect "g: destroy runs aws-destroy.sh per stage" is aws-destroy \
  '[.jobs.destroy.steps[] | select(runs("scripts/aws-destroy.sh"))] | length == 1 and
    (.[0] | .run == "scripts/aws-destroy.sh \"$STAGE\"" and .env.STAGE == "${{ matrix.stage }}")'
expect "g: then AMIs when asked, then the empty check" is aws-destroy \
  '(.jobs.cleanup.needs | index("destroy") != null) and (steps_of("cleanup") | index_of("scripts/aws-delete-amis.sh") as $amis
    | .[$amis].if == "${{ inputs.delete_amis }}" and $amis < index_of("scripts/aws-verify-empty.sh"))'

# --- h: converge takes an explicit ref ----------------------------------------
expect "h: aws-converge takes exactly stage and platform_ref, required, no default" is aws-converge \
  '(.on | keys) == ["workflow_dispatch"] and (.on.workflow_dispatch.inputs | keys) == ["platform_ref","stage"]
    and .on.workflow_dispatch.inputs.platform_ref.required == true and (.on.workflow_dispatch.inputs.platform_ref | has("default") | not)
    and (.on.workflow_dispatch.inputs.stage | .required == true and .type == "choice" and .options == ["dev","qa","prod-east","prod-west"])'
expect "h: aws-converge passes both on, in one job" is aws-converge \
  '[.jobs[]] | length == 1 and (.[0] | .uses == "./.github/workflows/aws-converge-stage.yml"
    and .with == {"stage": "${{ inputs.stage }}", "platform_ref": "${{ inputs.platform_ref }}"})'
expect "h: aws-converge-stage is reusable only, both inputs required, no default" is aws-converge-stage \
  '(.on | keys) == ["workflow_call"] and .on.workflow_call.inputs.platform_ref.required == true
    and (.on.workflow_call.inputs.platform_ref | has("default") | not)
    and (.on.workflow_call.inputs | keys == ["platform_ref","stage"] and all(.[]; .required == true and .type == "string" and (has("default") | not)))'
expect "h: the platform checkout is the validated ref" is aws-converge-stage \
  '[.jobs.converge.steps[] | select((.uses // "") | startswith("actions/checkout")) | .with // {}] == [{},
    {"repository": "akuity/sedemo-platform", "ref": "${{ inputs.platform_ref }}", "path": "platform", "fetch-depth": 0, "persist-credentials": false}]'
expect "h: converge runs the script on that checkout" is aws-converge-stage \
  '.jobs.converge.steps[-1] | .run == "scripts/aws-converge.sh \"$STAGE\" \"$GITHUB_WORKSPACE/platform\"" and .env.STAGE == "${{ inputs.stage }}"'
for f in "${files[@]}"; do
  expect "h: ${f}: no \${{ }} inside a run script" is "$f" '[.jobs[].steps[]?.run // "" | select(contains("${{"))] | length == 0'
done

# --- i: pins, runners, timeouts -----------------------------------------------
checkout=actions/checkout@v7.0.1
creds=aws-actions/configure-aws-credentials@v6.3.3
tofu=opentofu/setup-opentofu@v2.0.2
cache=actions/cache@v6.1.0
uses() { local f="$1"; shift; jq -e '([.jobs[] | .uses // empty, (.steps[]?.uses // empty)] | unique) == ($ARGS.positional | unique)' "$tmp/$f.json" --args "$@" >/dev/null 2>&1; }
expect "i: converge-stage actions" uses aws-converge-stage "$checkout" "$creds" "$tofu" "$cache"
expect "i: converge actions" uses aws-converge ./.github/workflows/aws-converge-stage.yml
expect "i: wake actions" uses aws-wake "$checkout" "$creds" "$cache"
expect "i: sleep actions" uses aws-sleep "$checkout" "$creds"
expect "i: destroy actions" uses aws-destroy "$checkout" "$creds" "$tofu"
for f in aws-converge-stage aws-destroy; do
  expect "i: ${f}: OpenTofu 1.13.12" is "$f" \
    '[.jobs[].steps[]? | select((.uses // "") | startswith("opentofu/")).with.tofu_version] == ["1.13.12"]'
done
for f in "${files[@]}"; do
  expect "i: ${f}: every job with steps runs on ubuntu-24.04" is "$f" '[.jobs[] | select(has("steps"))."runs-on"] | all(. == "ubuntu-24.04")'
done
timeout_is() { is "$1" '.jobs[$job]."timeout-minutes" == $n' --arg job "$2" --argjson n "$3"; }
expect "i: converge timeout 45" timeout_is aws-converge-stage converge 45
expect "i: wake timeout 30" timeout_is aws-wake wake 30
expect "i: sleep timeout 30" timeout_is aws-sleep sleep 30
expect "i: Ansible, crane and collections pinned" is aws-converge-stage \
  '.jobs.converge.env.ANSIBLE_CORE_VERSION == "2.21.4" and .jobs.converge.env.CRANE_VERSION == "v0.22.1"
    and ([.jobs.converge.steps[] | select(runs("sha256sum -c"))] | length == 1)'
same_ansible() { # the cached venv is shared, so both jobs must build it alike
  local q='[.jobs[] | .env.ANSIBLE_CORE_VERSION, .env.TOOLS_DIR, .env.ANSIBLE_COLLECTIONS_PATH,
    (.steps[] | select(((.uses // "") | startswith("actions/cache")) or ((.run // "") | contains("ansible-galaxy"))))] | select(all(. != null) and length == 5)'
  local a b
  a="$(jq -e "$q" "$tmp/aws-converge-stage.json" 2>/dev/null)" && b="$(jq -e "$q" "$tmp/aws-wake.json" 2>/dev/null)" && [ "$a" = "$b" ]
}
expect "i: converge and wake install the same Ansible" same_ansible
yq -o=json '.' "$root/.github/actionlint.yaml" >"$tmp/actionlint.json"
expect "i: actionlint exception covers aws-*.yml only" is actionlint \
  '(.paths | keys) == [".github/workflows/aws-*.yml"] and (."self-hosted-runner".labels == ["homelab-vm-demo"])
    and .paths[".github/workflows/aws-*.yml"].ignore == ["unexpected key \"queue\" for \"concurrency\" section"]'

# --- j: the scheduled sleep is enabled before anything can fail ---------------
enable_first() { # <file> <job> <script>
  is "$1" 'steps_of($job) | index_of("gh workflow enable aws-sleep.yml") as $enable
    | (.[$enable].env.GH_TOKEN == "${{ github.token }}") and $enable < index_of($script)' --arg job "$2" --arg script "$3"
}
expect "j: converge enables aws-sleep.yml before aws-converge.sh" enable_first aws-converge-stage converge scripts/aws-converge.sh
expect "j: wake enables aws-sleep.yml before aws-wake.sh" enable_first aws-wake wake scripts/aws-wake.sh

[ "$fail" -eq 0 ] && echo "PASS"
exit "$fail"
