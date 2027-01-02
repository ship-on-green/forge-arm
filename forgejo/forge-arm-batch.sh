#!/usr/bin/env bash
set -uo pipefail

NAME=forge-arm-batch
DEFAULT_FORGE_API=https://forgejo.clarob.uk/api/v1
OWNER=rob
GATE_FILE=.forgejo/workflows/gates.yml
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FORGE_ARM=${FORGE_ARM:-$HERE/forge-arm.sh}
WAIT_MINUTES=${BATCH_WAIT_MINUTES:-40}
POLL_SECONDS=${BATCH_POLL_SECONDS:-30}

say() { echo "$NAME: $*"; }

usage() {
  cat <<EOF
usage: forgejo/forge-arm-batch.sh [forge-arm options] all | <owner/name>...

Runs forgejo/forge-arm.sh on each named repository, one after another, then waits for the checks
of every seed pull request those runs opened or updated, and ends with one report:
  - each repository that forge-arm left armed with nothing to change;
  - each seed pull request, by URL, with its checks passed, FAILED (each red check named, with its
    description and log link), or still running when the wait ran out;
  - each repository that forge-arm refused, with the REFUSED line it printed.
'all' arms every repository under $OWNER/ that is not archived and holds $GATE_FILE on its
default branch: every adopter forge-arm armed before, and continuous-delivery itself.

A failure on one repository does not stop the others. The exit status is 0 only when every
repository armed and every seed pull request's checks passed.

Options --agent-user, --environment-tag, --forge and --create go to each forge-arm run as they are.
--create needs named repositories, not 'all'.
FORGE_ADMIN_TOKEN and PIPELINE_TOKEN_VALUE are the tokens forge-arm reads. 'all' lists the
repositories with the admin token. The wait reads the pull requests with the cd-pipeline token,
which opened them, so a short-lived admin token can expire during the wait without harm.
BATCH_WAIT_MINUTES (default 40) caps the wait for checks; BATCH_POLL_SECONDS (default 30) spaces it.
EOF
}

refuse_usage() {
  say "REFUSED. $1"
  usage >&2
  exit 2
}

forge_api=${FORGE_API:-$DEFAULT_FORGE_API}
pass=()
create=0
targets=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --create)
      create=1
      pass+=("$1")
      shift
      ;;
    --agent-user | --environment-tag | --forge)
      [ "$#" -ge 2 ] || refuse_usage "$1 takes a value."
      [ "$1" != --forge ] || forge_api=$2
      pass+=("$1" "$2")
      shift 2
      ;;
    -*) refuse_usage "'$1' is not an option of this command." ;;
    *)
      targets+=("$1")
      shift
      ;;
  esac
done
forge_api=${forge_api%/}

[ "${#targets[@]}" -gt 0 ] || refuse_usage "no repository was named: name each owner/name, or 'all'."
if [[ " ${targets[*]} " == *" all "* ]]; then
  [ "${#targets[@]}" -eq 1 ] || refuse_usage "'all' arms every armed adopter, so it takes no other repository beside it."
  [ "$create" -eq 0 ] || refuse_usage "--create makes a repository that does not exist, and 'all' finds only ones that do. Name the repository to create."
fi
[ -n "${FORGE_ADMIN_TOKEN:-}" ] || refuse_usage "FORGE_ADMIN_TOKEN is empty."
[ -n "${PIPELINE_TOKEN_VALUE:-}" ] || refuse_usage "PIPELINE_TOKEN_VALUE is empty."
[[ ${FORGE_ADMIN_TOKEN}${PIPELINE_TOKEN_VALUE} != *[$'\n\r']* ]] || refuse_usage "a token holds a line break, so it cannot go into a request header."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

header_config() {
  local t=${1//\\/\\\\}
  echo "header = \"Authorization: token ${t//\"/\\\"}\""
}
admin_auth=$(header_config "$FORGE_ADMIN_TOKEN")
pipeline_auth=$(header_config "$PIPELINE_TOKEN_VALUE")

code=
api() {
  code=$(curl -sS --connect-timeout 10 --max-time 60 -K - -o "$work/response" -w '%{http_code}' \
    "$forge_api/$2" <<<"$1") || code=
}

discover() {
  local page=1 n repo branch
  : >"$work/found"
  while :; do
    api "$admin_auth" "repos/search?limit=50&page=$page"
    if [ "$code" != 200 ]; then
      say "REFUSED. listing the repositories of the admin token returned HTTP ${code:-none}, so 'all' cannot tell which repositories are armed."
      exit 1
    fi
    n=$(jq '.data | length' "$work/response")
    [ "$n" -gt 0 ] || break
    jq -r --arg o "$OWNER/" \
      '.data[] | select((.archived | not) and (.full_name | startswith($o))) | "\(.full_name) \(.default_branch)"' \
      "$work/response" >>"$work/found"
    page=$((page + 1))
  done
  while read -r repo branch; do
    api "$admin_auth" "repos/$repo/contents/$GATE_FILE?ref=$branch"
    case "$code" in
      200) targets+=("$repo") ;;
      404) ;;
      *)
        say "REFUSED. reading $GATE_FILE on $repo returned HTTP ${code:-none}, so 'all' cannot tell whether it is armed."
        exit 1
        ;;
    esac
  done < <(sort -u "$work/found")
  if [ "${#targets[@]}" -eq 0 ]; then
    say "REFUSED. no repository under $OWNER/ holds $GATE_FILE, so 'all' found nothing to arm."
    exit 1
  fi
}

if [ "${targets[*]}" = all ]; then
  targets=()
  discover
  say "'all' found ${#targets[@]} armed adopter(s): ${targets[*]}"
fi

declare -A outcome=() pr_url=() pr_number=() reason=()
for repo in "${targets[@]}"; do
  log=$work/arm-$((${#outcome[@]} + 1)).log
  echo
  say "=== forge-arm $repo ==="
  bash "$FORGE_ARM" "${pass[@]}" "$repo" 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  line=$(sed -n 's/^forge-arm: seed pull request #\([0-9][0-9]*\): \(opened\|already open\) at \([^ ,]*\).*/\1 \3/p' "$log" | tail -n 1)
  if [ "$status" -ne 0 ]; then
    outcome[$repo]=refused
    reason[$repo]=$(grep '^forge-arm: REFUSED\.' "$log" | tail -n 1)
    [ -n "${reason[$repo]}" ] || reason[$repo]="forge-arm exited $status: $(tail -n 1 "$log")"
  elif [ -n "$line" ]; then
    outcome[$repo]=pull
    pr_number[$repo]=${line%% *}
    pr_url[$repo]=${line#* }
  else
    outcome[$repo]=armed
  fi
done

check_pull() {
  local repo=$1 sha state
  api "$pipeline_auth" "repos/$repo/pulls/${pr_number[$repo]}"
  if [ "$code" != 200 ]; then
    reason[$repo]="reading the pull request returned HTTP ${code:-none}"
    return
  fi
  if [ "$(jq -r '.merged' "$work/response")" = true ]; then
    outcome[$repo]=merged
    return
  fi
  if [ "$(jq -r '.state' "$work/response")" = closed ]; then
    outcome[$repo]=closed
    return
  fi
  sha=$(jq -r '.head.sha' "$work/response")
  api "$pipeline_auth" "repos/$repo/commits/$sha/status"
  if [ "$code" != 200 ]; then
    reason[$repo]="reading the checks of $sha returned HTTP ${code:-none}"
    return
  fi
  state=$(jq -r '[.statuses // [] | .[].status] |
    if length == 0 then "none"
    elif any(. == "failure" or . == "error") then "failed"
    elif all(. == "success" or . == "warning") then "passed"
    else "pending" end' "$work/response")
  case "$state" in
    failed)
      outcome[$repo]=failed
      reason[$repo]=$(jq -r '.statuses[] | select(.status == "failure" or .status == "error") |
        "      \(.context): \(.status)\(if (.description // "") != "" then ", \(.description)" else "" end)\(if (.target_url // "") != "" then "\n        \(.target_url)" else "" end)"' "$work/response")
      ;;
    passed) outcome[$repo]=passed ;;
    none) reason[$repo]="no check has reported on $sha" ;;
    *) reason[$repo]=$(jq -r '"still running: " + ([.statuses[] | select(.status != "success" and .status != "warning") | .context] | join(", "))' "$work/response") ;;
  esac
}

pending=()
for repo in "${targets[@]}"; do
  [ "${outcome[$repo]}" != pull ] || pending+=("$repo")
done
if [ "${#pending[@]}" -gt 0 ]; then
  echo
  say "waiting up to $WAIT_MINUTES minute(s) for the checks of ${#pending[@]} seed pull request(s)"
  deadline=$((SECONDS + WAIT_MINUTES * 60))
  while :; do
    left=()
    for repo in "${pending[@]}"; do
      check_pull "$repo"
      [ "${outcome[$repo]}" != pull ] || left+=("$repo")
    done
    pending=("${left[@]}")
    [ "${#pending[@]}" -gt 0 ] && [ "$SECONDS" -lt "$deadline" ] || break
    say "still waiting on: ${pending[*]}"
    sleep "$POLL_SECONDS"
  done
fi

echo
say "REPORT"
red=0
for repo in "${targets[@]}"; do
  case "${outcome[$repo]}" in
    armed) say "  $repo: armed, nothing to change" ;;
    passed) say "  $repo: ${pr_url[$repo]} checks passed" ;;
    merged) say "  $repo: ${pr_url[$repo]} merged" ;;
    closed)
      say "  $repo: ${pr_url[$repo]} CLOSED without merge"
      red=1
      ;;
    failed)
      say "  $repo: ${pr_url[$repo]} checks FAILED:"
      printf '%s\n' "${reason[$repo]}"
      red=1
      ;;
    pull)
      say "  $repo: ${pr_url[$repo]} checks NOT FINISHED after $WAIT_MINUTES minute(s): ${reason[$repo]:-unknown}"
      red=1
      ;;
    refused)
      say "  $repo: ${reason[$repo]}"
      red=1
      ;;
  esac
done
exit "$red"
