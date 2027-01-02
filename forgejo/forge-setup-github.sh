#!/usr/bin/env bash
set -euo pipefail

NAME=forge-setup-github
# The id of the GitHub Actions app, from `gh api /apps/github-actions`. A check with the same name
# from another app does not count.
ACTIONS_APP_ID=15368
# The id GitHub gives the built-in admin role.
ADMIN_ROLE_ID=5
# The jobs of merge-request.yml and gates.yml. Generated GitHub workflows name a check after its job.
REQUIRED_CHECKS='["ci:acceptance", "cd-gates"]'
# The one action in the generated workflows that GitHub does not own.
ALLOWED_ACTIONS='["cachix/install-nix-action@*"]'

say() { echo "$NAME: $*"; }

usage() {
  cat <<USAGE
usage: forgejo/forge-setup-github.sh --app-id <id> <owner/name>

Sets the pipeline's settings on the GitHub repository <owner/name>, reads each
one back, and goes red when the readback differs:

  merge style       squash only
  rulesets          main, releasable, v* and stable. The pipeline's GitHub App
                    is the only bypass actor
  checks on main    ci:acceptance and cd-gates, from the GitHub Actions app, on
                    an up-to-date branch
  review dismissal  the ruleset names the admin role only. Not tested: that an
                    admin can dismiss, and whether the App's bypass lets it
  Actions           GitHub's own actions and cachix/install-nix-action, a
                    read-only default token, no pull request approval by
                    Actions, and approval for each outside contributor's fork run

An admin of the repository runs this by hand, as the login that gh holds. No
pipeline job runs it. The repository must belong to an organisation. Run it
after merge-request.yml and gates.yml are on main: a required check that never
reports blocks every pull request. The repository's cd-pipeline release must also
let a pipeline job act as the App (rob/continuous-delivery#1738). Without that,
nothing can move the refs that the run locks.

After a run only the pipeline's App can move main. GitHub's merge button is
refused for everyone, an admin included. To merge a pull request, put the
merge-when-green label on it. This script does not create that label, so create
it once:

  gh label create merge-when-green --repo <owner/name>

  --app-id <id>  the numeric id of the pipeline's GitHub App, which must be
                 installed on the repository.
  -h, --help     print this usage and exit.
USAGE
}

refuse_usage() {
  say "REFUSED. $1"
  usage >&2
  exit 2
}

app_id=
repo=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --app-id)
      [ "$#" -ge 2 ] || refuse_usage "$1 takes a value."
      app_id=$2
      shift 2
      ;;
    -*) refuse_usage "'$1' is not an option of this command." ;;
    *)
      [ -z "$repo" ] || refuse_usage "this run sets up one repository."
      repo=$1
      shift
      ;;
  esac
done
[[ $app_id =~ ^[0-9]+$ ]] || refuse_usage "--app-id needs the numeric id of the pipeline's GitHub App."
[[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || refuse_usage "'$repo' is not an owner/name."

if ! found=$(gh api "repos/$repo"); then
  say "REFUSED. gh could not read $repo, for the reason above. Nothing was written."
  exit 1
fi
if ! jq -e '.owner.type == "Organization"' >/dev/null <<<"$found"; then
  say "REFUSED. $repo belongs to a person, not an organisation. Move it to an organisation first. Nothing was written."
  exit 1
fi
if ! jq -e '.permissions.admin == true' >/dev/null <<<"$found"; then
  say "REFUSED. The login that gh holds is not an admin of $repo. Nothing was written."
  exit 1
fi

# True when $1 holds every value of $2. GitHub adds fields and defaults of its own, so a field that
# only $1 has is not a difference. A list must match in full, in any order.
holds() {
  jq -en --argjson got "$1" --argjson want "$2" '
    def ordered: walk(if type == "array" then sort_by((.type? // .context?) // .) else . end);
    def like($want):
      if type == "object" and ($want | type) == "object" then
        . as $got | $want | with_entries(.key as $key | .value |= (. as $value | $got[$key] | like($value)))
      elif type == "array" and ($want | type) == "array" and length == ($want | length) then
        . as $got | [range(length) as $i | $got[$i] | like($want[$i])]
      else . end;
    ($want | ordered) as $want | $got | ordered | like($want) == $want' >/dev/null
}

not_held=0
# check <setting> <path> <wanted>
check() {
  local got
  if got=$(gh api "$2") && holds "$got" "$3"; then
    say "$1: held"
  else
    say "REFUSED. $1: GitHub does not hold the value this run wrote."
    not_held=$((not_held + 1))
  fi
}

# put <setting> <method> <path> <wanted>
put() {
  # A write that fails shows in the readback, and the other settings still get their turn.
  gh api --method "$2" "$3" --input - <<<"$4" >/dev/null || true
  check "$1" "$3" "$4"
}

# ruleset <branch|tag> <ref name> <rules>
ruleset() {
  local name="cd-pipeline $2" refs=refs/heads id wanted
  [ "$1" = branch ] || refs=refs/tags
  wanted=$(jq -n --arg name "$name" --arg target "$1" --arg ref "$refs/$2" --argjson app "$app_id" --argjson rules "$3" '{
    name: $name, target: $target, enforcement: "active",
    bypass_actors: [{actor_id: $app, actor_type: "Integration", bypass_mode: "always"}],
    conditions: {ref_name: {include: [$ref], exclude: []}},
    rules: $rules}')
  if ! id=$(gh api --paginate "repos/$repo/rulesets?includes_parents=false" |
    jq -r --arg name "$name" '.[] | select(.name == $name).id'); then
    say "REFUSED. ruleset $name: this run could not list the rulesets, so it did not write this one."
    not_held=$((not_held + 1))
    return 0
  fi
  if [ -n "$id" ]; then
    put "ruleset $name" PUT "repos/$repo/rulesets/$id" "$wanted"
  else
    id=$(gh api --method POST "repos/$repo/rulesets" --input - <<<"$wanted" | jq -r .id) || true
    check "ruleset $name" "repos/$repo/rulesets/$id" "$wanted"
  fi
}

put "merge style" PATCH "repos/$repo" \
  '{"allow_squash_merge": true, "allow_merge_commit": false, "allow_rebase_merge": false}'

# GitHub counts a skipped required check as passed, so the checks alone do not hold a merge back. The
# update rule does: only the App can move main.
ruleset branch main "$(jq -n --argjson checks "$REQUIRED_CHECKS" --argjson actions "$ACTIONS_APP_ID" --argjson admin "$ADMIN_ROLE_ID" '[
  {type: "update"},
  {type: "deletion"},
  {type: "non_fast_forward"},
  {type: "pull_request", parameters: {
    required_approving_review_count: 0,
    dismiss_stale_reviews_on_push: false,
    require_code_owner_review: false,
    require_last_push_approval: false,
    required_review_thread_resolution: false,
    dismissal_restriction: {enabled: true, allowed_actors: [{id: $admin, type: "RepositoryRole"}]}}},
  {type: "required_status_checks", parameters: {
    strict_required_status_checks_policy: true,
    required_status_checks: ($checks | map({context: ., integration_id: $actions}))}}]')"
PIPELINE_ONLY='[{"type": "creation"}, {"type": "update"}, {"type": "deletion"}]'
ruleset branch releasable "$PIPELINE_ONLY"
ruleset tag 'v*' "$PIPELINE_ONLY"
ruleset tag stable "$PIPELINE_ONLY"

actions=repos/$repo/actions/permissions
put "allowed actions policy" PUT "$actions" '{"enabled": true, "allowed_actions": "selected"}'
put "allowed actions list" PUT "$actions/selected-actions" \
  "$(jq -n --argjson patterns "$ALLOWED_ACTIONS" '{github_owned_allowed: true, verified_allowed: false, patterns_allowed: $patterns}')"
put "default token" PUT "$actions/workflow" \
  '{"default_workflow_permissions": "read", "can_approve_pull_request_reviews": false}'
put "fork run approval" PUT "$actions/fork-pr-contributor-approval" '{"approval_policy": "all_external_contributors"}'

if [ "$not_held" -ne 0 ]; then
  say "$repo does not hold $not_held setting(s), named above."
  exit 1
fi
say "$repo holds every setting this run wrote."
