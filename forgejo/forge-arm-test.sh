#!/usr/bin/env bash
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1
# shellcheck source=forgejo/forge-arm-test-setup.sh
. forgejo/forge-arm-test-setup.sh

seed
output=$(grep -n '\.forgejo/actions/' "$TEMPLATE")
[ -z "$output" ] ||
  case_result="expected $TEMPLATE to name no .forgejo/actions/ path: CD ships no composite action, so a forge-ops copy fails at that step"
report "the workflow template names no .forgejo/actions/ path"

seed
output=$(yq -o=json '[.jobs[].steps[] | select(.uses == "actions/checkout*") | .with]' "$TEMPLATE")
checkout='[{"repository":"rob/forge-arm","ref":"refs/tags/stable","token":"${{ secrets.CD_PIPELINE_TOKEN }}","persist-credentials":false}]'
jq -e --argjson want "$checkout" '. == $want' >/dev/null <<<"$output" ||
  case_result="expected one checkout, of rob/forge-arm at refs/tags/stable with the cd-pipeline token (the job's own token cannot read a private repository), got: $output"
report "the workflow template checks out forge-arm at its stable tag"

seed
output=$(yq -o=json '[.jobs[].steps[] | select(.name == "mint the setup JWT")]' "$TEMPLATE")
mint_step='[{"name":"mint the setup JWT","run":"CD_PIPELINE_INTEGRATION_AUDIENCE=REPLACE-WITH-AUDIENCE cd-pipeline-credential"}]'
jq -e --argjson want "$mint_step" '. == $want' >/dev/null <<<"$output" ||
  case_result="expected one step \"mint the setup JWT\" that is only: run: CD_PIPELINE_INTEGRATION_AUDIENCE=REPLACE-WITH-AUDIENCE cd-pipeline-credential (the CD shell exports its own audience after the step env, so an env:, uses: or if: key breaks it), got: $output"
report "the workflow template mints the setup JWT with cd-pipeline-credential, the owner's audience set in the same command"

seed
output=$(run_script --create rob/target)
status=$?
expect exit 0 &&
  expect called "POST /user/repos" &&
  expect called "POST /repos/rob/target/branches" &&
  expect main-unwritten &&
  expect called "POST /repos/rob/target/contents/$GATE" &&
  expect says "file $GATE: missing on main, and a caller of .cd/workflows/gates.yml at $REV goes in the seed pull request, not to main: main holds no devenv.nix yet" &&
  expect called "POST /repos/rob/target/contents/devenv.yaml" &&
  expect called "POST /repos/rob/target/contents/devenv.nix" &&
  expect called "POST /repos/rob/target/contents/devenv.lock" &&
  expect called "POST /repos/rob/target/contents/$MERGE_REQUEST" &&
  expect called "POST /repos/rob/target/contents/$MANIFEST" &&
  expect called "POST /repos/rob/target/pulls" &&
  expect no-secret-writes &&
  expect before "POST /repos/rob/target/branches@POST /repos/rob/target/pulls" &&
  expect file-is-gate &&
  expect file-holds "$MERGE_REQUEST=uses: rob/continuous-delivery/$CALLEE@$REV" &&
  merge_request_maps_manifest_secrets &&
  expect file-holds "$MERGE_REQUEST=name: merge-request" &&
  expect file-holds "$MANIFEST=\"glob\": \"README.md\", \"category\": \"non-production\"" &&
  expect file-holds "$MANIFEST=\"glob\": \".gitignore\", \"category\": \"non-production\"" &&
  expect pull-holds '"head":"forge-arm-seed"' &&
  expect pull-holds '"base":"main"' &&
  expect pull-holds "Setup is not finished. main holds no $GATE, so the gate job cannot report there and forge-setup did not require it." &&
  expect pull-holds '1. Merge this pull request.\n2. Re-run forge-ops, so it turns the gate check on.' &&
  expect pull-holds 'Opened by forgejo/forge-arm.sh as cd-pipeline.' &&
  expect says "secret CD_PIPELINE_TOKEN: none on rob/target, so there is nothing to delete" &&
  expect silent "secret REGISTRY_KEY_BASE64" &&
  expect says "repository rob/target: created" &&
  expect says "seed pull request #7: opened at https://forge.example/rob/target/pulls/7" &&
  expect says "then run this command again" &&
  expect setup-ran "rob/target" &&
  expect silent "is armed" &&
  expect silent "NOTE:" &&
  expect pipeline-calls "a-pipeline-token POST /repos/rob/target/pulls;" &&
  expect off-argv "an-admin-token" &&
  expect off-argv "a-pipeline-token" &&
  expect body-files-private &&
  expect body-files-gone &&
  expect silent "a-pipeline-token"
report "a new repository is created, given no Actions secret, then a seed pull request cd-pipeline opens with every file, the gate callers among them, since main holds no devenv the gate could run in"

expect callee-agrees "$MERGE_REQUEST" &&
  expect callee-agrees "$GATE" &&
  expect callee-agrees "$MAIN_CALLER" &&
  expect callee-agrees "$RELEASE_CALLER" &&
  expect callee-agrees "$PROMOTION_CALLER" &&
  { [ "$SEEDS_UPDATE" = false ] || expect callee-agrees "$UPDATE_CALLER"; }
report "every caller the seed renders writes only inputs its callee in this tree declares, writes each input without a default, and maps only secrets the callee reads"

seeded_checkout() {
  local dir=$1 f path
  while IFS= read -r f; do
    path=$(basename "$f" | tr % /)
    mkdir -p "$dir/$(dirname "$path")"
    base64 -d <"$f" >"$dir/$path"
  done < <(find "$FORGE/branch-files" -mindepth 1 -maxdepth 1 -type f)
  jq --arg url https://forgejo.clarob.uk/rob/continuous-delivery \
    '.nodes["cd-pipeline"].locked += {type: "git", url: $url}' "$dir/devenv.lock" >"$dir/devenv.lock.new" &&
    mv "$dir/devenv.lock.new" "$dir/devenv.lock"
  git -C "$dir" init -q
  git -C "$dir" remote add origin https://forgejo.clarob.uk/rob/target.git
}

adopter_manifest=$workdir/adopter-callers.json
jq 'del(.callers["devbuild.yml"], .callers["teardown.yml"])' "$CD_CALLER_MANIFEST" >"$adopter_manifest"
checkout=$(mktemp -d "$workdir/checkout.XXXXXX")
seeded_checkout "$checkout"
check_output=$(cd "$checkout" && CD_FORGE_KIND=forgejo CD_CALLER_MANIFEST=$adopter_manifest cd-forge-workflows check 2>&1) ||
  case_result="expected cd-forge-workflows check to pass on main once the seed merges, got: $check_output"
report "cd-forge-workflows check passes on a repository forge-arm armed, gate callers included"

seed
: >"$FORGE/repo"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "repository rob/target: exists, taken as it is" &&
  expect called "POST /repos/rob/target/pulls" &&
  expect not-called "POST /user/repos" &&
  expect main-unwritten &&
  expect file-is-gate &&
  expect setup-ran "rob/target"
report "an existing unarmed repository gets the seed pull request, the gate caller in it, and is not created again"

seed
: >"$FORGE/repo"
output=$(run_script --create rob/target)
status=$?
expect exit 0 &&
  expect says "repository rob/target: exists, taken as it is" &&
  expect silent "repository rob/target: created"
report "--create on an existing repository takes it as it is"

seed
: >"$FORGE/repo"
: >"$FORGE/empty"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "repository rob/target: empty, so README.md is written to main as its first commit" &&
  expect silent "exists, taken as it is" &&
  expect silent "REFUSED." &&
  expect not-called "POST /user/repos" &&
  expect before "POST /repos/rob/target/contents/README.md@GET /repos/rob/target/contents/devenv.yaml?ref=main" &&
  expect called "POST /repos/rob/target/branches" &&
  expect called "POST /repos/rob/target/contents/devenv.yaml" &&
  expect called "POST /repos/rob/target/pulls" &&
  expect setup-ran "rob/target"
[ -n "$case_result" ] || [ "$(base64 -d <"$FORGE/files/README.md" 2>/dev/null)" = "# target" ] ||
  case_result="expected README.md on main to read '# target', got '$(base64 -d <"$FORGE/files/README.md" 2>/dev/null)'"
report "an empty repository, whose contents read 200 [] and whose branch create gets 404, gets README.md on main as its first commit before anything else, then the seed pull request"

seed
: >"$FORGE/repo"
echo devenv.yaml >"$FORGE/dir-path"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. devenv.yaml on main of rob/target is a directory, not a file" &&
  expect silent "does not import cd-pipeline/nix" &&
  expect not-called "POST /repos/rob/target/branches"
report "a contents read that answers 200 with a list refuses with a directory, not with a wrong reason about the file"

seed_armed
output=$(run_script --create rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "file $GATE: left as it is" &&
  expect says "file devenv.yaml: left as it is (cd-pipeline pinned at $MIN_PIN)" &&
  expect says "file $MERGE_REQUEST: left as it is" &&
  expect says "file $MANIFEST: left as it is" &&
  expect no-secret-writes &&
  expect silent "NOTE:" &&
  expect silent "seed pull request" &&
  expect devenv-not-run &&
  expect says "rob/target is armed" &&
  expect setup-ran "rob/target" &&
  expect setup-ran "--forge https://forge.example/api/v1" &&
  expect setup-ran "setup-token=an-admin-token"
report "a repository main already carries everything of is armed by forge-setup.sh alone, with no branch and no pull request"

seed_armed
rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "devenv.yaml is absent on main: seeding the devenv, cd-pipeline pinned at $TAG" &&
  expect says "the seed gives the acknowledgement-gate profile cd-acknowledgement-gate" &&
  expect file-holds "devenv.yaml=url: git+https://forge.example/rob/continuous-delivery?ref=refs/tags/$TAG" &&
  expect file-holds "devenv.yaml=  - cd-pipeline/nix" &&
  expect file-holds 'devenv.yaml=flake: false' &&
  expect file-holds 'devenv.nix=records.prefix = "europe-west1-docker.pkg.dev/ai-ci-pipeline";' &&
  expect file-holds 'devenv.nix=records.namespace = "target";' &&
  expect file-holds 'devenv.nix=commit = { };' &&
  expect file-lacks 'devenv.nix=commit = null' &&
  expect file-holds 'devenv.nix=always live: commit = { } runs the checks the module builds in' &&
  expect file-lacks 'devenv.nix=languageChecks' &&
  expect file-holds 'devenv.nix=artifact = null;' &&
  expect file-holds 'devenv.nix=deploy = null;' &&
  expect file-holds 'devenv.nix=non-functional-requirements = null;' &&
  expect file-holds 'devenv.nix=acceptance.tasks.placeholder.exec' &&
  expect file-holds 'devenv.nix=servingCheck = "exit 0";' &&
  expect file-holds 'devenv.nix=packages = [ pkgs.skopeo ];' &&
  expect file-holds 'devenv.lock="nodes"' &&
  expect devenv-ran "devenv update" &&
  expect devenv-ran "devenv --profile acknowledgement-gate shell bash -- -c echo forge-arm-shell-output-follows; command -v cd-acknowledgement-gate" &&
  expect not-called "POST /repos/rob/target/contents/.gitignore" &&
  expect not-called "PUT /repos/rob/target/contents/.gitignore" &&
  expect before "POST /repos/rob/target/contents/devenv.nix@POST /repos/rob/target/contents/devenv.lock" &&
  expect before "POST /repos/rob/target/contents/devenv.lock@POST /repos/rob/target/contents/devenv.yaml" &&
  expect main-unwritten &&
  expect setup-ran "rob/target" &&
  expect silent "is armed"
report "a repository with no devenv.yaml gets the seed on the branch, devenv.yaml last, pinned at the release the checkout is"
[ "$(cat "$FORGE/seed-devenv.yaml" 2>/dev/null)" = "$(base64 -d <"$FORGE/branch-files/devenv.yaml")" ] ||
  case_result="expected the devenv update to run on the devenv.yaml that lands on the branch"
report "the lock is made from the devenv.yaml that lands on the branch"

expect called "GET /repos/rob/target/git/trees/main?recursive=true&per_page=1000&page=1" &&
  expect says "WARNING: main holds no pytest or bun test suite, so the seed keeps a placeholder ci:acceptance and sets no cd-pipeline.coverage.run. Every pull request that changes production code fails ci:acceptance:spec-reach until the repository has tests and devenv.nix sets cd-pipeline.coverage.run to a script that runs them." &&
  expect file-lacks 'devenv.nix=coverage.run' &&
  expect file-holds 'devenv.nix={ pkgs, ... }: {' &&
  expect pull-holds 'main holds no single pytest or bun test suite, so the seeded devenv.nix keeps a placeholder ci:acceptance and sets no cd-pipeline.coverage.run. Every later pull request that changes production code fails ci:acceptance:spec-reach until the repository has tests and devenv.nix sets cd-pipeline.coverage.run to a script that runs them.'
report "a seed on a main with no test suite keeps the placeholder, sets no coverage.run, and warns at arm time and in the pull request that production pull requests stay red"

seed_eval=$workdir/seed-eval
rm -rf "$seed_eval"
mkdir -p "$seed_eval"
cp "$FORGE/seed-devenv.nix" "$seed_eval/devenv.nix"
sed "s|url: git+https://forge.example/rob/continuous-delivery?ref=refs/tags/$TAG|url: path:$CD_SOURCE|" \
  "$FORGE/seed-devenv.yaml" >"$seed_eval/devenv.yaml"
cp --no-preserve=mode "$CD_SOURCE/devenv.lock" "$seed_eval/devenv.lock"
git -C "$seed_eval" init -q
seed_tasks=
spec_reach_tasks=
if seed_tasks=$(cd "$seed_eval" && "$REAL_DEVENV" eval tasks 2>"$workdir/seed-eval.err"); then
  spec_reach_tasks=$(cd "$seed_eval" && CD_PIPELINE_SUBSTITUTE=1 "$REAL_DEVENV" eval tasks 2>>"$workdir/seed-eval.err")
fi
if ! jq -e '.tasks' >/dev/null 2>&1 <<<"$seed_tasks" || ! jq -e '.tasks' >/dev/null 2>&1 <<<"$spec_reach_tasks"; then
  case_result="the seed does not evaluate under the real devenv: $(tail -n 8 "$workdir/seed-eval.err" | tr '\n' '|')"
else
  for verb in commit artifact deploy acceptance non-functional-requirements; do
    verb_exec=$(jq -r --arg t "ci:$verb" '.tasks[$t].exec // empty' <<<"$seed_tasks")
    if [ -z "$verb_exec" ]; then
      case_result="the seed generates no ci:$verb task"
      break
    fi
    if grep -qF 'not implemented' <<<"$verb_exec"; then
      case_result="ci:$verb is live but empty in the seed, so the merge-request caller would run it and exit 1: declare a task or null"
      break
    fi
  done
  [ -n "$case_result" ] ||
    jq -e '.tasks | has("ci:acceptance:placeholder")' >/dev/null <<<"$seed_tasks" ||
    case_result="the seed declares no live acceptance task"
  [ -n "$case_result" ] ||
    jq -e '.tasks | has("ci:acceptance:spec-reach")' >/dev/null <<<"$spec_reach_tasks" ||
    case_result="the seed generates no ci:acceptance:spec-reach with CD_PIPELINE_SUBSTITUTE set, so the required ci:acceptance refuses it"
fi
report "the seed evaluates under the real devenv: every verb is opted out or live, and ci:acceptance:spec-reach is generated"

serving_checks=$(jq -r '.tasks // {} | keys[] | select(endswith(":serving-check"))' <<<"$seed_tasks$spec_reach_tasks" 2>/dev/null | sort -u | tr '\n' ' ')
[ -z "$serving_checks" ] ||
  case_result="the seed opts deploy out, so no deploy event is ever written and a serving check refuses, yet it generates $serving_checks"
report "the seed generates no serving-check task while deploy is null"

seed_unarmed() {
  seed_armed
  rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock"
}

seed_unarmed
store app.py 'def add(a, b):
    return a + b
'
store tests/test_app.py 'from app import add
'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "test suite: main holds a python test suite, so the seed runs it with pytest alone as ci:acceptance and under coverage as cd-pipeline.coverage.run." &&
  expect silent "WARNING:" &&
  expect file-holds 'devenv.nix={ pkgs, lib, config, ... }:' &&
  expect file-holds 'devenv.nix=  coverageScript = lib.getExe config.cd-pipeline.coverage.scripts.python.pytest;' &&
  expect file-holds 'devenv.nix=packages = [ pkgs.skopeo (pkgs.python3.withPackages (ps: [ ps.coverage ps.pytest ])) ];' &&
  expect file-holds 'devenv.nix=    coverage.run = [ coverageScript ];' &&
  expect file-holds 'devenv.nix=      acceptance.tasks.suite.exec = coverageScript;' &&
  expect file-holds 'devenv.nix=    languageChecks.python.lint.enable = true;' &&
  expect file-lacks 'devenv.nix=mktemp' &&
  expect file-lacks 'devenv.nix=placeholder' &&
  expect pull-holds 'The seeded devenv.nix runs the python test suite on main with pytest alone as ci:acceptance, and under coverage as cd-pipeline.coverage.run' &&
  expect pull-lacks 'fails ci:acceptance:spec-reach'
report "a seed on a main with a pytest suite sets coverage.run to the shipped python script and runs the same script without --lcov as ci:acceptance"
python_seed_nix=$workdir/python-seed-devenv.nix
cp "$FORGE/seed-devenv.nix" "$python_seed_nix" 2>/dev/null || : >"$python_seed_nix"

seed_unarmed
store bun.lock '{}'
store src/app.ts 'export const add = (a: number, b: number) => a + b;'
store src/app.test.ts 'import { add } from "./app";'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "test suite: main holds a bun test suite" &&
  expect silent "WARNING:" &&
  expect file-holds 'devenv.nix=  coverageScript = lib.getExe config.cd-pipeline.coverage.scripts.javascript.bun-test;' &&
  expect file-holds 'devenv.nix=packages = [ pkgs.skopeo pkgs.bun ];' &&
  expect file-holds 'devenv.nix=    coverage.run = [ coverageScript ];' &&
  expect file-holds "devenv.nix=      acceptance.tasks.suite.exec = ''\${coverageScript} --lcov" &&
  expect pull-holds 'runs the bun test suite on main under coverage'
report "a seed on a main with a bun lock and a bun test file sets coverage.run to the shipped bun script and runs the same script as ci:acceptance"
bun_seed_nix=$workdir/bun-seed-devenv.nix
cp "$FORGE/seed-devenv.nix" "$bun_seed_nix" 2>/dev/null || : >"$bun_seed_nix"

seed_unarmed
store src/app.test.ts 'import { add } from "./app";'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "WARNING: main holds no pytest or bun test suite" &&
  expect file-lacks 'devenv.nix=coverage.run' &&
  expect file-holds 'devenv.nix=acceptance.tasks.placeholder.exec'
report "a JavaScript test file with no bun.lock, bun.lockb or bunfig.toml is not taken for a bun suite"

seed_unarmed
store bun.lockb x
store a_spec.js 'test'
store test_app.py 'x'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "WARNING: main holds both a pytest and a bun test suite, and the seed runs neither" &&
  expect file-lacks 'devenv.nix=coverage.run' &&
  expect file-holds 'devenv.nix=acceptance.tasks.placeholder.exec' &&
  expect pull-holds 'main holds no single pytest or bun test suite'
report "a main with both a pytest and a bun suite keeps the placeholder and warns, because one coverage.run cannot run both"

seed_unarmed
store .venv/lib/test_vendored.py 'x'
store node_modules/pkg/test_pkg.py 'x'
store testing.py 'x'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "WARNING: main holds no pytest or bun test suite" &&
  expect file-lacks 'devenv.nix=coverage.run'
report "a test file under .venv or node_modules, and a .py file pytest does not collect, are not a test suite"

seed_unarmed
store zz/test_last.py 'x'
echo 2 >"$FORGE/tree-per-page"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect called "GET /repos/rob/target/git/trees/main?recursive=true&per_page=1000&page=2" &&
  expect says "test suite: main holds a python test suite" &&
  expect file-holds 'devenv.nix=coverage.run = [ coverageScript ];'
report "a test file on a later page of a truncated tree is found"

seed_unarmed
echo 500 >"$FORGE/tree-status"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. listing the files on main of rob/target returned HTTP 500." &&
  expect not-called "POST /repos/rob/target/branches" &&
  expect not-called "POST /repos/rob/target/pulls"
report "a failed read of the file tree of main refuses before any branch or pull request"

python_eval=$workdir/python-seed-eval
rm -rf "$python_eval"
mkdir -p "$python_eval"
cp "$python_seed_nix" "$python_eval/devenv.nix"
cp "$seed_eval/devenv.yaml" "$python_eval/devenv.yaml"
cp --no-preserve=mode "$CD_SOURCE/devenv.lock" "$python_eval/devenv.lock"
git -C "$python_eval" init -q
python_tasks=
python_substitute_tasks=
if python_tasks=$(cd "$python_eval" && "$REAL_DEVENV" -v --refresh-eval-cache eval tasks 2>"$workdir/python-eval.err"); then
  python_substitute_tasks=$(cd "$python_eval" && CD_PIPELINE_SUBSTITUTE=1 "$REAL_DEVENV" eval tasks 2>>"$workdir/python-eval.err")
fi
if ! jq -e '.tasks' >/dev/null 2>&1 <<<"$python_tasks" || ! jq -e '.tasks' >/dev/null 2>&1 <<<"$python_substitute_tasks"; then
  case_result="the pytest seed does not evaluate under the real devenv: $(tail -n 8 "$workdir/python-eval.err" | tr '\n' '|')"
elif ! jq -e '.tasks | has("ci:acceptance:suite")' >/dev/null <<<"$python_tasks"; then
  case_result="the pytest seed declares no ci:acceptance:suite task"
elif ! jq -e '.tasks | has("ci:acceptance:substitute-run") and has("ci:acceptance:spec-reach")' >/dev/null <<<"$python_substitute_tasks"; then
  case_result="the pytest seed generates no ci:acceptance:substitute-run beside ci:acceptance:spec-reach with CD_PIPELINE_SUBSTITUTE set, so spec reach reads no .ci/coverage.info"
elif ! jq -e '.tasks | has("ci:commit:python-lint") and has("ci:commit:secret-scan")' >/dev/null <<<"$python_tasks"; then
  case_result="the pytest seed generates no ci:commit:python-lint or no ci:commit:secret-scan, so its commit stage does not lint the Python it holds"
elif grep -E 'cd-pipeline\.coverage\.scripts\.[^ ]+ is deprecated' "$workdir/python-eval.err"; then
  case_result="the pytest seed reads a deprecated coverage script name"
fi
report "the pytest seed evaluates under the real devenv, with a live ci:acceptance:suite, a generated ci:acceptance:substitute-run, a live ci:commit with ci:commit:python-lint and no deprecated coverage script name"

bun_eval=$workdir/bun-seed-eval
rm -rf "$bun_eval"
mkdir -p "$bun_eval"
cp "$bun_seed_nix" "$bun_eval/devenv.nix"
cp "$seed_eval/devenv.yaml" "$bun_eval/devenv.yaml"
cp --no-preserve=mode "$CD_SOURCE/devenv.lock" "$bun_eval/devenv.lock"
git -C "$bun_eval" init -q
bun_tasks=
if ! bun_tasks=$(cd "$bun_eval" && "$REAL_DEVENV" -v --refresh-eval-cache eval tasks 2>"$workdir/bun-eval.err") ||
  ! jq -e '.tasks | has("ci:acceptance:suite")' >/dev/null 2>&1 <<<"$bun_tasks"; then
  case_result="the bun seed does not evaluate under the real devenv with a ci:acceptance:suite task: $(tail -n 8 "$workdir/bun-eval.err" | tr '\n' '|')"
elif ! jq -e '.tasks | has("ci:commit:secret-scan") and has("ci:commit:ignored-files") and has("ci:commit:forge-workflows") and has("ci:commit:merge-request-title")' >/dev/null <<<"$bun_tasks"; then
  case_result="the bun seed does not generate the built-in ci:commit checks, so its commit stage checks nothing"
elif grep -E 'cd-pipeline\.coverage\.scripts\.[^ ]+ is deprecated' "$workdir/bun-eval.err"; then
  case_result="the bun seed reads a deprecated coverage script name"
fi
report "the bun seed evaluates under the real devenv, with a live ci:acceptance:suite, the built-in ci:commit checks and no deprecated coverage script name"

seed
output=$(run_script --create rob/target)
status=$?
seed_exec=$workdir/seed-exec
seed_records=$workdir/seed-records
rm -rf "$seed_exec" "$seed_records"
mkdir -p "$seed_exec"
seed_git() { git -C "$seed_exec" -c user.name=t -c user.email=t@example.com "$@"; }
seed_git init -q -b main
printf '# target\n' >"$seed_exec/README.md"
seed_git add -A
seed_git commit -q -m 'main as the forge creates it'
seed_paths=
while IFS= read -r planned; do
  path=$(basename "$planned" | tr % /)
  seed_paths+="$path "
  mkdir -p "$seed_exec/$(dirname "$path")"
  base64 -d <"$planned" >"$seed_exec/$path"
done < <(find "$FORGE/branch-files" -mindepth 1 -maxdepth 1 -type f 2>/dev/null)
cp "$seed_eval/devenv.yaml" "$seed_exec/devenv.yaml"
cp --no-preserve=mode "$CD_SOURCE/devenv.lock" "$seed_exec/devenv.lock"
seed_git add -A
seed_git commit -q -m 'the seed pull request'
seed_git update-ref refs/cd-base main~1
seed_git update-ref refs/cd-head main
seed_git update-ref refs/cd-merge "$(seed_git merge-tree --write-tree refs/cd-base refs/cd-head)"
cat >"$seed_exec/devenv.local.nix" <<NIX
{ lib, ... }:
{
  cd-pipeline.records.prefix = lib.mkForce "oci:$seed_records";
}
NIX
seed_run_status=0
seed_run=$(cd "$seed_exec" &&
  env -u CI_ENTRY_POINT -u CI_ENVIRONMENT -u CI_BRANCH CD_PIPELINE_SUBSTITUTE=1 \
    "$REAL_DEVENV" shell -- bash -c '
      if [ -x "$DEVENV_PROFILE/bin/skopeo" ]; then
        echo "seed-exec: the shell profile holds skopeo, which resolves to $(command -v skopeo)"
      else
        echo "seed-exec: the shell profile ${DEVENV_PROFILE:-(unset)} holds no skopeo"
      fi
      cd-run ci:acceptance' 2>&1) ||
  seed_run_status=$?
if [ "$status" != 0 ] || [ -z "$seed_paths" ]; then
  case_result="forge-arm --create planned no seed branch to run (exit $status)"
fi
report "forge-arm --create plans a seed branch to run the seeded verbs on"

grep -q '^seed-exec: the shell profile holds skopeo, which resolves to /' <<<"$seed_run" ||
  case_result="the seeded shell's profile holds no skopeo, so on a runner cd-acceptance-diff cannot read or write the acceptance record: $(grep -F 'seed-exec:' <<<"$seed_run" | tr '\n' '|')"
report "the seeded shell's own profile puts skopeo on the PATH"

seed_production=$(jq -r '.files[].path' "$seed_exec/.ci/production-diff.json" 2>/dev/null | paste -sd ' ' -)
if [ ! -e "$seed_exec/.ci/production-diff.json" ]; then
  case_result="the seed's ci:acceptance wrote no .ci/production-diff.json, so the shipped classifier never judged the seed's paths"
elif [ -n "$seed_production" ] && ! jq -e '.tasks | has("ci:acceptance:substitute-run")' >/dev/null 2>&1 <<<"$spec_reach_tasks"; then
  case_result="with no freeze manifest on main the shipped defaults classify $seed_production as production, and the seed sets no cd-pipeline.coverage.run, so ci:acceptance:spec-reach stops the seed pull request with exit 2"
fi
report "the shipped classifier finds no production path on the seed branch that lacks a coverage plan"

[ "$seed_run_status" = 0 ] ||
  case_result="the seed's ci:acceptance exits $seed_run_status where the seed pull request runs it: $(tail -n 15 <<<"$seed_run" | tr '\n' '|')"
[ -n "$case_result" ] || [ -n "$(find "$seed_records" -name index.json 2>/dev/null)" ] ||
  case_result="the seed's ci:acceptance passed but published no record into the oci: layout at $seed_records"
report "the seed's ci:acceptance passes as the seed pull request runs it, and publishes the first record"

python_exec=$workdir/python-exec
python_records=$workdir/python-records
rm -rf "$python_exec" "$python_records"
mkdir -p "$python_exec"
python_git() { git -C "$python_exec" -c user.name=t -c user.email=t@example.com "$@"; }
python_git init -q -b main
cp "$python_seed_nix" "$python_exec/devenv.nix"
cp "$seed_eval/devenv.yaml" "$python_exec/devenv.yaml"
cp --no-preserve=mode "$CD_SOURCE/devenv.lock" "$python_exec/devenv.lock"
printf 'def add(a, b):\n    return a + b\n' >"$python_exec/app.py"
printf 'from app import add\n\n\ndef test_add():\n    assert add(1, 2) == 3\n' >"$python_exec/test_app.py"
python_git add -A
python_git commit -q -m 'main with the pytest seed merged'
printf 'def add(a, b):\n    return a + b\n\n\ndef sub(a, b):\n    return a - b\n' >"$python_exec/app.py"
printf 'from app import add, sub\n\n\ndef test_add():\n    assert add(1, 2) == 3\n\n\ndef test_sub():\n    assert sub(3, 2) == 1\n' >"$python_exec/test_app.py"
python_git add -A
python_git commit -q -m 'a pull request that changes production code'
python_git update-ref refs/cd-base main~1
python_git update-ref refs/cd-head main
python_git update-ref refs/cd-merge "$(python_git merge-tree --write-tree refs/cd-base refs/cd-head)"
cat >"$python_exec/devenv.local.nix" <<NIX
{ lib, ... }:
{
  cd-pipeline.records.prefix = lib.mkForce "oci:$python_records";
}
NIX
python_run_status=0
python_run=$(cd "$python_exec" &&
  env -u CI_ENTRY_POINT -u CI_ENVIRONMENT -u CI_BRANCH CD_PIPELINE_SUBSTITUTE=1 \
    "$REAL_DEVENV" shell -- cd-run ci:acceptance 2>&1) ||
  python_run_status=$?
if [ "$(jq -r '.files[].path' "$python_exec/.ci/production-diff.json" 2>/dev/null | grep -cx app.py)" != 1 ]; then
  case_result="the pull request's ci:acceptance classified no change to app.py as production, so spec reach judged nothing: $(tail -n 15 <<<"$python_run" | tr '\n' '|')"
elif [ ! -s "$python_exec/.ci/coverage.info" ]; then
  case_result="the pytest seed's substitute run wrote no .ci/coverage.info for spec reach to read: $(tail -n 15 <<<"$python_run" | tr '\n' '|')"
elif [ "$python_run_status" != 0 ]; then
  case_result="ci:acceptance on a pull request that changes production code reached by the pytest suite exits $python_run_status: $(tail -n 15 <<<"$python_run" | tr '\n' '|')"
fi
report "on a repo seeded with its pytest suite, a pull request that changes production code the tests reach passes ci:acceptance, spec reach included"

finish
