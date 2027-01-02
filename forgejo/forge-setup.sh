#!/usr/bin/env bash
set -euo pipefail

NAME=forge-setup
DEFAULT_FORGE_API=https://forgejo.clarob.uk/api/v1
PIPELINE_USER=cd-pipeline
RENOVATE_USER=cd-renovate
ACCEPTANCE_GATE_CONTEXT='merge-request / ci:acceptance (pull_request)'
COMMIT_GATE_CONTEXT='merge-request / ci:commit (pull_request)'
MERGE_QUEUE_FILE=.forgejo/workflows/update.yml
RETIRED_DEPLOY_CONTEXT='merge-request / ci:deploy (pull_request)'
UNREQUIRED_REVIEW_GATE_CONTEXTS='["acknowledgement-gate / acknowledgement-gate (pull_request_target)","acknowledgement-gate / cd-acknowledgement-gate (pull_request_target)"]'
GATES_CONTEXT='gates / cd-gates (pull_request_target)'
GATES_FILE=.forgejo/workflows/gates.yml
RETIRED_GATES='[
  {"file": ".forgejo/workflows/freeze-gate.yml", "context": "freeze-gate / cd-freeze-gate (pull_request_target)"},
  {"file": ".forgejo/workflows/merge-train-gate.yml", "context": "merge-train-gate / cd-merge-train-gate (pull_request_target)"},
  {"file": ".forgejo/workflows/merge-request-title.yml", "context": "merge-request-title / ci:commit:merge-request-title (pull_request)"}
]'
RETIRED_GATE_CONTEXTS=$(jq -c 'map(.context)' <<<"$RETIRED_GATES")
PROTECTED_BRANCH=main
RELEASE_TAG_PATTERN='v*'
PIPELINE_LABELS='[
  {"name":"needs-rebase","color":"#e4a400","description":"The merge queue cannot squash this merge request onto main. Rebase it, then remove this label."},
  {"name":"in-merge-train","color":"#0075ca","description":"The merge queue pushed the squash of this merge request onto main, and its CI runs. Do not push."},
  {"name":"merge-train-failed","color":"#d73a4a","description":"The squash of this merge request onto main failed CI. Fix it, then remove this label."},
  {"name":"alternate-runner","color":"#5319e7","description":"When this merge request lands, main runs the job devenv.nix names under cd-pipeline.forge.runners.main.alternate once on that runner. A repository admin approves by dismissing the alternate-runner stop."}
]'

say() { echo "$NAME: $*"; }

usage() {
  cat <<EOF
usage: forgejo/forge-setup.sh [--token <token>] [--agent-user <login>] [--environment-tag <tag>]... [--forge <url>] <owner/name>

Applies the adoption contract's forge lines to the adopter <owner/name>:
fast-forward-only merges, the merge queue's labels (needs-rebase,
in-merge-train and merge-train-failed) and the alternate-runner label,
branch protection on main and on releasable, tag protection on v* and on each environment tag, and
$PIPELINE_USER and $RENOVATE_USER, the user Renovate runs as, as write collaborators. With --agent-user it also makes that non-admin bot a write
collaborator. It reports each setting as created, updated, unchanged, or left
as it is (beyond the contract, or looser than it), and goes red when the forge
does not hold a setting it wrote.

Branch protection on main requires only the checks that can pass there.
merge-request / ci:acceptance refuses on every pull request run: only the
merge queue's squash gets the full pipeline. So it is required only when
$MERGE_QUEUE_FILE, the merge queue's caller, is on main. Until then
merge-request / ci:commit, which passes on a pull request run, is required in
its place, so the seed pull request that adds the queue can merge. Run this
command again after the seed pull request lands: it requires ci:acceptance
and drops the ci:commit requirement.

The gate job, cd-gates, runs the title, freeze, merge-train and
acknowledgement gates from main, so it is required only when $GATES_FILE
is on main, and a requirement already there is dropped while the file is
absent. Run this command again after the file reaches main. It runs on every
edit of a pull request, so a retitle re-judges it with no push. Once
$GATES_FILE is on main, the contexts of the three gate workflows cd-gates
replaced are dropped. Until then each stays required while its file is on main.
'$RETIRED_DEPLOY_CONTEXT' is dropped too: acceptance refuses
when deploy failed in every release from v1.66, so a separate deploy
requirement adds nothing, and v2 stops posting it. Run this before the v2 pin.

  --token <token>          a token of an owner or an admin collaborator of the
                           adopter, with the write:repository and write:issue
                           scopes (the labels are in the issue scope). Without
                           it, FORGE_ADMIN_TOKEN supplies the token.
  --agent-user <login>     the non-admin bot the agents act as. It becomes a
                           write collaborator, and drops to write if it holds
                           admin. Without it, AGENT_USER supplies the login;
                           with neither, no bot is set up. It refuses
                           $PIPELINE_USER and the repository owner. This run
                           never creates the user or its token.
  --environment-tag <tag>  an environment tag to protect. Repeat it, or give
                           several tags separated by commas.
  --forge <url>            the forge API. Without it, FORGE_API supplies it,
                           else $DEFAULT_FORGE_API.
  -h, --help               print this usage and exit.
EOF
}

refuse_usage() {
  say "REFUSED. $1"
  usage >&2
  exit 2
}

need_value() {
  [ "$2" -ge 2 ] || refuse_usage "$1 takes a value."
}

token=${FORGE_ADMIN_TOKEN:-}
forge_api=${FORGE_API:-$DEFAULT_FORGE_API}
agent_user=${AGENT_USER:-}
given_tags=()
adopters=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --token)
      need_value "$1" "$#"
      token=$2
      shift 2
      ;;
    --agent-user)
      need_value "$1" "$#"
      agent_user=$2
      shift 2
      ;;
    --environment-tag)
      need_value "$1" "$#"
      mapfile -t -d , split < <(printf '%s' "$2")
      given_tags+=("${split[@]}")
      shift 2
      ;;
    --forge)
      need_value "$1" "$#"
      forge_api=$2
      shift 2
      ;;
    --)
      shift
      adopters+=("$@")
      break
      ;;
    -*) refuse_usage "'$1' is not an option of this command." ;;
    *)
      adopters+=("$1")
      shift
      ;;
  esac
done

[ "${#adopters[@]}" -gt 0 ] || refuse_usage "no adopter was named, so this run cannot tell which repository to set up."
[ "${#adopters[@]}" -eq 1 ] || refuse_usage "${#adopters[@]} adopters were named, and this run sets up one."
ADOPTER=${adopters[0]}
[ -n "$token" ] || refuse_usage "the token is empty: pass --token or set FORGE_ADMIN_TOKEN, so an identity can read and write the settings of $ADOPTER."
[[ $token != *[$'\n\r']* ]] || refuse_usage "the token holds a line break, so it cannot go into a request header."
forge_api=${forge_api%/}

if ! [[ $ADOPTER =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
  say "REFUSED. '$ADOPTER' is not an owner/name, so this run cannot tell which repository to set up."
  exit 1
fi

if [ -n "$agent_user" ]; then
  [[ $agent_user =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] ||
    refuse_usage "'$agent_user' is not a login, so this run cannot make it a collaborator."
  [ "${agent_user,,}" != "$PIPELINE_USER" ] ||
    refuse_usage "the agent user is $PIPELINE_USER, the gate reviewer: agents would hold the identity that acknowledges their own work."
  owner=${ADOPTER%%/*}
  [ "${agent_user,,}" != "${owner,,}" ] ||
    refuse_usage "the agent user is $agent_user, the owner of $ADOPTER: an owner cannot be held to write, and could dismiss the gate."
fi

environment_tags=()
for tag in "${given_tags[@]}"; do
  [[ $tag != *[[:space:]]* ]] ||
    refuse_usage "environment tag '$tag' holds whitespace: give several tags separated by commas, or repeat --environment-tag."
  if ! [[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*$ ]] || ! git check-ref-format "refs/tags/$tag"; then
    refuse_usage "'$tag' is not a tag name, so this run cannot protect it as an environment tag."
  fi
  for seen in "${environment_tags[@]}"; do
    [ "$seen" != "$tag" ] || refuse_usage "environment tag '$tag' was given twice."
  done
  environment_tags+=("$tag")
done

REPO_API=$forge_api/repos/$ADOPTER

response=$(mktemp)
trap 'rm -f "$response"' EXIT

auth_config=${token//\\/\\\\}
auth_config="header = \"Authorization: token ${auth_config//\"/\\\"}\""

code=
api() {
  local method=$1 path=$2 data=${3:-}
  local args=(-sS --connect-timeout 10 --max-time 60 -K - -o "$response" -w '%{http_code}' -X "$method")
  if [ -n "$data" ]; then
    args+=(-H "Content-Type: application/json" --data "$data")
  fi
  if ! code=$(curl "${args[@]}" "$REPO_API$path" <<<"$auth_config"); then
    say "REFUSED. $method $REPO_API$path failed before any HTTP status arrived."
    exit 1
  fi
}

refuse_code() {
  say "REFUSED. $1 returned HTTP $code."
  if [ "$code" = 403 ]; then
    say "the token (--token or FORGE_ADMIN_TOKEN) must be a token of an owner or an admin collaborator of $ADOPTER, with the write:repository and write:issue scopes."
  fi
  head -c 400 "$response"
  echo
  exit 1
}

want_code() {
  local wanted=$1 what=$2
  [ "$code" = "$wanted" ] || refuse_code "$what"
}

PLAN_JQ='
($current // {}) as $o
| [ $spec[] as $s
    | ($o[$s.field]) as $v
    | if $s | has("want") then
        if $current == null then {field: $s.field, act: "created", new: $s.want}
        elif $v == $s.want then {field: $s.field, act: "unchanged", old: $v}
        else {field: $s.field, act: "updated", old: $v, new: $s.want} end
      elif $s | has("includes") then
        ($v // []) as $l
        | ($s.drops // []) as $drops
        | ($s.includes - $l) as $missing
        | [$l[] | select(IN($drops[]))] as $stale
        | ($l - $s.includes - $drops) as $extra
        | (if $current == null then {field: $s.field, act: "created", new: $s.includes}
           elif ($missing | length) == 0 and ($stale | length) == 0 then {field: $s.field, act: "unchanged", old: $l}
           else {field: $s.field, act: "updated", old: $l, new: (($l - $drops) + $missing)} end),
          (if ($extra | length) > 0 then {field: $s.field, act: (if $s.looser then "looser" else "kept" end), extra: $extra}
           else empty end)
      elif $v == $s.beyond then {field: $s.field, act: "kept", old: $v}
      else empty end ]
'

PATCH_JQ='map(select(.act == "created" or .act == "updated") | {(.field): .new}) | add // {}'

PUSH_JQ='
if has("enable_push_whitelist") or has("push_whitelist_usernames") or has("push_whitelist_teams") then
  ([$spec[] | select(.field == "enable_push" or .field == "enable_push_whitelist") | {(.field): .want}] | add) + .
else . end
'

HELD_JQ='
($held // {}) as $o
| $spec[] as $s
| ($o[$s.field]) as $v
| if $s | has("want") then
    if $v == $s.want then empty else "\($s.field)\t\($s.want | tojson)\t\($v | tojson)" end
  elif $s | has("includes") then
    ($v // []) as $l
    | ($s.drops // []) as $drops
    | if (($s.includes - $l) | length) > 0 then "\($s.field)\t\($s.includes | tojson)\t\($v | tojson)"
      elif ([$l[] | select(IN($drops[]))] | length) > 0 then "\($s.field)\twithout \($drops | tojson)\t\($v | tojson)"
      else empty end
  else empty end
'

unchanged=0
created=0
updated=0
kept=0
looser=0
not_held=()

report_plan() {
  local label=$1 plan=$2 field act old new extra
  while IFS=$'\t' read -r field act old new extra; do
    case "$act" in
      unchanged)
        say "$label: $field: unchanged ($old)"
        unchanged=$((unchanged + 1))
        ;;
      created)
        say "$label: $field: created ($new)"
        created=$((created + 1))
        ;;
      updated)
        say "$label: $field: updated from $old to $new"
        updated=$((updated + 1))
        ;;
      kept)
        if [ "$extra" != null ]; then
          say "$label: $field: left as it is, beyond the contract: also holds $extra"
        else
          say "$label: $field: left as it is, beyond the contract: holds $old"
        fi
        kept=$((kept + 1))
        ;;
      looser)
        say "$label: $field: left as it is, looser than the contract: also holds $extra"
        looser=$((looser + 1))
        ;;
    esac
  done < <(jq -r '.[] | [.field, .act, (.old | tojson), (.new | tojson), (.extra | tojson)] | @tsv' <<<"$plan")
}

check_held() {
  local label=$1 spec=$2 held=$3 field wanted got
  while IFS=$'\t' read -r field wanted got; do
    [ "$got" != null ] || got="no value"
    say "$label: $field: REFUSED. The forge accepted the write and holds $got afterwards, not $wanted."
    not_held+=("$label: $field")
  done < <(jq -rn --argjson spec "$spec" --argjson held "$held" "$HELD_JQ")
}

plan_for() { jq -cn --argjson current "$1" --argjson spec "$2" "$PLAN_JQ"; }
patch_of() { jq -c "$PATCH_JQ" <<<"$1"; }

adopter_exists() {
  api GET ""
  case "$code" in
    200) ;;
    404)
      say "REFUSED. $forge_api holds no repository $ADOPTER that the token can see, so this run writes nothing."
      exit 1
      ;;
    *) refuse_code "reading $ADOPTER" ;;
  esac
}

collaborator() {
  local user=$1 label="collaborator $1" path=/collaborators/$1 current=null plan
  local spec='[{"field":"permission","want":"write"}]'
  api GET "$path"
  case "$code" in
    204)
      api GET "$path/permission"
      want_code 200 "reading the permission of $user on $ADOPTER"
      current=$(jq -c '{permission}' "$response")
      ;;
    404) ;;
    *) refuse_code "asking whether $user is a collaborator on $ADOPTER" ;;
  esac
  plan=$(plan_for "$current" "$spec")
  report_plan "$label" "$plan"
  [ "$(patch_of "$plan")" != "{}" ] || return 0
  api PUT "$path" '{"permission":"write"}'
  want_code 204 "making $user a write collaborator on $ADOPTER"
  api GET "$path/permission"
  if [ "$code" = 200 ]; then
    check_held "$label" "$spec" "$(cat "$response")"
  else
    say "$label: permission: REFUSED. The forge accepted the write, and reading it back returned HTTP $code."
    not_held+=("$label: permission")
  fi
}

repository() {
  local label="repository $ADOPTER" spec plan patch
  spec=$(jq -cn '[
    {field: "default_merge_style", want: "fast-forward-only"},
    {field: "allow_fast_forward_only_merge", want: true},
    {field: "allow_squash_merge", want: false},
    {field: "allow_merge_commits", want: false},
    {field: "allow_rebase", want: false},
    {field: "allow_rebase_explicit", want: false}
  ]')
  api GET ""
  want_code 200 "reading $ADOPTER"
  plan=$(plan_for "$(cat "$response")" "$spec")
  report_plan "$label" "$plan"
  patch=$(patch_of "$plan")
  [ "$patch" != "{}" ] || return 0
  api PATCH "" "$patch"
  want_code 200 "writing the merge styles of $ADOPTER"
  api GET ""
  want_code 200 "reading $ADOPTER back"
  check_held "$label" "$spec" "$(cat "$response")"
}

label_list=
read_labels() {
  local page=1 batch
  label_list='[]'
  while :; do
    api GET "/labels?limit=50&page=$page"
    want_code 200 "$1"
    batch=$(cat "$response")
    label_list=$(jq -c --argjson b "$batch" '. + [$b[].name]' <<<"$label_list")
    [ "$(jq length <<<"$batch")" -ge 50 ] || break
    page=$((page + 1))
  done
}

holds_label() {
  jq -e --arg n "$1" 'index($n) != null' <<<"$label_list" >/dev/null
}

pipeline_labels() {
  local name color description label
  read_labels "reading the labels of $ADOPTER"
  while IFS=$'\t' read -r name color description; do
    label="label $name"
    if holds_label "$name"; then
      say "$label: unchanged"
      unchanged=$((unchanged + 1))
      continue
    fi
    say "$label: created"
    created=$((created + 1))
    api POST /labels "$(jq -cn --arg n "$name" --arg c "$color" --arg d "$description" '{name: $n, color: $c, description: $d}')"
    want_code 201 "creating the label $name on $ADOPTER"
    read_labels "reading the labels of $ADOPTER back"
    if ! holds_label "$name"; then
      say "$label: REFUSED. The forge accepted the label, and reading the labels back does not hold it."
      not_held+=("$label")
    fi
  done < <(jq -r '.[] | [.name, .color, .description] | @tsv' <<<"$PIPELINE_LABELS")
}

branch_protection() {
  local branch=$1 spec=$2 label="branch protection $1" current plan patch held
  api GET "/branch_protections/$branch"
  case "$code" in
    200) current=$(cat "$response") ;;
    404) current=null ;;
    *) refuse_code "reading the branch protection on $branch" ;;
  esac
  plan=$(plan_for "$current" "$spec")
  report_plan "$label" "$plan"
  patch=$(patch_of "$plan")
  [ "$patch" != "{}" ] || return 0
  if [ "$current" = null ]; then
    api POST /branch_protections "$(jq -c --arg b "$branch" '{rule_name: $b} + .' <<<"$patch")"
    want_code 201 "creating the branch protection on $branch"
  else
    api PATCH "/branch_protections/$branch" "$(jq -c --argjson spec "$spec" "$PUSH_JQ" <<<"$patch")"
    want_code 200 "updating the branch protection on $branch"
  fi
  api GET "/branch_protections/$branch"
  case "$code" in
    200) held=$(cat "$response") ;;
    404) held=null ;;
    *) refuse_code "reading the branch protection on $branch back" ;;
  esac
  check_held "$label" "$spec" "$held"
}

rule=
tag_rule() {
  local pattern=$1
  api GET /tag_protections
  want_code 200 "listing the tag protections of $ADOPTER"
  rule=$(jq -c --arg p "$pattern" '[.[] | select(.name_pattern == $p)][0]' "$response")
}

tag_protection() {
  local pattern=$1 label="tag protection $1" spec current plan patch
  spec=$(jq -cn --arg u "$PIPELINE_USER" '[
    {field: "whitelist_usernames", includes: [$u], looser: true},
    {field: "whitelist_teams", includes: [], looser: true}
  ]')
  tag_rule "$pattern"
  current=$rule
  plan=$(plan_for "$current" "$spec")
  report_plan "$label" "$plan"
  patch=$(patch_of "$plan")
  [ "$patch" != "{}" ] || return 0
  if [ "$current" = null ]; then
    api POST /tag_protections "$(jq -c --arg p "$pattern" '{name_pattern: $p} + .' <<<"$patch")"
    want_code 201 "creating the tag protection on $pattern"
  else
    api PATCH "/tag_protections/$(jq -r .id <<<"$current")" "$patch"
    want_code 200 "updating the tag protection on $pattern"
  fi
  tag_rule "$pattern"
  check_held "$label" "$spec" "$rule"
}

say "applying the adoption contract's forge lines to $ADOPTER through $forge_api"

adopter_exists

pipeline_labels

collaborator "$PIPELINE_USER"
collaborator "$RENOVATE_USER"
if [ -n "$agent_user" ]; then
  collaborator "$agent_user"
fi

repository

file_on_protected_branch() {
  api GET "/contents/$1?ref=$PROTECTED_BRANCH"
  case "$code" in
    200) return 0 ;;
    404) return 1 ;;
    *) refuse_code "reading $1 on $PROTECTED_BRANCH of $ADOPTER" ;;
  esac
}

gate_contexts='{"includes": [], "drops": []}'
require_when_on_main() {
  local file=$1 context=$2 seeded=$3 key=drops
  if file_on_protected_branch "$file"; then
    key=includes
    say "$file is on $PROTECTED_BRANCH, so $PROTECTED_BRANCH requires '$context'"
  else
    say "NOTE: $file is not on $PROTECTED_BRANCH, so '$context' cannot report there and $PROTECTED_BRANCH does not require it (a requirement already there is dropped). This run does not bootstrap the file: $seeded, then run this command again and it adds the requirement."
  fi
  gate_contexts=$(jq -c --arg k "$key" --arg c "$context" '.[$k] += [$c]' <<<"$gate_contexts")
}

require_when_on_main "$GATES_FILE" "$GATES_CONTEXT" "land the gates.yml caller that cd-forge-workflows write writes on $PROTECTED_BRANCH, or merge the seed pull request"
if file_on_protected_branch "$GATES_FILE"; then
  gate_contexts=$(jq -c --argjson r "$RETIRED_GATE_CONTEXTS" '.drops += $r' <<<"$gate_contexts")
else
  while IFS=$'\t' read -r file context; do
    require_when_on_main "$file" "$context" "land the $(basename "$file") caller that cd-forge-workflows write writes on $PROTECTED_BRANCH"
  done < <(jq -r '.[] | [.file, .context] | @tsv' <<<"$RETIRED_GATES")
fi

if file_on_protected_branch "$MERGE_QUEUE_FILE"; then
  merge_request_context=$ACCEPTANCE_GATE_CONTEXT
  bootstrap_context=$COMMIT_GATE_CONTEXT
  say "$MERGE_QUEUE_FILE is on $PROTECTED_BRANCH, so $PROTECTED_BRANCH requires '$ACCEPTANCE_GATE_CONTEXT' (a '$COMMIT_GATE_CONTEXT' requirement there is dropped)"
else
  merge_request_context=$COMMIT_GATE_CONTEXT
  bootstrap_context=$ACCEPTANCE_GATE_CONTEXT
  say "NOTE: $MERGE_QUEUE_FILE is not on $PROTECTED_BRANCH, so $PROTECTED_BRANCH has no merge queue and '$ACCEPTANCE_GATE_CONTEXT' refuses on every pull request run. Until the file is there $PROTECTED_BRANCH requires '$COMMIT_GATE_CONTEXT' in its place (a '$ACCEPTANCE_GATE_CONTEXT' requirement already there is dropped). Land the seed pull request, then run this command again and it requires '$ACCEPTANCE_GATE_CONTEXT'."
fi

branch_protection main "$(jq -cn --argjson f "$gate_contexts" --argjson k "$UNREQUIRED_REVIEW_GATE_CONTEXTS" --arg a "$merge_request_context" --arg b "$bootstrap_context" --arg d "$RETIRED_DEPLOY_CONTEXT" --arg u "$PIPELINE_USER" '[
  {field: "enable_push", want: true},
  {field: "enable_push_whitelist", want: true},
  {field: "push_whitelist_usernames", includes: [$u], looser: true},
  {field: "push_whitelist_teams", includes: [], looser: true},
  {field: "block_on_outdated_branch", want: true},
  {field: "enable_status_check", want: true},
  {field: "status_check_contexts", includes: ($f.includes + [$a]), drops: ($f.drops + $k + [$d, $b])},
  {field: "block_on_rejected_reviews", want: true},
  {field: "apply_to_admins", beyond: true}
]')"

branch_protection releasable "$(jq -cn --arg u "$PIPELINE_USER" '[
  {field: "enable_push", want: true},
  {field: "enable_push_whitelist", want: true},
  {field: "push_whitelist_usernames", includes: [$u], looser: true},
  {field: "push_whitelist_teams", includes: [], looser: true},
  {field: "apply_to_admins", beyond: true}
]')"

tag_protection "$RELEASE_TAG_PATTERN"
if [ "${#environment_tags[@]}" -eq 0 ]; then
  say "no environment tag was given, so no environment tag is protected (contract line 10)"
fi
for tag in "${environment_tags[@]}"; do
  tag_protection "$tag"
done

echo
say "$unchanged setting(s) unchanged, $created created, $updated updated, $kept left as they are beyond the contract, $looser left as they are looser than the contract"
if [ "${#not_held[@]}" -ne 0 ]; then
  say "REFUSED. The forge does not hold ${#not_held[@]} setting(s) this run wrote:"
  for setting in "${not_held[@]}"; do
    say "  - $setting"
  done
  exit 1
fi
say "the forge holds every setting this run wrote"
