#!/usr/bin/env bash
# inputs: forgejo/forge-setup.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1

SCRIPT_UNDER_TEST=$PWD/forgejo/forge-setup.sh

say() { echo "ci:commit:forge-setup-test: $*"; }

failed=0
ran=0

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

stub=$workdir/bin
mkdir -p "$stub"
FORGE=$workdir/forge
export FORGE

CONTEXT='gates / cd-gates (pull_request_target)'
ACCEPTANCE_CONTEXT='merge-request / ci:acceptance (pull_request)'
COMMIT_CONTEXT='merge-request / ci:commit (pull_request)'
RETIRED_CONTEXTS='["freeze-gate / cd-freeze-gate (pull_request_target)","merge-train-gate / cd-merge-train-gate (pull_request_target)","merge-request-title / ci:commit:merge-request-title (pull_request)"]'

cat >"$stub/curl" <<'STUB'
#!/usr/bin/env bash
set -u
printf '%s\n' "$@" >>"$FORGE/argv"
url=
out=
method=GET
data=
connect_timeout=none
max_time=none
while [ $# -gt 0 ]; do
  case $1 in
    -K | --config)
      [ "$2" = - ] || exit 2
      sed -n 's/^header = "Authorization: token \(.*\)"$/\1/p' | sed 's/\\\(.\)/\1/g' |
        jq -R . >"$FORGE/token"
      shift 2
      ;;
    -o)
      out=$2
      shift 2
      ;;
    -X)
      method=$2
      shift 2
      ;;
    --data)
      data=$2
      shift 2
      ;;
    --connect-timeout)
      connect_timeout=$2
      shift 2
      ;;
    --max-time)
      max_time=$2
      shift 2
      ;;
    -w | -H)
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url=$1
      shift
      ;;
  esac
done

jq -n --arg b "${url%%/repos/*}" '$b' >"$FORGE/base"
rest=${url#*/api/v1/repos/}
owner=${rest%%/*}
rest=${rest#*/}
name=${rest%%/*}
path=${rest#"$name"}
echo "$method /repos/$owner/$name$path" >>"$FORGE/calls"
echo "connect-timeout=$connect_timeout max-time=$max_time" >>"$FORGE/timeouts"

status=200
body='{}'

dropped() { [ "$(cat "$FORGE/drop" 2>/dev/null)" = "$1" ]; }

if [ "$(cat "$FORGE/fail" 2>/dev/null)" = "$method $path" ]; then
  status=500
  body='{"message":"the fake forge failed"}'
elif [ -e "$FORGE/forbid-issue" ] && [[ $path == /labels* ]]; then
  status=403
  body='{"message":"token does not have at least one of required scope(s): [read:issue]"}'
elif [ -e "$FORGE/forbid" ]; then
  status=403
  body='{"message":"user should be an owner or a collaborator with admin write of a repository"}'
elif [ "$owner/$name" != "$(cat "$FORGE/adopter")" ]; then
  status=404
  body='{"message":"repository does not exist"}'
else
  case "$method $path" in
    "GET ")
      body=$(cat "$FORGE/repo.json")
      ;;
    "PATCH ")
      body=$(jq -c --argjson p "$data" '. * $p' "$FORGE/repo.json")
      dropped repo || printf '%s' "$body" >"$FORGE/repo.json"
      ;;
    "GET /collaborators/"*/permission)
      user=${path#/collaborators/}
      user=${user%/permission}
      if [ -e "$FORGE/collab-$user" ]; then
        body=$(jq -cn --argjson p "$(cat "$FORGE/collab-$user")" '{permission: $p, role_name: $p}')
      else
        status=404
        body='{"message":"not found"}'
      fi
      ;;
    "GET /collaborators/"*)
      user=${path#/collaborators/}
      body=
      [ -e "$FORGE/collab-$user" ] && status=204 || status=404
      ;;
    "PUT /collaborators/"*)
      user=${path#/collaborators/}
      dropped collab || jq -c .permission <<<"$data" >"$FORGE/collab-$user"
      status=204
      body=
      ;;
    "GET /branch_protections/"*)
      rule=${path#/branch_protections/}
      if [ -e "$FORGE/bp-$rule.json" ]; then
        body=$(cat "$FORGE/bp-$rule.json")
      else
        status=404
        body='{"message":"not found"}'
      fi
      ;;
    "POST /branch_protections")
      rule=$(jq -r .rule_name <<<"$data")
      if [ -e "$FORGE/bp-$rule.json" ]; then
        status=422
        body='{"message":"branch protection already exist"}'
      else
        body=$(jq -cn --argjson p "$data" '{
          rule_name: $p.rule_name, branch_name: $p.rule_name,
          enable_push: false, enable_push_whitelist: false,
          push_whitelist_usernames: null, push_whitelist_teams: null,
          enable_status_check: false, status_check_contexts: null,
          block_on_outdated_branch: false, block_on_rejected_reviews: false,
          apply_to_admins: false, required_approvals: 0
        } * $p | .enable_push_whitelist = (.enable_push and .enable_push_whitelist)')
        dropped "bp-$rule" || printf '%s' "$body" >"$FORGE/bp-$rule.json"
        status=201
      fi
      ;;
    "PATCH /branch_protections/"*)
      rule=${path#/branch_protections/}
      if [ -e "$FORGE/bp-$rule.json" ]; then
        body=$(jq -c --argjson p "$data" '
          (if $p | has("enable_push") | not then $p | del(.enable_push_whitelist)
           elif $p.enable_push then $p
           else $p + {enable_push_whitelist: false} end) as $p
          | . * $p' "$FORGE/bp-$rule.json")
        dropped "bp-$rule" || printf '%s' "$body" >"$FORGE/bp-$rule.json"
      else
        status=404
        body='{"message":"not found"}'
      fi
      ;;
    "GET /contents/.forgejo/workflows/gates.yml?ref=main")
      if [ ! -e "$FORGE/no-gates-on-main" ]; then
        body='{"name":"gates.yml","type":"file"}'
      else
        status=404
        body='{"message":"not found"}'
      fi
      ;;
    "GET /contents/.forgejo/workflows/update.yml?ref=main")
      if [ ! -e "$FORGE/no-update-on-main" ]; then
        body='{"name":"update.yml","type":"file"}'
      else
        status=404
        body='{"message":"not found"}'
      fi
      ;;
    "GET /labels?limit=50&page="*)
      page=${path##*page=}
      body=$(jq -c --argjson p "$page" '.[($p - 1) * 50:$p * 50]' "$FORGE/labels.json")
      ;;
    "POST /labels")
      body=$(jq -c --argjson p "$data" '{id: (length + 1)} + $p' "$FORGE/labels.json")
      dropped labels || jq -c --argjson l "$body" '. + [$l]' "$FORGE/labels.json" >"$FORGE/labels.next"
      [ -e "$FORGE/labels.next" ] && mv "$FORGE/labels.next" "$FORGE/labels.json"
      status=201
      ;;
    "GET /tag_protections")
      body=$(cat "$FORGE/tags.json")
      ;;
    "POST /tag_protections")
      body=$(jq -c --argjson p "$data" \
        '{id: (length + 1), whitelist_usernames: [], whitelist_teams: []} * $p' "$FORGE/tags.json")
      dropped tags || jq -c --argjson t "$body" '. + [$t]' "$FORGE/tags.json" >"$FORGE/tags.next"
      [ -e "$FORGE/tags.next" ] && mv "$FORGE/tags.next" "$FORGE/tags.json"
      status=201
      ;;
    "PATCH /tag_protections/"*)
      id=${path#/tag_protections/}
      body=$(jq -c --argjson id "$id" --argjson p "$data" '.[] | select(.id == $id) | . * $p' "$FORGE/tags.json")
      dropped tags || jq -c --argjson id "$id" --argjson p "$data" \
        'map(if .id == $id then . * $p else . end)' "$FORGE/tags.json" >"$FORGE/tags.next"
      [ -e "$FORGE/tags.next" ] && mv "$FORGE/tags.next" "$FORGE/tags.json"
      ;;
    *)
      status=404
      body='{"message":"the fake forge has no such endpoint"}'
      ;;
  esac
fi

printf '%s' "$body" >"$out"
printf '%s' "$status"
exit 0
STUB
chmod +x "$stub/curl"

BARE_REPO='{"default_merge_style":"merge","allow_merge_commits":true,"allow_rebase":true,"allow_rebase_explicit":true,"allow_squash_merge":true,"allow_fast_forward_only_merge":true}'
CONTRACT_REPO='{"default_merge_style":"fast-forward-only","allow_merge_commits":false,"allow_rebase":false,"allow_rebase_explicit":false,"allow_squash_merge":false,"allow_fast_forward_only_merge":true}'

seed() {
  rm -rf "$FORGE"
  mkdir -p "$FORGE"
  : >"$FORGE/calls"
  : >"$FORGE/argv"
  : >"$FORGE/timeouts"
  echo "rob/adopter" >"$FORGE/adopter"
  printf '%s' "$BARE_REPO" >"$FORGE/repo.json"
  echo '[]' >"$FORGE/tags.json"
  echo '[]' >"$FORGE/labels.json"
}

seed_contract() {
  seed
  printf '%s' "$CONTRACT_REPO" >"$FORGE/repo.json"
  jq -cn '[{id: 1, name: "needs-rebase"}, {id: 2, name: "in-merge-train"}, {id: 3, name: "merge-train-failed"}, {id: 4, name: "alternate-runner"}]' >"$FORGE/labels.json"
  echo '"write"' >"$FORGE/collab-cd-pipeline"
  echo '"write"' >"$FORGE/collab-cd-renovate"
  jq -cn --arg c "$CONTEXT" --arg a "$ACCEPTANCE_CONTEXT" '{
    rule_name: "main", enable_push: true, enable_push_whitelist: true,
    push_whitelist_usernames: ["cd-pipeline"], push_whitelist_teams: null,
    enable_status_check: true, status_check_contexts: [$c, $a],
    block_on_outdated_branch: true, block_on_rejected_reviews: true, apply_to_admins: false
  }' >"$FORGE/bp-main.json"
  jq -cn '{
    rule_name: "releasable", enable_push: true, enable_push_whitelist: true,
    push_whitelist_usernames: ["cd-pipeline"], push_whitelist_teams: null,
    enable_status_check: false, status_check_contexts: null, apply_to_admins: false
  }' >"$FORGE/bp-releasable.json"
  jq -cn '[
    {id: 1, name_pattern: "v*", whitelist_usernames: ["cd-pipeline"], whitelist_teams: []},
    {id: 2, name_pattern: "stable", whitelist_usernames: ["cd-pipeline"], whitelist_teams: []}
  ]' >"$FORGE/tags.json"
}

run_script() {
  : >"$FORGE/calls"
  : >"$FORGE/argv"
  : >"$FORGE/timeouts"
  rm -f "$FORGE/token" "$FORGE/base"
  [ "$#" -gt 0 ] || set -- --environment-tag stable rob/adopter
  env PATH="$stub:$PATH" FORGE_API="${FORGE_API-https://forge.example/api/v1}" \
    FORGE_ADMIN_TOKEN="${FORGE_ADMIN_TOKEN-an-admin-token}" \
    bash "$SCRIPT_UNDER_TEST" "$@" 2>&1
}

calls() { cat "$FORGE/calls"; }
writes() { grep -vE '^GET ' "$FORGE/calls"; }
state() { jq -r "$2" "$FORGE/$1"; }

case_result=
expect() {
  local what=$1 wanted=${2:-} got
  case "$what" in
    exit)
      [ "$status" = "$wanted" ] && return 0
      case_result="expected exit $wanted, got $status"
      ;;
    red)
      [ "$status" != 0 ] && return 0
      case_result="expected a non-zero exit, got 0"
      ;;
    says)
      grep -qF -- "$wanted" <<<"$output" && return 0
      case_result="expected output to hold '$wanted'"
      ;;
    silent)
      grep -qF -- "$wanted" <<<"$output" || return 0
      case_result="expected output not to hold '$wanted'"
      ;;
    called)
      grep -qxF -- "$wanted" "$FORGE/calls" && return 0
      case_result="expected the call '$wanted'"
      ;;
    off-argv)
      grep -qF -- "$wanted" "$FORGE/argv" || return 0
      case_result="expected curl's argv not to hold '$wanted'"
      ;;
    timeouts)
      [ "$(grep -cxF -- "$wanted" "$FORGE/timeouts")" = "$(wc -l <"$FORGE/calls")" ] && return 0
      case_result="expected '$wanted' on every curl call, got: $(sort -u "$FORGE/timeouts" | tr '\n' ';')"
      ;;
    no-calls)
      [ ! -s "$FORGE/calls" ] && return 0
      case_result="expected no forge call"
      ;;
    no-writes-to)
      ! writes | grep -qF -- "$wanted" && return 0
      case_result="expected no write to '$wanted', got: $(writes | tr '\n' ';')"
      ;;
    no-writes)
      [ -z "$(writes)" ] && return 0
      case_result="expected no write, got: $(writes | tr '\n' ';')"
      ;;
    before)
      local first second
      first=$(grep -nxF -- "$2" <<<"$(calls)" | head -n 1 | cut -d: -f1)
      second=$(grep -nxF -- "$3" <<<"$(calls)" | head -n 1 | cut -d: -f1)
      [ -n "$first" ] && [ -n "$second" ] && [ "$first" -lt "$second" ] && return 0
      case_result="expected '$2' before '$3'"
      ;;
    state)
      got=$(state "$2" "$3")
      [ "$got" = "$4" ] && return 0
      case_result="expected $2 '$3' to read '$4', got '$got'"
      ;;
  esac
  return 1
}

report() {
  local name=$1
  ran=$((ran + 1))
  if [ -z "$case_result" ]; then
    say "ok: $name"
    return
  fi
  failed=$((failed + 1))
  say "FAILED: $name: $case_result"
  echo "$output" | sed 's/^/    /'
  echo "    calls:"
  calls | sed 's/^/      /'
  case_result=
}

seed
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "repository rob/adopter: default_merge_style: updated from \"merge\" to \"fast-forward-only\"" &&
  expect says "repository rob/adopter: allow_rebase: updated from true to false" &&
  expect says "repository rob/adopter: allow_squash_merge: updated from true to false" &&
  expect says "repository rob/adopter: allow_fast_forward_only_merge: unchanged (true)" &&
  expect says "label needs-rebase: created" &&
  expect says "label in-merge-train: created" &&
  expect says "label alternate-runner: created" &&
  expect says "label merge-train-failed: created" &&
  expect says "collaborator cd-pipeline: permission: created (\"write\")" &&
  expect says "collaborator cd-renovate: permission: created (\"write\")" &&
  expect says "branch protection main: enable_push: created (true)" &&
  expect says "branch protection main: push_whitelist_usernames: created ([\"cd-pipeline\"])" &&
  expect says "branch protection main: status_check_contexts: created ([\"$CONTEXT\",\"$ACCEPTANCE_CONTEXT\"])" &&
  expect says "branch protection main: block_on_outdated_branch: created (true)" &&
  expect says "branch protection main: block_on_rejected_reviews: created (true)" &&
  expect says "branch protection releasable: push_whitelist_usernames: created ([\"cd-pipeline\"])" &&
  expect says "tag protection v*: whitelist_usernames: created ([\"cd-pipeline\"])" &&
  expect says "tag protection stable: whitelist_usernames: created ([\"cd-pipeline\"])" &&
  expect state repo.json '[.default_merge_style, .allow_merge_commits, .allow_rebase, .allow_rebase_explicit, .allow_squash_merge, .allow_fast_forward_only_merge] | join(",")' "fast-forward-only,false,false,false,false,true" &&
  expect state labels.json 'map(.name) | join(",")' "needs-rebase,in-merge-train,merge-train-failed,alternate-runner" &&
  expect state labels.json 'map(.color | test("^#[0-9a-f]{6}$")) | all' "true" &&
  expect state bp-main.json '[.enable_push, .enable_push_whitelist, .block_on_outdated_branch, .enable_status_check, .block_on_rejected_reviews] | join(",")' "true,true,true,true,true" &&
  expect state bp-main.json '.push_whitelist_usernames | join(",")' "cd-pipeline" &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$CONTEXT,$ACCEPTANCE_CONTEXT" &&
  expect state bp-releasable.json '[.enable_push, .enable_push_whitelist] | join(",")' "true,true" &&
  expect state bp-releasable.json '.push_whitelist_usernames | join(",")' "cd-pipeline" &&
  expect state tags.json 'map("\(.name_pattern)=\(.whitelist_usernames | join("+"))") | join(",")' "v*=cd-pipeline,stable=cd-pipeline" &&
  expect state collab-cd-pipeline '.' "write" &&
  expect state collab-cd-renovate '.' "write" &&
  expect before "PUT /repos/rob/adopter/collaborators/cd-pipeline" "POST /repos/rob/adopter/branch_protections" &&
  expect says "1 setting(s) unchanged, 22 created, 5 updated, 0 left as they are beyond the contract, 0 left as they are looser than the contract" &&
  expect timeouts "connect-timeout=10 max-time=60" &&
  expect state token '.' "an-admin-token" &&
  expect off-argv "an-admin-token" &&
  expect silent "an-admin-token"
report "a bare adopter gets every setting in the contract's forge lines, the log names each, and the token reaches neither the log nor curl's argv"

output=$(run_script)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect silent ": created" &&
  expect silent ": updated" &&
  expect says "repository rob/adopter: default_merge_style: unchanged (\"fast-forward-only\")" &&
  expect says "label in-merge-train: unchanged" &&
  expect says "collaborator cd-pipeline: permission: unchanged (\"write\")" &&
  expect says "branch protection main: status_check_contexts: unchanged ([\"$CONTEXT\",\"$ACCEPTANCE_CONTEXT\"])" &&
  expect says "branch protection main: push_whitelist_usernames: unchanged ([\"cd-pipeline\"])" &&
  expect says "branch protection releasable: enable_push_whitelist: unchanged (true)" &&
  expect says "tag protection stable: whitelist_usernames: unchanged ([\"cd-pipeline\"])" &&
  expect says "28 setting(s) unchanged, 0 created, 0 updated, 0 left as they are beyond the contract, 0 left as they are looser than the contract"
report "a second run writes nothing and reports every setting unchanged"

seed_contract
for rule in main releasable; do
  jq -c '.enable_push = true | .enable_push_whitelist = false | .push_whitelist_usernames = []' \
    "$FORGE/bp-$rule.json" >"$FORGE/next" && mv "$FORGE/next" "$FORGE/bp-$rule.json"
done
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "branch protection main: enable_push_whitelist: updated from false to true" &&
  expect says "branch protection releasable: enable_push_whitelist: updated from false to true" &&
  expect state bp-main.json '[.enable_push, .enable_push_whitelist, (.push_whitelist_usernames | join(","))] | join(",")' "true,true,cd-pipeline" &&
  expect state bp-releasable.json '[.enable_push, .enable_push_whitelist, (.push_whitelist_usernames | join(","))] | join(",")' "true,true,cd-pipeline"
report "a push open to every writer gets its whitelist turned on, although Forgejo reads enable_push_whitelist only beside enable_push"

output=$(run_script)
status=$?
expect exit 0 &&
  expect no-writes
report "after the push whitelist is turned on, a second run writes nothing"

seed
echo bp-main >"$FORGE/drop"
output=$(run_script)
status=$?
expect red &&
  expect says "branch protection main: status_check_contexts: REFUSED"
report "a branch protection the forge accepts but does not hold turns the run red and names it"

seed
echo repo >"$FORGE/drop"
output=$(run_script)
status=$?
expect red &&
  expect says "repository rob/adopter: default_merge_style: REFUSED"
report "a merge style the forge accepts but does not hold turns the run red and names it"

seed
echo tags >"$FORGE/drop"
output=$(run_script)
status=$?
expect red &&
  expect says "tag protection v*: whitelist_usernames: REFUSED"
report "a tag protection the forge accepts but does not hold turns the run red and names it"

seed
echo labels >"$FORGE/drop"
output=$(run_script)
status=$?
expect red &&
  expect says "label needs-rebase: REFUSED"
report "a label the forge accepts but does not hold turns the run red and names it"

seed_contract
jq -cn '[range(1; 60) | {id: ., name: "other-\(.)"}] + [{id: 60, name: "merge-train-failed"}]' >"$FORGE/labels.json"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "label merge-train-failed: unchanged" &&
  expect says "label needs-rebase: created" &&
  expect called "GET /repos/rob/adopter/labels?limit=50&page=2" &&
  expect state labels.json '[.[].name | select(startswith("other-") | not)] | join(",")' "merge-train-failed,needs-rebase,in-merge-train,alternate-runner"
report "a label on a later page of the label list counts as there, and only the missing labels are created"

seed
echo collab >"$FORGE/drop"
output=$(run_script)
status=$?
expect red &&
  expect says "collaborator cd-pipeline: permission: REFUSED"
report "a collaborator the forge accepts but does not hold turns the run red and names it"

seed_contract
jq -c '.apply_to_admins = true | .status_check_contexts += ["other-ci / build (pull_request)"] | .push_whitelist_teams = ["owners"]' \
  "$FORGE/bp-main.json" >"$FORGE/next" && mv "$FORGE/next" "$FORGE/bp-main.json"
jq -c '.apply_to_admins = true | .push_whitelist_usernames += ["rob"] | .push_whitelist_teams = ["owners"]' "$FORGE/bp-releasable.json" >"$FORGE/next" &&
  mv "$FORGE/next" "$FORGE/bp-releasable.json"
jq -c 'map(if .name_pattern == "v*" then .whitelist_teams = ["owners"] else . end)' "$FORGE/tags.json" >"$FORGE/next" &&
  mv "$FORGE/next" "$FORGE/tags.json"
output=$(run_script)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "branch protection main: apply_to_admins: left as it is, beyond the contract: holds true" &&
  expect says "branch protection main: status_check_contexts: unchanged ([\"$CONTEXT\",\"$ACCEPTANCE_CONTEXT\",\"other-ci / build (pull_request)\"])" &&
  expect says "branch protection main: status_check_contexts: left as it is, beyond the contract: also holds [\"other-ci / build (pull_request)\"]" &&
  expect says "branch protection main: push_whitelist_teams: left as it is, looser than the contract: also holds [\"owners\"]" &&
  expect says "branch protection releasable: apply_to_admins: left as it is, beyond the contract: holds true" &&
  expect says "branch protection releasable: push_whitelist_usernames: left as it is, looser than the contract: also holds [\"rob\"]" &&
  expect says "branch protection releasable: push_whitelist_teams: left as it is, looser than the contract: also holds [\"owners\"]" &&
  expect says "tag protection v*: whitelist_teams: left as it is, looser than the contract: also holds [\"owners\"]" &&
  expect says "3 left as they are beyond the contract, 4 left as they are looser than the contract" &&
  expect state bp-main.json '.apply_to_admins' "true"
report "a stricter setting is left and reported as beyond the contract, and an extra whitelist name as looser than it"

seed_contract
echo '"admin"' >"$FORGE/collab-cd-pipeline"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "collaborator cd-pipeline: permission: updated from \"admin\" to \"write\"" &&
  expect state collab-cd-pipeline '.' "write"
report "an admin collaborator is brought down to write, so the gate identity cannot dismiss its own stop"

seed_contract
jq -c '.status_check_contexts = ["other-ci / build (pull_request)"]' \
  "$FORGE/bp-main.json" >"$FORGE/next" && mv "$FORGE/next" "$FORGE/bp-main.json"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "branch protection main: status_check_contexts: updated from [\"other-ci / build (pull_request)\"] to [\"other-ci / build (pull_request)\",\"$CONTEXT\",\"$ACCEPTANCE_CONTEXT\"]" &&
  expect state bp-main.json '.status_check_contexts | join(",")' "other-ci / build (pull_request),$CONTEXT,$ACCEPTANCE_CONTEXT"
report "an update adds the gate job context and keeps the extra context it found"

seed
touch "$FORGE/no-gates-on-main"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "gates.yml is not on main" &&
  expect says "branch protection main: status_check_contexts: created ([\"$ACCEPTANCE_CONTEXT\"])" &&
  expect called "GET /repos/rob/adopter/contents/.forgejo/workflows/gates.yml?ref=main" &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$ACCEPTANCE_CONTEXT" &&
  expect state bp-main.json '.enable_status_check' "true"
report "a fresh repo whose main lacks the gate job file requires only ci:acceptance, and says the gate is added on the next run"

seed_contract
touch "$FORGE/no-gates-on-main"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "branch protection main: status_check_contexts: updated from [\"$CONTEXT\",\"$ACCEPTANCE_CONTEXT\"] to [\"$ACCEPTANCE_CONTEXT\"]" &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$ACCEPTANCE_CONTEXT" &&
  expect state bp-main.json '.enable_status_check' "true"
report "a repo protected in the old order drops the gate job requirement that cannot report and keeps ci:acceptance"

seed_contract
touch "$FORGE/no-gates-on-main"
jq -c '.status_check_contexts += ["other-ci / build (pull_request)"]' \
  "$FORGE/bp-main.json" >"$FORGE/next" && mv "$FORGE/next" "$FORGE/bp-main.json"
output=$(run_script)
status=$?
expect exit 0 &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$ACCEPTANCE_CONTEXT,other-ci / build (pull_request)"
report "dropping the gate job requirement keeps the extra contexts it found"

seed_contract
jq -c '.status_check_contexts += ["acknowledgement-gate / acknowledgement-gate (pull_request_target)", "acknowledgement-gate / cd-acknowledgement-gate (pull_request_target)", "other-ci / build (pull_request)"]' \
  "$FORGE/bp-main.json" >"$FORGE/next" && mv "$FORGE/next" "$FORGE/bp-main.json"
output=$(run_script)
status=$?
expect exit 0 &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$CONTEXT,$ACCEPTANCE_CONTEXT,other-ci / build (pull_request)"
report "main stops requiring the acknowledgement gate's job, under its old name and its current one, and keeps the other extra contexts"

seed_contract
touch "$FORGE/no-gates-on-main"
output=$(run_script)
status=$?
output=$(run_script)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "branch protection main: status_check_contexts: unchanged ([\"$ACCEPTANCE_CONTEXT\"])"
report "a second run on a repo without the gate job file on main writes nothing"

seed_contract
touch "$FORGE/no-gates-on-main"
output=$(run_script)
rm "$FORGE/no-gates-on-main"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "gates.yml is on main, so main requires" &&
  expect says "branch protection main: status_check_contexts: updated from [\"$ACCEPTANCE_CONTEXT\"] to [\"$ACCEPTANCE_CONTEXT\",\"$CONTEXT\"]" &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$ACCEPTANCE_CONTEXT,$CONTEXT"
report "once the file is on main, the next run adds the gate job requirement back"

seed
touch "$FORGE/no-update-on-main"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "NOTE: .forgejo/workflows/update.yml is not on main" &&
  expect says "Land the seed pull request, then run this command again" &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$CONTEXT,$COMMIT_CONTEXT"
report "a repo whose main lacks the merge queue caller requires ci:commit, not ci:acceptance, and says to land the seed pull request and run again"

seed_contract
touch "$FORGE/no-update-on-main"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "branch protection main: status_check_contexts: updated from [\"$CONTEXT\",\"$ACCEPTANCE_CONTEXT\"] to [\"$CONTEXT\",\"$COMMIT_CONTEXT\"]" &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$CONTEXT,$COMMIT_CONTEXT"
report "without the merge queue caller on main, a ci:acceptance requirement is dropped and ci:commit added"

rm "$FORGE/no-update-on-main"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "update.yml is on main, so main requires" &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$CONTEXT,$ACCEPTANCE_CONTEXT"
report "once the merge queue caller is on main, the next run requires ci:acceptance and drops the ci:commit bootstrap requirement"

seed_contract
jq -c --argjson r "$RETIRED_CONTEXTS" '.status_check_contexts += $r' \
  "$FORGE/bp-main.json" >"$FORGE/next" && mv "$FORGE/next" "$FORGE/bp-main.json"
output=$(run_script)
status=$?
expect exit 0 &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$CONTEXT,$ACCEPTANCE_CONTEXT"
report "main stops requiring the freeze, merge-train and title contexts that cd-gates replaced (#1512)"

seed_contract
jq -c '.status_check_contexts += ["merge-request / ci:deploy (pull_request)"]' \
  "$FORGE/bp-main.json" >"$FORGE/next" && mv "$FORGE/next" "$FORGE/bp-main.json"
output=$(run_script)
status=$?
expect exit 0 &&
  expect state bp-main.json '.status_check_contexts | join(",")' "$CONTEXT,$ACCEPTANCE_CONTEXT"
report "main stops requiring the standalone deploy context, which acceptance already enforces (#1512)"

seed_contract
touch "$FORGE/no-gates-on-main"
echo bp-main >"$FORGE/drop"
output=$(run_script)
status=$?
expect red &&
  expect says "branch protection main: status_check_contexts: REFUSED. The forge accepted the write and holds"
report "a dropped requirement the forge still holds turns the run red and names it"

seed_contract
echo "GET /contents/.forgejo/workflows/gates.yml?ref=main" >"$FORGE/fail"
output=$(run_script)
status=$?
expect red &&
  expect says "REFUSED. reading .forgejo/workflows/gates.yml on main of rob/adopter returned HTTP 500" &&
  expect no-writes
report "an unreadable gate job file refuses the run before any write"

seed_contract
jq -c '.enable_push = false | .enable_push_whitelist = false | .push_whitelist_usernames = null' \
  "$FORGE/bp-main.json" >"$FORGE/next" && mv "$FORGE/next" "$FORGE/bp-main.json"
echo '"read"' >"$FORGE/collab-cd-pipeline"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "branch protection main: enable_push: updated from false to true" &&
  expect says "branch protection main: push_whitelist_usernames: updated from [] to [\"cd-pipeline\"]" &&
  expect says "collaborator cd-pipeline: permission: updated from \"read\" to \"write\"" &&
  expect state bp-main.json '[.enable_push, .enable_push_whitelist] | join(",")' "true,true" &&
  expect state bp-main.json '.push_whitelist_usernames | join(",")' "cd-pipeline" &&
  expect state collab-cd-pipeline '.' "write"
report "a setting below the contract is updated from what it held"

seed_contract
jq -c '.push_whitelist_usernames = []' "$FORGE/bp-releasable.json" >"$FORGE/next" &&
  mv "$FORGE/next" "$FORGE/bp-releasable.json"
jq -c 'map(.whitelist_usernames = [])' "$FORGE/tags.json" >"$FORGE/next" && mv "$FORGE/next" "$FORGE/tags.json"
output=$(run_script)
status=$?
expect exit 0 &&
  expect says "tag protection v*: whitelist_usernames: updated from [] to [\"cd-pipeline\"]" &&
  expect says "tag protection stable: whitelist_usernames: updated from [] to [\"cd-pipeline\"]" &&
  expect says "branch protection releasable: push_whitelist_usernames: updated from [] to [\"cd-pipeline\"]" &&
  expect called "PATCH /repos/rob/adopter/tag_protections/1" &&
  expect called "PATCH /repos/rob/adopter/tag_protections/2" &&
  expect called "PATCH /repos/rob/adopter/branch_protections/releasable" &&
  expect state tags.json 'map("\(.id):\(.name_pattern)=\(.whitelist_usernames | join("+"))") | join(",")' "1:v*=cd-pipeline,2:stable=cd-pipeline" &&
  expect state bp-releasable.json '.push_whitelist_usernames | join(",")' "cd-pipeline"
report "an existing tag protection and releasable rule below the contract are updated in place"

seed_contract
jq -c 'map(if .name_pattern == "v*" then .whitelist_usernames = [] else . end)' "$FORGE/tags.json" >"$FORGE/next" &&
  mv "$FORGE/next" "$FORGE/tags.json"
echo tags >"$FORGE/drop"
output=$(run_script)
status=$?
expect red &&
  expect called "PATCH /repos/rob/adopter/tag_protections/1" &&
  expect says "tag protection v*: whitelist_usernames: REFUSED"
report "an update to an existing tag protection that the forge does not hold turns the run red and names it"

seed
output=$(run_script --environment-tag stable,preview --environment-tag qa rob/adopter)
status=$?
expect exit 0 &&
  expect state tags.json 'map(.name_pattern) | join(",")' "v*,stable,preview,qa"
report "--environment-tag repeats, and each one splits on commas"

seed
output=$(run_script rob/adopter)
status=$?
expect exit 0 &&
  expect says "no environment tag was given" &&
  expect state tags.json 'map(.name_pattern) | join(",")' "v*"
report "no environment tag protects v* alone and says so"

seed
output=$(FORGE_ADMIN_TOKEN="" run_script)
status=$?
expect exit 2 &&
  expect says "the token is empty" &&
  expect says "usage: forgejo/forge-setup.sh" &&
  expect silent "secret" &&
  expect no-calls
report "no --token and an empty FORGE_ADMIN_TOKEN refuse with the usage before any forge call"

seed
output=$(run_script --token a-flag-token)
status=$?
expect exit 2 &&
  expect says "no adopter was named" &&
  expect says "usage: forgejo/forge-setup.sh" &&
  expect no-calls
report "no adopter refuses with the usage before any forge call"

seed
output=$(run_script rob/adopter rob/other)
status=$?
expect exit 2 &&
  expect says "2 adopters were named" &&
  expect no-calls
report "two adopters refuse with the usage before any forge call"

seed
output=$(run_script --tag stable rob/adopter)
status=$?
expect exit 2 &&
  expect says "'--tag' is not an option" &&
  expect no-calls
report "an unknown option refuses with the usage before any forge call"

seed
output=$(run_script rob/adopter --token)
status=$?
expect exit 2 &&
  expect says "--token takes a value" &&
  expect no-calls
report "an option with no value refuses with the usage before any forge call"

seed
output=$(FORGE_ADMIN_TOKEN="" run_script --help)
status=$?
expect exit 0 &&
  expect says "usage: forgejo/forge-setup.sh" &&
  expect says "--environment-tag <tag>" &&
  expect says "https://forgejo.clarob.uk/api/v1" &&
  expect says "write:repository and write:issue" &&
  expect no-calls
report "--help prints the usage, names the token's scopes and calls nothing"

seed
output=$(FORGE_ADMIN_TOKEN=an-env-token run_script --token a-flag-token rob/adopter)
status=$?
expect exit 0 &&
  expect state token '.' "a-flag-token" &&
  expect off-argv "a-flag-token" &&
  expect silent "a-flag-token"
report "--token wins over FORGE_ADMIN_TOKEN, and reaches neither the log nor curl's argv"

seed
output=$(run_script --token 'a-"quoted"\token' rob/adopter)
status=$?
expect exit 0 &&
  expect state token '.' 'a-"quoted"\token' &&
  expect off-argv "quoted"
report "a token with a quote and a backslash reaches the forge as it is"

seed
output=$(run_script --token $'a-token\nmax-time = 1' rob/adopter)
status=$?
expect exit 2 &&
  expect says "the token holds a line break" &&
  expect no-calls
report "a token with a line break refuses before any forge call"

seed
output=$(FORGE_ADMIN_TOKEN=an-env-token run_script rob/adopter)
status=$?
expect exit 0 &&
  expect state token '.' "an-env-token"
report "FORGE_ADMIN_TOKEN supplies the token when --token is absent"

seed
output=$(FORGE_API=https://env.example/api/v1 run_script --forge https://flag.example/api/v1/ rob/adopter)
status=$?
expect exit 0 &&
  expect state base '.' "https://flag.example/api/v1"
report "--forge wins over FORGE_API"

seed
output=$(FORGE_API=https://env.example/api/v1 run_script rob/adopter)
status=$?
expect exit 0 &&
  expect state base '.' "https://env.example/api/v1"
report "FORGE_API supplies the forge when --forge is absent"

seed
output=$(FORGE_API="" run_script rob/adopter)
status=$?
expect exit 0 &&
  expect state base '.' "https://forgejo.clarob.uk/api/v1"
report "with neither --forge nor FORGE_API, the forge is https://forgejo.clarob.uk/api/v1"

for bad in "rob" "rob/../x" "rob/." "rob/adopter/extra" "/adopter" "rob/a b"; do
  seed
  output=$(run_script -- "$bad")
  status=$?
  expect exit 1 &&
    expect says "is not an owner/name" &&
    expect no-calls
  report "adopter '$bad' refuses before any forge call"
done

for bad in "st*ble" "-stable" "a..b" "stable.lock" "stable/" "stable/.next" "a@{b" "@"; do
  seed
  output=$(run_script --environment-tag "$bad" rob/adopter)
  status=$?
  expect exit 2 &&
    expect says "'$bad' is not a tag name" &&
    expect says "usage: forgejo/forge-setup.sh" &&
    expect no-calls
  report "environment tag '$bad' refuses with the usage before any forge call"
done

for bad in "a b" "stable, qa" $'stable\nqa'; do
  seed
  output=$(run_script --environment-tag "$bad" rob/adopter)
  status=$?
  expect exit 2 &&
    expect says "holds whitespace" &&
    expect says "usage: forgejo/forge-setup.sh" &&
    expect no-calls
  report "environment tag '${bad//$'\n'/\\n}' holds whitespace and refuses with the usage before any forge call"
done

for given in "--environment-tag stable --environment-tag stable" "--environment-tag stable,qa,stable"; do
  seed
  read -ra args <<<"$given"
  output=$(run_script "${args[@]}" rob/adopter)
  status=$?
  expect exit 2 &&
    expect says "environment tag 'stable' was given twice" &&
    expect says "usage: forgejo/forge-setup.sh" &&
    expect no-calls
  report "'$given' gives stable twice and refuses with the usage before any forge call"
done

seed
touch "$FORGE/forbid"
output=$(run_script)
status=$?
expect exit 1 &&
  expect says "HTTP 403" &&
  expect says "owner or an admin collaborator of rob/adopter" &&
  expect says "write:repository and write:issue" &&
  expect says "user should be an owner or a collaborator with admin write of a repository"
report "a token that is not an admin of the adopter goes red, says so, and shows the forge's message"

seed
touch "$FORGE/forbid-issue"
output=$(run_script)
status=$?
expect exit 1 &&
  expect says "reading the labels of rob/adopter returned HTTP 403" &&
  expect says "write:issue" &&
  expect no-writes &&
  expect state repo.json '.default_merge_style' "merge"
report "a token without the issue scope goes red at the labels before it changes any setting"

seed
echo "GET /branch_protections/main" >"$FORGE/fail"
output=$(run_script)
status=$?
expect exit 1 &&
  expect says "reading the branch protection on main returned HTTP 500" &&
  expect says "the fake forge failed" &&
  expect silent "owner or an admin collaborator" &&
  expect silent "branch protection main: enable_push" &&
  expect no-writes-to "/branch_protections"
report "a branch protection read that fails with neither 200 nor 404 stops the run and names the read"

seed
output=$(run_script rob/elsewhere)
status=$?
expect exit 1 &&
  expect says "holds no repository rob/elsewhere" &&
  expect no-writes &&
  expect silent "created" &&
  expect called "GET /repos/rob/elsewhere"
report "an adopter the forge does not hold refuses after one read, writes nothing, and reports nothing created"

seed
output=$(run_script --agent-user claude-bot --environment-tag stable rob/adopter)
status=$?
expect exit 0 &&
  expect says "collaborator claude-bot: permission: created (\"write\")" &&
  expect called "PUT /repos/rob/adopter/collaborators/claude-bot" &&
  expect state collab-claude-bot '.' "write" &&
  expect state collab-cd-pipeline '.' "write" &&
  expect before "PUT /repos/rob/adopter/collaborators/cd-pipeline" "PUT /repos/rob/adopter/collaborators/claude-bot"
report "--agent-user makes the bot a write collaborator next to cd-pipeline"

seed_contract
echo '"write"' >"$FORGE/collab-claude-bot"
output=$(run_script --agent-user claude-bot --environment-tag stable rob/adopter)
status=$?
expect exit 0 &&
  expect says "collaborator claude-bot: permission: unchanged (\"write\")" &&
  expect no-writes
report "a bot that already holds write is left alone and a rerun writes nothing"

seed_contract
echo '"admin"' >"$FORGE/collab-claude-bot"
output=$(run_script --agent-user claude-bot --environment-tag stable rob/adopter)
status=$?
expect exit 0 &&
  expect says "collaborator claude-bot: permission: updated from \"admin\" to \"write\"" &&
  expect state collab-claude-bot '.' "write"
report "an admin bot is brought down to write, so agents cannot dismiss the gate"

seed
output=$(AGENT_USER=env-bot run_script --environment-tag stable rob/adopter)
status=$?
expect exit 0 &&
  expect state collab-env-bot '.' "write"
report "AGENT_USER supplies the bot when --agent-user is absent"

seed
output=$(AGENT_USER=env-bot run_script --agent-user flag-bot --environment-tag stable rob/adopter)
status=$?
expect exit 0 &&
  expect state collab-flag-bot '.' "write" &&
  expect no-writes-to "collaborators/env-bot"
report "--agent-user wins over AGENT_USER"

seed
output=$(run_script)
status=$?
expect exit 0 &&
  expect no-writes-to "collaborators/claude-bot" &&
  expect silent "collaborator claude-bot"
report "without --agent-user no bot is touched"

for bad in cd-pipeline CD-Pipeline rob ROB; do
  seed
  output=$(run_script --agent-user "$bad" rob/adopter)
  status=$?
  expect exit 2 &&
    expect says "REFUSED" &&
    expect no-calls
  report "--agent-user $bad is refused before any forge call"
done

seed
output=$(run_script --agent-user 'bad name' rob/adopter)
status=$?
expect exit 2 &&
  expect says "is not a login" &&
  expect no-calls
report "an agent user that is not a login is refused before any forge call"

seed
echo collab >"$FORGE/drop"
output=$(run_script --agent-user claude-bot --environment-tag stable rob/adopter)
status=$?
expect exit 1 &&
  expect says "collaborator claude-bot: permission: REFUSED"
report "a bot collaborator the forge accepts but does not hold turns the run red"

echo
if [ "$failed" -ne 0 ]; then
  say "REFUSED. $failed of $ran case(s) failed."
  exit 1
fi
say "$ran case(s) pass."
