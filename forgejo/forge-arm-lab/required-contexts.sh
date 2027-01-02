#!/usr/bin/env bash
# shellcheck disable=SC2154

HISTORICAL_BASE=v1.66.6
LOST_DEPLOY_PIN=v1.67.0
RESTORED_DEPLOY_PIN=v1.69.1
SUPPORTED_BASE=v1.69.5

fetch_required_context_pins() {
  local store=$1 pin ref missing=()
  git init -q --bare "$store"
  for pin in "$HISTORICAL_BASE" "$LOST_DEPLOY_PIN" "$RESTORED_DEPLOY_PIN" "$SUPPORTED_BASE"; do
    ref=refs/tags/$pin
    git -C "$CD_ROOT" show-ref --verify --quiet "$ref" || missing+=("$ref:$ref")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    git -C "$store" fetch -q --no-tags "$(git -C "$CD_ROOT" remote get-url origin)" "${missing[@]}"
  fi
}

put_required_context_pins() {
  local bare=$1 store=$2 pin ref from_checkout=() from_store=()
  for pin in "$HISTORICAL_BASE" "$LOST_DEPLOY_PIN" "$RESTORED_DEPLOY_PIN" "$SUPPORTED_BASE"; do
    ref=refs/tags/$pin
    if git -C "$CD_ROOT" show-ref --verify --quiet "$ref"; then
      from_checkout+=("$ref:$ref")
    else
      from_store+=("$ref:$ref")
    fi
  done
  git -C "$bare" fetch -q --update-shallow --no-tags "$CD_ROOT" "+HEAD:refs/heads/main" "${from_checkout[@]}"
  if [ "${#from_store[@]}" -gt 0 ]; then
    git -C "$bare" fetch -q --update-shallow --no-tags "$store" "${from_store[@]}"
  fi
}

install_pr_callers() {
  local work=$1 ref=$2 file pin workflows=.forgejo/workflows
  pin=$(git -C "$CD_BARE" rev-parse "$ref^{commit}")
  mkdir -p "$work/$workflows"
  rm -f "$work/$workflows/"*.yml
  for file in $(git -C "$CD_BARE" ls-tree --name-only "$ref:$workflows"); do
    git -C "$CD_BARE" show "$ref:$workflows/$file" >"$LAB/caller.yml"
    if yq -e '.on | (has("pull_request") or has("pull_request_target"))' "$LAB/caller.yml" >/dev/null 2>&1; then
      sed -E "s#(uses: $OWNER/$CD_NAME/\.cd/workflows/[^@]+@).*#\1$pin#" "$LAB/caller.yml" >"$work/$workflows/$file"
    fi
  done
  git -C "$work" add -A
  git -C "$work" commit -qm "Pin continuous-delivery to $ref"
}

upgrade_contexts() {
  local name=$1 base=$2 candidate=$3 legacy_context=$4
  local repo=$OWNER/$name work=$LAB/$name bare protection required sha missing observed
  api POST /user/repos "$(jq -cn --arg n "$name" '{name: $n, auto_init: true, default_branch: "main"}')"
  want 201 "creating $repo"
  bare=$WORK/repos/$repo.git
  git clone -q "$bare" "$work"
  git -C "$work" config user.name "$NAME"
  git -C "$work" config user.email "$NAME@lab.invalid"
  install_pr_callers "$work" "$base"
  git -C "$bare" fetch -q "$work" +main:main

  if [ -n "$legacy_context" ]; then
    api POST "/repos/$repo/branch_protections" "$(jq -cn --arg c "$legacy_context" \
      '{rule_name: "main", enable_status_check: true, status_check_contexts: [$c]}')"
    want 201 "seeding the adopter's legacy main protection"
  fi
  git -C "$CD_BARE" show "$base:forgejo/forge-setup.sh" >"$LAB/base-setup.sh"
  if ! bash "$LAB/base-setup.sh" --forge "$API" --token "$OWNER_TOKEN" "$repo" >"$LAB/base-setup.log" 2>&1; then
    cat "$LAB/base-setup.log" >&2
    return 1
  fi
  api GET "/repos/$repo/branch_protections/main"
  want 200 "reading the base pin's main protection"
  protection=$(jq -Sc . "$response")
  required=$(jq -ce 'select(.enable_status_check) | .status_check_contexts | select(length > 0) | sort' "$response")

  install_pr_callers "$work" "$candidate"
  git -C "$bare" fetch -q "$work" +main:main
  git -C "$work" switch -qc probe
  git -C "$work" commit --allow-empty -qm 'Probe the upgraded caller'
  git -C "$bare" fetch -q "$work" probe:probe
  api POST "/repos/$repo/pulls" '{"base":"main","head":"probe","title":"Probe the upgraded caller"}'
  want 201 "opening a PR on $candidate"
  sha=$(jq -er .head.sha "$response")

  observed='[]'
  for _ in $(seq 1 50); do
    api GET "/repos/$repo/commits/$sha/status?limit=50"
    want 200 "reading statuses on the upgraded adopter PR"
    observed=$(jq -ce '[.statuses[]?.context] | unique' "$response")
    missing=$(jq -cn --argjson required "$required" --argjson observed "$observed" '$required - $observed')
    [ "$missing" != '[]' ] || break
    sleep 0.1
  done
  api GET "/repos/$repo/branch_protections/main"
  want 200 "checking the same protection after the upgrade"
  [ "$(jq -Sc . "$response")" = "$protection" ] || {
    say "REFUSED. The protection changed during $base → $candidate." >&2
    return 1
  }
  say "$base → $candidate: protection requires $required" >&2
  if [ "$missing" != '[]' ]; then
    say "$base → $candidate: Forgejo did not post $missing" >&2
  fi
  printf '%s\n' "$missing"
}

test_required_contexts() {
  local deploy='merge-request / ci:deploy (pull_request)' missing
  missing=$(upgrade_contexts lost-deploy "$HISTORICAL_BASE" "$LOST_DEPLOY_PIN" "$deploy")
  [ "$missing" = "$(jq -cn --arg deploy "$deploy" '[$deploy]')" ] || {
    say "REFUSED. Expected #1527 to lose only '$deploy'; missing: $missing."
    return 1
  }
  say "#1527 reproduced: missing $deploy"
  missing=$(upgrade_contexts restored-deploy "$HISTORICAL_BASE" "$RESTORED_DEPLOY_PIN" "$deploy")
  [ "$missing" = '[]' ] || {
    say "REFUSED. The compatible upgrade lost required contexts: $missing."
    return 1
  }
  say "$RESTORED_DEPLOY_PIN keeps every required context, including $deploy"
  missing=$(upgrade_contexts candidate "$SUPPORTED_BASE" "$LAB_TAG" '')
  [ "$missing" = '[]' ] || {
    say "REFUSED. The release candidate lost required contexts: $missing."
    say "For an intentional break, document which old contexts to retire and run forge-setup (or apply the documented protection migration) on adopters before expecting the new caller to satisfy protection. Use a staged release that still emits the old contexts to land that migration first."
    return 1
  }
  say "The release candidate posts every context required by $SUPPORTED_BASE."
}
