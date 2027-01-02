#!/usr/bin/env bash
# inputs: forgejo/forge-setup-github.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1

SCRIPT_UNDER_TEST=$PWD/forgejo/forge-setup-github.sh

say() { echo "ci:commit:forge-setup-github-test: $*"; }

failed=0
ran=0

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

mkdir -p "$workdir/bin"
FORGE=$workdir/forge
export FORGE

# A fake GitHub. It holds one file for each resource. $FORGE/drop names one write that it does not hold:
# it ignores the write to that path, and stores the ruleset of that name as disabled. It refuses each
# request, as "<method> <path>", that the pattern in $FORGE/refuse matches.
cat >"$workdir/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = api ] || exit 2
shift
method=GET
body=
while [ $# -gt 0 ]; do
  case $1 in
    --method)
      method=$2
      shift 2
      ;;
    --input)
      body=$(cat)
      shift 2
      ;;
    --paginate) shift ;;
    *)
      path=$1
      shift
      ;;
  esac
done
path=${path#repos/acme/widget}
path=${path%%\?*}
path=${path#/}
echo "$method $path" >>"$FORGE/calls"
if [ -e "$FORGE/refuse" ] && grep -qE -f "$FORGE/refuse" <<<"$method $path"; then
  echo 'gh: Refused (HTTP 403)' >&2
  exit 1
fi

file=${path:-repo}
file=$FORGE/${file//\//_}
if [ "$method" = GET ]; then
  if [ "$path" = rulesets ]; then
    find "$FORGE" -name 'rulesets_*' -exec cat {} + | jq -s 'map({id, name})'
  elif [ -e "$file" ] && [[ $path == rulesets/* ]]; then
    # GitHub promises no order, and adds fields and defaults of its own.
    jq 'def answered: reverse | to_entries | map(.value + {position: .key});
      (.rules[] | select(.type == "pull_request").parameters) += {required_reviewers: []}
      | (.rules[] | select(.type == "required_status_checks").parameters.required_status_checks) |= answered
      | .rules |= answered' "$file"
  elif [ -e "$file" ]; then
    cat "$file"
  else
    echo 'gh: Not Found (HTTP 404)' >&2
    exit 1
  fi
  exit
fi

drop=$(cat "$FORGE/drop" 2>/dev/null || true)
[ "$drop" != "${path:-repo}" ] || exit 0
case "$method $path" in
  'PATCH ')
    jq --argjson new "$body" '. + $new' "$file" >"$file.new"
    mv "$file.new" "$file"
    ;;
  'POST rulesets' | 'PUT rulesets/'*)
    [ "$drop" != "$(jq -r .name <<<"$body")" ] || body=$(jq '.enforcement = "disabled"' <<<"$body")
    id=${path#rulesets}
    id=${id#/}
    [ -n "$id" ] || id=$(($(find "$FORGE" -name "rulesets_*" | wc -l) + 1))
    jq --argjson id "$id" '.id = $id' <<<"$body" | tee "$FORGE/rulesets_$id"
    ;;
  'PUT actions/'*) printf '%s\n' "$body" >"$file" ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$workdir/bin/gh"

seed() {
  rm -rf "$FORGE"
  mkdir -p "$FORGE"
  : >"$FORGE/calls"
  jq -n '{owner: {type: "Organization"}, permissions: {admin: true},
    allow_squash_merge: true, allow_merge_commit: true, allow_rebase_merge: true}' >"$FORGE/repo"
}

run_script() { PATH="$workdir/bin:$PATH" bash "$SCRIPT_UNDER_TEST" --app-id 4242 acme/widget 2>&1; }

says() { grep -qF -- "$1" <<<"$output"; }
exits() { [ "$status" -eq "$1" ]; }
wrote_nothing() { ! grep -qv '^GET ' "$FORGE/calls"; }
holds() { jq -e "$2" "$FORGE/$1" >/dev/null; }
ruleset() {
  cat "$FORGE"/rulesets_* | jq -se --arg ref "$1" \
    "map(select(.conditions.ref_name == {include: [\$ref], exclude: []})) | length == 1 and (.[0] | $2)" >/dev/null
}
has_rules() { ruleset "$1" "(.rules | sort_by(.type)) == ($2 | sort_by(.type))"; }

expect() {
  "$@" && return
  echo "    expected: $*"
  return 1
}

report() {
  local result=$?
  ran=$((ran + 1))
  if [ "$result" -eq 0 ]; then
    echo "  ok: $1"
  else
    failed=$((failed + 1))
    echo "  FAILED: $1"
    printf '%s\n' "$output" | sed 's/^/    /'
  fi
}

ONLY_THE_APP='.enforcement == "active" and .bypass_actors == [{actor_id: 4242, actor_type: "Integration", bypass_mode: "always"}]'

seed
output=$(run_script)
status=$?
expect exits 0 && expect says "acme/widget holds every setting this run wrote"
report "a repository with no rulesets gets every setting, and the run exits zero"

expect holds repo '.allow_squash_merge and (.allow_merge_commit or .allow_rebase_merge | not)' &&
  expect ruleset refs/heads/main "$ONLY_THE_APP and .target == \"branch\"" &&
  expect ruleset refs/heads/releasable "$ONLY_THE_APP and .target == \"branch\"" &&
  expect ruleset 'refs/tags/v*' "$ONLY_THE_APP and .target == \"tag\"" &&
  expect ruleset refs/tags/stable "$ONLY_THE_APP and .target == \"tag\""
report "squash is the only merge style, and the App is the only bypass actor of the four rulesets"

expect has_rules refs/heads/main '[
    {type: "update"},
    {type: "deletion"},
    {type: "non_fast_forward"},
    {type: "pull_request", parameters: {
      required_approving_review_count: 0,
      dismiss_stale_reviews_on_push: false,
      require_code_owner_review: false,
      require_last_push_approval: false,
      required_review_thread_resolution: false,
      dismissal_restriction: {enabled: true, allowed_actors: [{id: 5, type: "RepositoryRole"}]}}},
    {type: "required_status_checks", parameters: {
      strict_required_status_checks_policy: true,
      required_status_checks: [
        {context: "ci:acceptance", integration_id: 15368},
        {context: "cd-gates", integration_id: 15368}]}}]'
report "only the App can move main, which needs its checks from GitHub Actions, and only an admin may dismiss a review"

ONLY_THE_APP_MOVES_IT='[{type: "creation"}, {type: "update"}, {type: "deletion"}]'
expect has_rules refs/heads/releasable "$ONLY_THE_APP_MOVES_IT" &&
  expect has_rules 'refs/tags/v*' "$ONLY_THE_APP_MOVES_IT" &&
  expect has_rules refs/tags/stable "$ONLY_THE_APP_MOVES_IT"
report "only the App can create, move or delete releasable, v* and stable"

expect holds actions_permissions '.enabled and .allowed_actions == "selected"' &&
  expect holds actions_permissions_selected-actions '. == {github_owned_allowed: true, verified_allowed: false,
    patterns_allowed: ["cachix/install-nix-action@*"]}' &&
  expect holds actions_permissions_workflow '. == {default_workflow_permissions: "read", can_approve_pull_request_reviews: false}' &&
  expect holds actions_permissions_fork-pr-contributor-approval '.approval_policy == "all_external_contributors"'
report "the Actions settings are limited"

jq '.bypass_actors += [{actor_id: 5, actor_type: "RepositoryRole", bypass_mode: "always"}]' \
  "$FORGE/rulesets_1" >"$FORGE/drifted" && mv "$FORGE/drifted" "$FORGE/rulesets_1"
output=$(run_script)
status=$?
expect exits 0 && expect ruleset refs/heads/main "$ONLY_THE_APP"
report "a second run updates the ruleset it finds and removes a bypass actor someone added"

while IFS='|' read -r dropped setting; do
  seed
  echo "$dropped" >"$FORGE/drop"
  output=$(run_script)
  status=$?
  expect exits 1 && expect says "REFUSED. $setting: " && expect [ "$(grep -c REFUSED <<<"$output")" -eq 1 ]
  report "a readback that differs is named: $setting"
done <<'CASES'
repo|merge style
cd-pipeline main|ruleset cd-pipeline main
cd-pipeline releasable|ruleset cd-pipeline releasable
cd-pipeline v*|ruleset cd-pipeline v*
cd-pipeline stable|ruleset cd-pipeline stable
actions/permissions|allowed actions policy
actions/permissions/selected-actions|allowed actions list
actions/permissions/workflow|default token
actions/permissions/fork-pr-contributor-approval|fork run approval
CASES

seed
echo '^(PATCH|POST|PUT) ' >"$FORGE/refuse"
output=$(run_script)
status=$?
expect exits 1 && expect [ "$(grep -c 'REFUSED. .*: GitHub does not hold' <<<"$output")" -eq 9 ] &&
  expect [ "$(grep -cv '^GET ' "$FORGE/calls")" -eq 9 ]
report "a write that GitHub refuses is named, and each later setting still gets its turn"

seed
echo '^GET rulesets$' >"$FORGE/refuse"
output=$(run_script)
status=$?
expect exits 1 && expect [ "$(grep -c 'REFUSED. ruleset .*could not list the rulesets' <<<"$output")" -eq 4 ] &&
  expect says "fork run approval: held" && expect [ "$(grep -c rulesets/ "$FORGE/calls")" -eq 0 ] &&
  expect [ "$(grep -c '^POST ' "$FORGE/calls")" -eq 0 ]
report "a ruleset listing that fails is named for each ruleset, and the other settings still get their turn"

seed
rm "$FORGE/repo"
output=$(run_script)
status=$?
expect exits 1 && expect says "REFUSED. gh could not read acme/widget" && expect wrote_nothing
report "a repository that gh cannot read is refused and nothing is written"

seed
jq '.owner.type = "User"' "$FORGE/repo" >"$FORGE/personal" && mv "$FORGE/personal" "$FORGE/repo"
output=$(run_script)
status=$?
expect exits 1 && expect says "belongs to a person, not an organisation" && expect wrote_nothing
report "a personal repository is refused and nothing is written"

seed
jq '.permissions.admin = false' "$FORGE/repo" >"$FORGE/write" && mv "$FORGE/write" "$FORGE/repo"
output=$(run_script)
status=$?
expect exits 1 && expect says "is not an admin" && expect wrote_nothing
report "a login that is not an admin is refused and nothing is written"

echo
if [ "$failed" -ne 0 ]; then
  say "REFUSED. $failed of $ran case(s) failed."
  exit 1
fi
say "$ran case(s) pass."
