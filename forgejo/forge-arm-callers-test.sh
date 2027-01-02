#!/usr/bin/env bash
# inputs: forgejo/forge-arm-test-setup.sh forgejo/forge-arm.sh nix/forge-callers.nix .cd/workflows
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1
# shellcheck source=forgejo/forge-arm-test-setup.sh
. forgejo/forge-arm-test-setup.sh

stale_caller() {
  cat <<EOF
name: merge-request
on:
  pull_request:
    types: [opened, synchronize, reopened]
jobs:
  cd-pipeline:
    uses: rob/continuous-delivery/$CALLEE@$1
    with:
      acceptance-budget: "1200"
      gate-reviewer: a-reviewer
EOF
}

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes-except "$(printf '%s\n' 'POST /repos/rob/target/branches' "PUT /repos/rob/target/contents/$MERGE_REQUEST" 'POST /repos/rob/target/pulls')" &&
  expect says "file $MERGE_REQUEST: repinned from $REV2 to $REV, the rev devenv.lock holds" &&
  expect called "GET /repos/rob/continuous-delivery/contents/$CALLEE?ref=$REV" &&
  expect file-holds "$MERGE_REQUEST=uses: rob/continuous-delivery/$CALLEE@$REV" &&
  expect file-lacks "$MERGE_REQUEST=$REV2" &&
  expect file-holds "$MERGE_REQUEST=acceptance-budget: \"1200\"" &&
  expect file-holds "$MERGE_REQUEST=gate-reviewer: a-reviewer" &&
  expect pull-holds "$MERGE_REQUEST" &&
  expect pull-holds 'The merge-request caller names the rev devenv.lock holds.' &&
  expect main-unwritten &&
  expect devenv-not-run &&
  expect setup-ran "rob/target"
report "a caller that names a stale rev is repinned to the rev devenv.lock holds, and every other line of it stays"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV")"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $MERGE_REQUEST: left as it is" &&
  expect silent "repinned" &&
  expect says "rob/target is armed"
report "a caller already at the rev devenv.lock holds is left as it is"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller v1.9.0)"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $MERGE_REQUEST: left as it is" &&
  expect silent "repinned"
report "a caller that names a tag or a branch is left as it is, because that ref is the adopter's choice"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2" | sed 's|rob/continuous-delivery|other/fork|')"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $MERGE_REQUEST: left as it is" &&
  expect silent "repinned"
report "a caller of another repository's workflow is left as it is"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"
rm -f "$FORGE/files/devenv.lock"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $MERGE_REQUEST: left as it is (it names $REV2, and devenv.lock on main holds no 40-hex cd-pipeline rev to move it to)" &&
  expect says "rob/target is armed"
report "a stale caller with no lock to repin it to is left as it is, and the run does not refuse"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"
store devenv.lock '{"nodes":{"cd-pipeline":{"locked":{"rev":"v1.9.0"}}}}'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "holds no 40-hex cd-pipeline rev to move it to"
report "a stale caller whose lock holds no 40-hex rev is left as it is"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"
touch "$FORGE/no-callee"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $MERGE_REQUEST: left as it is (it names $REV2, and cd-pipeline at $REV holds no $CALLEE (HTTP 404))"
report "a stale caller is not moved to a rev with no reusable workflow"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2" | sed "s|uses: \(.*\)|uses: \"\1\"|")"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file $MERGE_REQUEST: repinned from $REV2 to $REV" &&
  expect file-holds "$MERGE_REQUEST=uses: \"rob/continuous-delivery/$CALLEE@$REV\"" &&
  expect file-lacks "$MERGE_REQUEST=$REV2"
report "a caller whose uses: value is in double quotes is repinned and keeps its quotes"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2" | sed "s|uses: \(.*\)|uses: '\1'|")"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect file-holds "$MERGE_REQUEST=uses: 'rob/continuous-delivery/$CALLEE@$REV'" &&
  expect file-lacks "$MERGE_REQUEST=$REV2"
report "a caller whose uses: value is in single quotes is repinned and keeps its quotes"

seed_armed
hash='#'
store "$MERGE_REQUEST" "$(stale_caller "$REV2" | sed "s|^\( *uses: .*\)\$|\1 $hash keep|")"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect file-holds "$MERGE_REQUEST=uses: rob/continuous-delivery/$CALLEE@$REV $hash keep" &&
  expect file-lacks "$MERGE_REQUEST=$REV2"
report "a trailing comment on the uses: line stays when the caller is repinned"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")
    note: rob/continuous-delivery/$CALLEE@$REV2"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect file-holds "$MERGE_REQUEST=uses: rob/continuous-delivery/$CALLEE@$REV" &&
  expect file-holds "$MERGE_REQUEST=note: rob/continuous-delivery/$CALLEE@$REV2"
report "only a uses: line is repinned, and another line that names the old rev stays as it is"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")
  second:
    uses: rob/continuous-delivery/$CALLEE@$REV3"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "repinned from $REV3 $REV2 to $REV" &&
  expect file-lacks "$MERGE_REQUEST=$REV2" &&
  expect file-lacks "$MERGE_REQUEST=$REV3"
report "two uses: lines at different stale revs are both repinned"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"$'\n'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect file-exact "$MERGE_REQUEST=$(stale_caller "$REV")"$'\n'
report "a repin keeps the single trailing newline of the caller"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect file-exact "$MERGE_REQUEST=$(stale_caller "$REV")"
report "a repin adds no trailing newline to a caller that has none"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"$'\n\n'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect file-exact "$MERGE_REQUEST=$(stale_caller "$REV")"$'\n\n'
report "a repin keeps every trailing newline of the caller"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"
echo 500 >"$FORGE/callee-status"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. reading $CALLEE of rob/continuous-delivery at $REV returned HTTP 500." &&
  expect no-writes
report "a failed read of the reusable workflow refuses, and the caller is not called stale on that evidence"

seed_armed
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"
echo 500 >"$FORGE/lock-status"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. reading devenv.lock on rob/target returned HTTP 500." &&
  expect no-writes
report "a failed read of devenv.lock refuses, and the caller is left as it is"

seed_armed
rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock"
store "$MERGE_REQUEST" "$(stale_caller "$REV2")"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect file-holds "$MERGE_REQUEST=uses: rob/continuous-delivery/$CALLEE@$REV" &&
  expect file-lacks "$MERGE_REQUEST=$REV2" &&
  expect before "POST /repos/rob/target/contents/devenv.yaml@PUT /repos/rob/target/contents/$MERGE_REQUEST"
report "a devenv seed on top of a stale caller repins it to the rev of the lock the seed makes"

seed_tree_check() {
  local tree=$workdir/seed-tree path f
  rm -rf "$tree"
  mkdir -p "$tree"
  for f in "$FORGE"/branch-files/* "$FORGE"/branch-files/.[!.]*; do
    [ -e "$f" ] || continue
    path=${f##*/}
    path=${path//%//}
    mkdir -p "$tree/$(dirname "$path")"
    base64 -d <"$f" >"$tree/$path"
  done
  jq -n --arg rev "$REV" '{nodes: {"cd-pipeline": {locked: {type: "git", url: "https://forgejo.clarob.uk/rob/continuous-delivery", rev: $rev}}}, root: "root", version: 7}' >"$tree/devenv.lock"
  git -C "$tree" init -q
  git -C "$tree" remote add origin https://forgejo.clarob.uk/rob/target.git
  (cd "$tree" && CD_FORGE_KIND=forgejo CD_CALLER_MANIFEST=$FORGE/seed-manifest cd-forge-workflows check 2>&1)
}

seed
: >"$FORGE/repo"
store README.md '# target'
jq '.callers["main.yml"].with += {"acceptance-runs-on": "nix-host-8cpu-16gb", "automatic-promotion": "true", "non-functional-requirements-runs-on": "nix-host-2cpu-4gb-guaranteed"}' "$CD_CALLER_MANIFEST" >"$workdir/operator-manifest.json"
jq 'del(.callers["devbuild.yml"], .callers["teardown.yml"]) | .callers["main.yml"].with |= del(.["acceptance-runs-on"], .["automatic-promotion"], .["non-functional-requirements-runs-on"])' "$CD_CALLER_MANIFEST" >"$FORGE/seed-manifest"
output=$(CD_CALLER_MANIFEST="$workdir/operator-manifest.json" run_script rob/target)
status=$?
expect exit 0 &&
  expect devenv-ran "devenv update"
[ -n "$case_result" ] || check_output=$(seed_tree_check) ||
  case_result="cd-forge-workflows check refuses the seed branch under the seed's own caller manifest: $check_output"
report "a fresh repository's seeded callers come from the caller manifest of the devenv the seed holds, not the operator's, so cd-forge-workflows check passes on the seed branch"

stale=$workdir/stale-renderer
mkdir -p "$stale"
cat >"$stale/cd-forge-workflows" <<'STUB'
#!/usr/bin/env bash
"$REAL_RENDERER" "$@" || exit
for f in .forgejo/workflows/*.yml; do echo '# rendered by an older cd-forge-workflows' >>"$f"; done
STUB
chmod +x "$stale/cd-forge-workflows"

seed
: >"$FORGE/repo"
store README.md '# target'
output=$(PATH="$stale:$PATH" run_script rob/target)
status=$?
expect exit 0 &&
  expect devenv-ran "devenv --profile acknowledgement-gate shell bash -- -c echo forge-arm-shell-output-follows; command -v cd-forge-workflows (in tmp." &&
  expect says "callers are rendered by $REAL_RENDERER, from the seed's devenv shell" &&
  expect file-holds "$MAIN_CALLER=uses: rob/continuous-delivery/.cd/workflows/main.yml@$REV" &&
  expect file-lacks "$MAIN_CALLER=rendered by an older cd-forge-workflows"
report "a fresh repository's seeded callers are rendered by the cd-forge-workflows of the seed's devenv shell, not by an older one in the operator's shell"

seed_armed
store "$MAIN_CALLER" "$(hand_written main)"
output=$(PATH="$stale:$PATH" run_script rob/target)
status=$?
expect exit 0 &&
  expect says "callers are rendered by $REAL_RENDERER, from the devenv shell of the devenv.lock on main" &&
  expect file-holds "$MAIN_CALLER=uses: rob/continuous-delivery/.cd/workflows/main.yml@$REV" &&
  expect file-lacks "$MAIN_CALLER=rendered by an older cd-forge-workflows"
[ -n "$case_result" ] || [ "$(yq '.imports' "$FORGE/renderer-devenv.yaml")" = '- cd-pipeline/nix' ] ||
  case_result="the renderer's scratch devenv.yaml imports $(yq -o=json -I0 '.imports' "$FORGE/renderer-devenv.yaml"), not cd-pipeline/nix alone"
report "an armed repository's replaced caller is rendered by the cd-forge-workflows its devenv.lock pins, not by an older one in the operator's shell"

seed_armed
store "$MAIN_CALLER" "$(hand_written main)"
output=$(CD_CALLER_MANIFEST="$workdir/operator-manifest.json" run_script rob/target)
status=$?
expect exit 0 &&
  expect file-holds "$MAIN_CALLER=uses: rob/continuous-delivery/.cd/workflows/main.yml@$REV" &&
  expect file-lacks "$MAIN_CALLER=automatic-promotion" &&
  expect file-lacks "$MAIN_CALLER=nix-host-8cpu-16gb"
report "an armed repository's replaced caller takes no input that only the operator's shell sets"

seed
: >"$FORGE/repo"
store README.md '# target'
touch "$FORGE/manifest-fails"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. the seed's devenv shell gave no caller manifest" &&
  expect says "error: the shell holds no caller manifest" &&
  expect no-writes
report "a seed whose devenv shell gives no caller manifest is refused, and no caller is rendered from the operator's"

seed_armed
rm -f "$FORGE/files/${MANIFEST//\//%}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes-except "$(printf '%s\n' 'POST /repos/rob/target/branches' "POST /repos/rob/target/contents/$MANIFEST" 'POST /repos/rob/target/pulls')" &&
  expect says "file $MANIFEST: a freeze manifest that marks README.md and .gitignore non-production" &&
  expect file-holds "$MANIFEST=\"glob\": \"README.md\", \"category\": \"non-production\"" &&
  expect file-holds "$MANIFEST=\"glob\": \".gitignore\", \"category\": \"non-production\"" &&
  expect pull-holds "$MANIFEST" &&
  expect pull-holds 'The freeze manifest names the files spec reach does not measure.' &&
  expect pull-lacks 'The merge-request caller names the rev' &&
  expect main-unwritten &&
  expect setup-ran "rob/target"
report "an armed repository with no freeze manifest gets the minimal one on a seed pull request"

seed_armed
store "$MANIFEST" '[{"glob":"infra/**","category":"non-production"}]'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $MANIFEST: left as it is" &&
  expect says "rob/target is armed"
report "a freeze manifest the repository already has is left as it is"

seed_armed
rm -f "$FORGE/files/${MANIFEST//\//%}"
output=$(run_script rob/target)
status=$?
manifest_text=$(base64 -d <"$FORGE/branch-files/${MANIFEST//\//%}" 2>/dev/null)
jq -e 'type == "array" and length > 0 and all(.[]; (keys | sort) == ["category", "glob"])' >/dev/null 2>&1 <<<"$manifest_text" ||
  case_result="the seeded manifest is not a JSON list of glob and category objects: $manifest_text"
report "the seeded freeze manifest is a JSON list of entries the freeze gate can read"

callers_gone() {
  rm -f "$FORGE/files/${MAIN_CALLER//\//%}" "$FORGE/files/${RELEASE_CALLER//\//%}" "$FORGE/files/${PROMOTION_CALLER//\//%}" "$FORGE/files/${UPDATE_CALLER//\//%}"
  local name
  for name in "${RETIRING_GATES[@]}"; do
    rm -f "$FORGE/files/.forgejo%workflows%$name.yml"
  done
}

retiring_gates_seeded() {
  local name
  for name in "${RETIRING_GATES[@]}"; do
    expect says "file .forgejo/workflows/$name.yml: missing on main, so a caller of .cd/workflows/$name.yml at $REV is seeded" || return 1
  done
}

caller_json() {
  base64 -d <"$FORGE/branch-files/${1//\//%}" 2>/dev/null | yq -p yaml -o json '.' 2>/dev/null
}

seed_armed
callers_gone
output=$(run_script rob/target)
status=$?
main_json=$(caller_json "$MAIN_CALLER")
expect exit 0 &&
  expect silent "file $MAIN_CALLER: unchanged" &&
  expect silent "rob/target is armed" &&
  expect says "file $MAIN_CALLER: missing on main, so a caller of .cd/workflows/main.yml at $REV is seeded" &&
  expect says "file $RELEASE_CALLER: missing on main, so a caller of .cd/workflows/release.yml at $REV is seeded" &&
  expect says "file $PROMOTION_CALLER: missing on main, so a caller of .cd/workflows/promotion.yml at $REV is seeded" &&
  expect called "GET /repos/rob/continuous-delivery/contents/.cd/workflows/main.yml?ref=$REV" &&
  expect file-holds "$MAIN_CALLER=uses: rob/continuous-delivery/.cd/workflows/main.yml@$REV" &&
  expect file-holds "$RELEASE_CALLER=uses: rob/continuous-delivery/.cd/workflows/release.yml@$REV" &&
  expect file-holds "$PROMOTION_CALLER=uses: rob/continuous-delivery/.cd/workflows/promotion.yml@$REV" &&
  { [ "$SEEDS_UPDATE" = false ] ||
    { expect says "file $UPDATE_CALLER: missing on main, so a caller of .cd/workflows/update.yml at $REV is seeded" &&
      expect file-holds "$UPDATE_CALLER=uses: rob/continuous-delivery/.cd/workflows/update.yml@$REV"; }; } &&
  retiring_gates_seeded &&
  expect pull-holds "The $SEEDED_CALLERS callers come from the caller manifest" &&
  expect main-unwritten &&
  expect setup-ran "rob/target"
[ -n "$case_result" ] ||
  jq -e --argjson secrets "$MAIN_SECRETS" '.name == "main" and .on.push.branches == ["main"] and .concurrency.group == "cd-environment-dev"
    and .jobs["cd-pipeline"]["with"]["runs-on"] == "nix-host-1cpu-2gb"
    and (.jobs["cd-pipeline"].secrets // {}) == $secrets' >/dev/null 2>&1 <<<"$main_json" ||
  case_result="the seeded main caller is not the one nix/forge-callers.nix lists for a source member: $main_json"
[ -n "$case_result" ] ||
  jq -e '.on.workflow_dispatch.inputs | has("target") and has("release")' >/dev/null 2>&1 <<<"$(caller_json "$PROMOTION_CALLER")" ||
  case_result="the seeded promotion caller takes no target and release inputs: $(caller_json "$PROMOTION_CALLER")"
[ -n "$case_result" ] ||
  jq -e '.on | has("workflow_dispatch")' >/dev/null 2>&1 <<<"$(caller_json "$RELEASE_CALLER")" ||
  case_result="the seeded release caller is not dispatched by hand: $(caller_json "$RELEASE_CALLER")"
report "an armed repository with no main, release or promotion caller gets each from the caller manifest at the rev devenv.lock holds, and is not called armed"

cp -r "$FORGE/branch-files/." "$FORGE/files/"
rm -rf "$FORGE/branch-files"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $MAIN_CALLER: left as it is" &&
  expect says "rob/target is armed"
report "once main carries the seeded callers, a re-run writes nothing and calls the repository armed"

seed_armed
rm -f "$FORGE/files/${MAIN_CALLER//\//%}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file $RELEASE_CALLER: left as it is" &&
  expect says "file $PROMOTION_CALLER: left as it is" &&
  expect file-holds "$MAIN_CALLER=uses: rob/continuous-delivery/.cd/workflows/main.yml@$REV" &&
  expect file-is "$RELEASE_CALLER=$(armed_caller release)" &&
  expect not-called "POST /repos/rob/target/contents/$RELEASE_CALLER" &&
  expect not-called "POST /repos/rob/target/contents/$PROMOTION_CALLER"
report "only the caller main lacks is seeded, and an existing caller is left as it is"

seed_armed
store devenv.nix "$(armed_nix)"
callers_gone
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $MAIN_CALLER: missing on main, and not seeded: main holds devenv.nix, so the pin bump of rob/target writes the callers its own caller manifest lists" &&
  expect says "file $PROMOTION_CALLER: missing on main, and not seeded: main holds devenv.nix" &&
  { [ "$SEEDS_UPDATE" = false ] || expect says "file $UPDATE_CALLER: missing on main, and not seeded"; } &&
  expect not-called "GET /repos/rob/continuous-delivery/contents/.cd/workflows/main.yml?ref=$REV" &&
  expect says "rob/target is armed"
report "an armed repository whose main holds devenv.nix gets no missing caller, because its pin bump writes the callers its own manifest lists"

seed_armed
store "$MERGE_REQUEST" "$(hand_written merge-request)"
store "$MAIN_CALLER" "$(hand_written main)"
store "$PROMOTION_CALLER" "$(hand_written promotion)"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file $MERGE_REQUEST: replaced in the seed pull request by a caller of .cd/workflows/merge-request.yml at $REV, because it calls no reusable workflow" &&
  expect says "file $MAIN_CALLER: replaced in the seed pull request by a caller of .cd/workflows/main.yml at $REV, because it calls no reusable workflow" &&
  expect says "file $PROMOTION_CALLER: replaced in the seed pull request by a caller of .cd/workflows/promotion.yml at $REV, because it calls no reusable workflow" &&
  expect says "file $RELEASE_CALLER: left as it is" &&
  expect file-holds "$MERGE_REQUEST=uses: rob/continuous-delivery/.cd/workflows/merge-request.yml@$REV" &&
  expect file-holds "$MAIN_CALLER=uses: rob/continuous-delivery/.cd/workflows/main.yml@$REV" &&
  expect file-holds "$PROMOTION_CALLER=uses: rob/continuous-delivery/.cd/workflows/promotion.yml@$REV" &&
  expect file-lacks "$MAIN_CALLER=actions/checkout" &&
  expect file-is "$RELEASE_CALLER=$(armed_caller release)" &&
  expect not-called "POST /repos/rob/target/contents/$RELEASE_CALLER" &&
  expect pull-holds "- $MAIN_CALLER" &&
  expect pull-holds "- $MERGE_REQUEST" &&
  expect pull-holds "called no reusable workflow" &&
  expect not-says "rob/target is armed"
report "a merge-request, main or promotion workflow that calls no reusable workflow is replaced on the seed pull request by the rendered caller, and the run says which file and why"
cp -r "$FORGE/branch-files/." "$FORGE/files/"
rm -rf "$FORGE/branch-files"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $MAIN_CALLER: left as it is" &&
  expect says "file $MERGE_REQUEST: left as it is" &&
  expect says "rob/target is armed"
report "once main carries the callers that replaced the hand-written workflows, a re-run writes nothing"

seed_armed
store "$MAIN_CALLER" "$(armed_caller main v1.9.0)"
store "$PROMOTION_CALLER" "$(printf 'name: promotion\non: push\njobs:\n  p:\n    uses: someone/fork/.forgejo/workflows/promotion.yaml@main\n')"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file $MAIN_CALLER: left as it is" &&
  expect says "file $PROMOTION_CALLER: left as it is" &&
  expect no-writes
report "a caller of a reusable workflow at a tag, or of another repository's workflow, is not taken for a hand-written one"

seed_armed
store "$MAIN_CALLER" "$(hand_written main ./.forgejo/actions/registry-credential)"
store ".forgejo/workflows/teardown.yml" "$(hand_written teardown ./.forgejo/actions/deploy-event)"
store ".forgejo/actions/registry-credential/action.yml" "$(printf 'name: registry-credential\nruns:\n  using: composite\n  steps:\n    - run: true\n')"
store ".forgejo/actions/deploy-event/action.yml" "$(printf 'name: deploy-event\nruns:\n  using: composite\n  steps:\n    - uses: ./.forgejo/actions/pipeline-credential\n')"
store ".forgejo/actions/pipeline-credential/action.yml" "$(printf 'name: pipeline-credential\nruns:\n  using: composite\n  steps:\n    - run: true\n')"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "directory .forgejo/actions/registry-credential: left as it is, though no workflow uses it once the seed pull request merges. Remove it in a pull request of its own." &&
  expect not-says "directory .forgejo/actions/deploy-event:" &&
  expect not-says "directory .forgejo/actions/pipeline-credential:" &&
  expect not-called "POST /repos/rob/target/contents/.forgejo/actions/registry-credential/action.yml" &&
  expect not-called "DELETE /repos/rob/target/contents/.forgejo/actions/registry-credential/action.yml" &&
  expect not-called "POST /repos/rob/target/contents/.forgejo/workflows/teardown.yml" &&
  expect pull-holds "- .forgejo/actions/registry-credential" &&
  expect file-holds "$MAIN_CALLER=uses: rob/continuous-delivery/.cd/workflows/main.yml@$REV"
report "a local action no workflow uses once the seed merges is left as it is and named, and an action a kept workflow or another action uses is not"
cp -r "$FORGE/branch-files/." "$FORGE/files/"
rm -rf "$FORGE/branch-files"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "directory .forgejo/actions/registry-credential: left as it is, though no workflow uses it on main." &&
  expect says "rob/target is armed"
report "after the seed merges, the unused local action is still left as it is and still named"

seed_armed
callers_gone
output=$(CD_CALLER_MANIFEST='' run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. CD_CALLER_MANIFEST names no caller manifest this run can read" &&
  expect says "rob/target is not armed" &&
  expect silent "file $MAIN_CALLER: unchanged" &&
  expect no-calls &&
  expect setup-not-run
report "with no caller manifest to derive the oldest accepted release from, the run is refused before it calls the forge"

seed_armed
callers_gone
jq '.callers["main.yml"].callee = "../../evil.yml"' "$CD_CALLER_MANIFEST" >"$workdir/odd-manifest.json"
output=$(CD_CALLER_MANIFEST="$workdir/odd-manifest.json" run_script rob/target)
status=$?
expect exit 0 &&
  expect not-says "evil" &&
  expect says "file $MAIN_CALLER: missing on main, so a caller of .cd/workflows/main.yml at $REV is seeded"
report "a manifest entry whose callee this tree does not hold gives way to the tree's caller"

seed_armed
callers_gone
touch "$FORGE/no-callee"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. cd-pipeline at $REV holds no .cd/workflows/main.yml (HTTP 404)" &&
  expect says "rob/target is not armed" &&
  expect no-writes &&
  expect setup-not-run
report "a missing caller whose callee the pinned rev lacks is refused"

seed_armed
callers_gone
store devenv.lock '{"nodes":{"cd-pipeline":{"locked":{"rev":"stable"}}}}'
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "holds no 40-hex rev for the cd-pipeline input, so this run cannot write a main caller" &&
  expect no-writes
report "a missing caller with no 40-hex rev in devenv.lock is refused"

seed_armed
rm -f "$FORGE/files/${GATE//\//%}"
touch "$FORGE/protected"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect silent "cannot go green" &&
  expect says "forge-setup.sh then requires the gate job, whose workflow file the merge puts on main" &&
  expect pull-holds 'Re-run forge-ops, so it turns the gate check on.' &&
  expect called "POST /repos/rob/target/pulls" &&
  expect file-is-gate &&
  expect main-unwritten &&
  expect setup-ran "rob/target"
report "a protected main without gates.yml gets the protection setup can apply, then the seed pull request that carries the file"

seed_armed
rm -f "$FORGE/files/${MAIN_CALLER//\//%}"
touch "$FORGE/protected"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect silent "NOTE:" &&
  expect called "POST /repos/rob/target/pulls" &&
  expect pull-lacks 'Re-run forge-ops'
report "a protected main that already holds gates.yml gets no note and no re-run ask"

seed_armed
rm -f "$FORGE/files/${GATE//\//%}"
cp -r "$FORGE/files" "$FORGE/branch-files"
echo '[{"number":4,"html_url":"https://forge.example/rob/target/pulls/4","user":{"login":"cd-pipeline"},"head":{"ref":"forge-arm-seed"}}]' >"$FORGE/pulls"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "seed pull request #4: already open at https://forge.example/rob/target/pulls/4, updated" &&
  expect not-called "POST /repos/rob/target/branches" &&
  expect not-called "DELETE /repos/rob/target/branches/forge-arm-seed" &&
  expect not-called "POST /repos/rob/target/pulls" &&
  expect called "POST /repos/rob/target/contents/$GATE" &&
  expect main-unwritten &&
  expect setup-ran "rob/target"
report "an open seed pull request is updated in place, not opened again"

seed_armed
rm -f "$FORGE/files/${GATE//\//%}"
cp -r "$FORGE/files" "$FORGE/branch-files"
echo '[{"number":4,"html_url":"https://forge.example/rob/target/pulls/4","user":{"login":"an-admin"},"head":{"ref":"forge-arm-seed"}}]' >"$FORGE/pulls"
output=$(run_script rob/target)
status=$?
close_pulls_of_queued_branch_deletes_after_the_run
expect exit 0 &&
  expect pull-closed &&
  expect says "seed pull request #4: closed, because an-admin opened it" &&
  expect before "PATCH /repos/rob/target/pulls/4@PATCH /repos/rob/target/branches/forge-arm-seed" &&
  expect before "PATCH /repos/rob/target/branches/forge-arm-seed@POST /repos/rob/target/branches" &&
  expect not-called "DELETE /repos/rob/target/branches/forge-arm-seed" &&
  expect seed-pull-open &&
  expect pull-holds 'It replaces #4.' &&
  expect says "seed pull request #7: opened" &&
  expect pipeline-calls "a-pipeline-token POST /repos/rob/target/pulls;" &&
  expect main-unwritten
report "an open seed pull request another user opened is closed and opened again as cd-pipeline, so the gate spares it"

seed_armed
rm -f "$FORGE/files/${MANIFEST//\//%}"
cp -r "$FORGE/files" "$FORGE/branch-files"
store "$GATE" 'name: an-older-gate'
store devenv.nix "$(armed_nix)"
echo '[{"number":4,"html_url":"https://forge.example/rob/target/pulls/4","user":{"login":"cd-pipeline"},"head":{"ref":"forge-arm-seed"}}]' >"$FORGE/pulls"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file $GATE: calls no reusable workflow on main, so it is replaced there by a caller of .cd/workflows/gates.yml at $REV, written as cd-pipeline before any pull request, because it calls no reusable workflow" &&
  expect main-gate-written PUT &&
  expect before "PUT /repos/rob/target/contents/$GATE@PATCH /repos/rob/target/pulls/4" &&
  expect pull-closed &&
  expect says "its checks ran under the acknowledgement gate that main held before this run" &&
  expect says "seed pull request #7: opened" &&
  expect file-is-gate
report "a hand-written gate on main is replaced by a caller as cd-pipeline, and the open seed pull request that ran under it is opened again"

seed_armed
store "$GATE" 'name: an-older-gate'
store devenv.nix "$(armed_nix)"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect main-gate-written PUT &&
  expect no-writes-except "PUT /repos/rob/target/contents/$GATE" &&
  expect not-called "POST /repos/rob/target/pulls" &&
  expect says "rob/target is armed"
report "a hand-written gate on an otherwise armed main is replaced there by a caller and no pull request is opened"

seed_armed
rm -f "$FORGE/files/${GATE//\//%}"
store devenv.nix "$(armed_nix)"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file $GATE: missing on main, so a caller of .cd/workflows/gates.yml at $REV is written there as cd-pipeline before any pull request" &&
  expect main-gate-written POST &&
  expect no-writes-except "POST /repos/rob/target/contents/$GATE" &&
  expect pipeline-calls "a-pipeline-token POST /repos/rob/target/contents/$GATE;" &&
  expect says "rob/target is armed"
report "a main whose devenv runs the gate but holds no gate gets a caller of the reusable gate there as cd-pipeline"

seed_armed
rm -f "$FORGE/files/${GATE//\//%}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file $GATE: missing on main, and a caller of .cd/workflows/gates.yml at $REV goes in the seed pull request, not to main: main holds no devenv.nix yet" &&
  expect main-unwritten &&
  expect file-is-gate &&
  expect says "seed pull request #7: opened" &&
  expect silent "NOTE:" &&
  expect pull-holds 'Re-run forge-ops, so it turns the gate check on.' &&
  expect says "then run this command again: forge-setup.sh then requires the gate job"
report "a main that holds no devenv.nix gets the gate caller in the seed pull request, not on main, where it would fail every pull request, and the pull request names the re-run that requires the gate job"

seed_armed
store "$GATE" 'name: an-older-gate'
touch "$FORGE/as-cd"
output=$(run_script rob/continuous-delivery)
status=$?
rm -f "$FORGE/as-cd"
expect exit 0 &&
  expect says "file $GATE: left as it is" &&
  expect main-unwritten &&
  expect not-called "PUT /repos/rob/target/contents/$GATE"
report "the gate is never written to main of the repository the reusable gate comes from"

finish
