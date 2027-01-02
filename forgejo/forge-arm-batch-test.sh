#!/usr/bin/env bash
# inputs: forgejo/forge-arm-batch.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1

SCRIPT_UNDER_TEST=$PWD/forgejo/forge-arm-batch.sh
API=https://forge.test/api/v1

say() { echo "ci:commit:forge-arm-batch-test: $*"; }

failed=0
ran=0
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
stub=$workdir/bin
mkdir -p "$stub"
FORGE=$workdir/forge
export FORGE

cat >"$stub/curl" <<'STUB'
#!/usr/bin/env bash
set -u
out=
url=
while [ $# -gt 0 ]; do
  case $1 in
    -o) out=$2; shift 2 ;;
    -w | --connect-timeout | --max-time) shift 2 ;;
    -K) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
token=$(sed -n 's/^header = "Authorization: token \(.*\)"$/\1/p')
path=${url#https://forge.test/api/v1/}
echo "$token $path" >>"$FORGE/calls"
route=$FORGE/routes/$(printf '%s' "$path" | tr '/?&=' '____')
if [ ! -f "$route" ]; then
  echo '{"message":"not found"}' >"$out"
  printf 404
  exit 0
fi
tail -n +2 "$route" >"$out"
head -n 1 "$route" | tr -d '\n'
[ ! -f "$route.next" ] || mv "$route.next" "$route"
STUB
chmod +x "$stub/curl"

cat >"$workdir/forge-arm.sh" <<'STUB'
#!/usr/bin/env bash
repo=${*: -1}
echo "args $*" >>"$FORGE/arm-calls"
name=${repo#*/}
cat "$FORGE/arm/$name" 2>/dev/null
exit "$(cat "$FORGE/arm/$name.exit" 2>/dev/null || echo 0)"
STUB

route() {
  local path=$1 code=$2 body=$3
  printf '%s\n%s\n' "$code" "$body" >"$FORGE/routes/$(printf '%s' "$path" | tr '/?&=' '____')"
}
route_next() {
  local path=$1 code=$2 body=$3
  printf '%s\n%s\n' "$code" "$body" >"$FORGE/routes/$(printf '%s' "$path" | tr '/?&=' '____').next"
}
arm_says() { printf '%s\n' "$2" >"$FORGE/arm/$1"; }
arm_exits() { echo "$2" >"$FORGE/arm/$1.exit"; }
pull() {
  local repo=$1 n=$2 sha=$3
  route "repos/$repo/pulls/$n" 200 "{\"number\":$n,\"state\":\"open\",\"merged\":false,\"head\":{\"sha\":\"$sha\"}}"
}
statuses() { route "repos/$1/commits/$2/status" 200 "{\"statuses\":$3}"; }

seed() {
  rm -rf "$FORGE"
  mkdir -p "$FORGE/routes" "$FORGE/arm"
  : >"$FORGE/calls"
  : >"$FORGE/arm-calls"
  case_result=
  output=
  status=0
}

run_batch() {
  PATH="$stub:$PATH" FORGE_ARM=$workdir/forge-arm.sh FORGE_API=$API FORGE_ADMIN_TOKEN=admin-jwt \
    PIPELINE_TOKEN_VALUE=pipe-token BATCH_POLL_SECONDS=0 BATCH_WAIT_MINUTES=${WAIT:-1} \
    bash "$SCRIPT_UNDER_TEST" "$@" 2>&1
}

expect() {
  local kind=$1 want=${2:-}
  case "$kind" in
    exit) [ "$status" = "$want" ] || case_result="expected exit $want, got $status" ;;
    says) grep -qF -- "$want" <<<"$output" || case_result="expected the output to hold: $want" ;;
    silent) ! grep -qF -- "$want" <<<"$output" || case_result="expected the output not to hold: $want" ;;
    armed) grep -qxF -- "args $want" "$FORGE/arm-calls" || case_result="expected forge-arm to run with: $want; it ran with: $(cat "$FORGE/arm-calls")" ;;
    arm-count) [ "$(wc -l <"$FORGE/arm-calls")" = "$want" ] || case_result="expected $want forge-arm run(s), got $(wc -l <"$FORGE/arm-calls")" ;;
    called) grep -qxF -- "$want" "$FORGE/calls" || case_result="expected the call \"$want\"; calls: $(tr '\n' ';' <"$FORGE/calls")" ;;
    not-called) ! grep -qF -- "$want" "$FORGE/calls" || case_result="expected no call holding \"$want\"" ;;
  esac
  [ -z "$case_result" ]
}

report() {
  ran=$((ran + 1))
  if [ -z "$case_result" ]; then
    say "ok - $1"
  else
    failed=$((failed + 1))
    say "FAIL - $1: $case_result"
    while IFS= read -r line; do echo "    | $line"; done <<<"$output"
  fi
}

opened() { echo "forge-arm: seed pull request #$1: opened at https://forge.test/$2/pulls/$1"; }

seed
arm_says a "forge-arm: rob/a is armed"
arm_says b "$(opened 3 rob/b)"
arm_says c "forge-arm: seed pull request #7: already open at https://forge.test/rob/c/pulls/7, updated"
pull rob/b 3 sha-b
statuses rob/b sha-b '[{"context":"merge-request / ci:acceptance (pull_request)","status":"pending"}]'
route_next "repos/rob/b/commits/sha-b/status" 200 '{"statuses":[{"context":"merge-request / ci:acceptance (pull_request)","status":"success"}]}'
pull rob/c 7 sha-c
statuses rob/c sha-c '[{"context":"merge-request / ci:acceptance (pull_request)","status":"failure","description":"Failing after 2m","target_url":"https://forge.test/rob/c/actions/runs/9/jobs/0"},{"context":"gates / cd-gates (pull_request_target)","status":"success"}]'
output=$(run_batch --agent-user bot --environment-tag prod rob/a rob/b rob/c)
status=$?
expect exit 1 &&
  expect armed "--agent-user bot --environment-tag prod rob/a" &&
  expect armed "--agent-user bot --environment-tag prod rob/c" &&
  expect arm-count 3 &&
  expect says "forge-arm-batch: === forge-arm rob/b ===" &&
  expect says "forge-arm-batch:   rob/a: armed, nothing to change" &&
  expect says "forge-arm-batch:   rob/b: https://forge.test/rob/b/pulls/3 checks passed" &&
  expect says "forge-arm-batch:   rob/c: https://forge.test/rob/c/pulls/7 checks FAILED:" &&
  expect says "      merge-request / ci:acceptance (pull_request): failure, Failing after 2m" &&
  expect says "        https://forge.test/rob/c/actions/runs/9/jobs/0" &&
  expect silent "cd-gates (pull_request_target): success" &&
  expect called "pipe-token repos/rob/b/pulls/3" &&
  expect called "pipe-token repos/rob/c/commits/sha-c/status" &&
  expect not-called "admin-jwt repos/rob/b"
report "each repository is armed with the options passed on, the report names each seed pull request by URL, waits for pending checks and names each red one with its log link, and exits 1"

seed
arm_says a "$(opened 1 rob/a)"
pull rob/a 1 sha-a
statuses rob/a sha-a '[{"context":"x","status":"success"},{"context":"y","status":"warning"}]'
output=$(run_batch rob/a)
status=$?
expect exit 0 && expect says "rob/a: https://forge.test/rob/a/pulls/1 checks passed"
report "a batch whose seed pull requests all pass exits 0"

seed
arm_says a "forge-arm: REFUSED. devenv update failed on the seed, so rob/a gets no seed pull request:
detail"
arm_exits a 1
arm_says b "forge-arm: rob/b is armed"
output=$(run_batch rob/a rob/b)
status=$?
expect exit 1 &&
  expect arm-count 2 &&
  expect says "forge-arm-batch:   rob/a: forge-arm: REFUSED. devenv update failed on the seed, so rob/a gets no seed pull request:" &&
  expect says "rob/b: armed, nothing to change"
report "a refused repository does not stop the batch, and the report quotes its REFUSED line"

seed
arm_says a "boom"
arm_exits a 3
output=$(run_batch rob/a)
status=$?
expect exit 1 && expect says "rob/a: forge-arm exited 3: boom"
report "a forge-arm failure with no REFUSED line is reported with its exit status and last line"

seed
arm_says a "$(opened 1 rob/a)"
pull rob/a 1 sha-a
statuses rob/a sha-a '[]'
output=$(WAIT=0 run_batch rob/a)
status=$?
expect exit 1 && expect says "rob/a: https://forge.test/rob/a/pulls/1 checks NOT FINISHED after 0 minute(s): no check has reported on sha-a"
report "a seed pull request with no check reported by the end of the wait is not taken as passed"

seed
arm_says a "$(opened 1 rob/a)"
pull rob/a 1 sha-a
statuses rob/a sha-a '[{"context":"slow","status":"pending"},{"context":"fast","status":"success"}]'
output=$(WAIT=0 run_batch rob/a)
status=$?
expect exit 1 && expect says "checks NOT FINISHED after 0 minute(s): still running: slow"
report "a check still pending at the end of the wait is named"

seed
arm_says a "$(opened 1 rob/a)"
route "repos/rob/a/pulls/1" 200 '{"number":1,"state":"closed","merged":true,"head":{"sha":"s"}}'
output=$(run_batch rob/a)
status=$?
expect exit 0 && expect says "rob/a: https://forge.test/rob/a/pulls/1 merged"
report "a seed pull request merged during the wait counts as done"

seed
route "repos/search?limit=50&page=1" 200 '{"ok":true,"data":[{"full_name":"rob/a","archived":false,"default_branch":"main"},{"full_name":"rob/old","archived":true,"default_branch":"main"},{"full_name":"rob/continuous-delivery","archived":false,"default_branch":"main"},{"full_name":"other/x","archived":false,"default_branch":"main"}]}'
route "repos/search?limit=50&page=2" 200 '{"ok":true,"data":[{"full_name":"rob/b","archived":false,"default_branch":"trunk"},{"full_name":"rob/plain","archived":false,"default_branch":"main"}]}'
route "repos/search?limit=50&page=3" 200 '{"ok":true,"data":[]}'
route "repos/rob/a/contents/.forgejo/workflows/gates.yml?ref=main" 200 '{}'
route "repos/rob/b/contents/.forgejo/workflows/gates.yml?ref=trunk" 200 '{}'
route "repos/rob/continuous-delivery/contents/.forgejo/workflows/gates.yml?ref=main" 200 '{}'
arm_says a "forge-arm: rob/a is armed"
arm_says b "forge-arm: rob/b is armed"
arm_says continuous-delivery "forge-arm: rob/continuous-delivery is armed"
output=$(run_batch all)
status=$?
expect exit 0 &&
  expect says "'all' found 3 armed adopter(s): rob/a rob/b rob/continuous-delivery" &&
  expect arm-count 3 &&
  expect armed "rob/a" &&
  expect armed "rob/b" &&
  expect armed "rob/continuous-delivery" &&
  expect called "admin-jwt repos/search?limit=50&page=2" &&
  expect called "admin-jwt repos/rob/plain/contents/.forgejo/workflows/gates.yml?ref=main" &&
  expect not-called "repos/rob/old/" &&
  expect not-called "repos/other/x/"
report "all arms every unarchived rob/ repository, continuous-delivery included, that holds the gates workflow on its default branch"

seed
route "repos/search?limit=50&page=1" 500 '{}'
output=$(run_batch all)
status=$?
expect exit 1 && expect says "REFUSED. listing the repositories of the admin token returned HTTP 500" && expect arm-count 0
report "all refuses, arming nothing, when the forge does not list the repositories"

seed
output=$(run_batch --create all)
status=$?
expect exit 2 && expect says "REFUSED. --create makes a repository that does not exist" && expect arm-count 0
report "--create with all is refused"

seed
output=$(run_batch all rob/a)
status=$?
expect exit 2 && expect arm-count 0
report "all beside a named repository is refused"

seed
output=$(run_batch)
status=$?
expect exit 2 && expect says "REFUSED. no repository was named"
report "a run that names no repository is refused"

seed
output=$(run_batch --bogus rob/a)
status=$?
expect exit 2 && expect says "'--bogus' is not an option of this command."
report "an unknown option is refused"

seed
output=$(PATH="$stub:$PATH" FORGE_ARM=$workdir/forge-arm.sh FORGE_API=$API FORGE_ADMIN_TOKEN='' PIPELINE_TOKEN_VALUE=p bash "$SCRIPT_UNDER_TEST" rob/a 2>&1)
status=$?
expect exit 2 && expect says "FORGE_ADMIN_TOKEN is empty" && expect arm-count 0
report "an empty admin token is refused before any arm"

echo
if [ "$failed" -ne 0 ]; then
  say "$failed of $ran case(s) FAILED"
  exit 1
fi
say "all $ran case(s) passed"
