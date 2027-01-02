#!/usr/bin/env bash
# inputs: forgejo/forge-arm-test-setup.sh forgejo/forge-arm.sh forgejo/forge-ops/forge-arm.yml nix/forge-callers.nix .cd/workflows
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1
# shellcheck source=forgejo/forge-arm-test-setup.sh
. forgejo/forge-arm-test-setup.sh

seed_armed
store "$MERGE_REQUEST" "$(hand_written merge-request)"
store "$MAIN_CALLER" "$(hand_written main)"
touch "$FORGE/as-cd"
output=$(run_script rob/continuous-delivery)
status=$?
rm -f "$FORGE/as-cd"
expect exit 0 &&
  expect says "file $MERGE_REQUEST: left as it is" &&
  expect says "file $MAIN_CALLER: left as it is" &&
  expect not-says "replaced in the seed pull request" &&
  expect no-writes
report "the hand-written workflows of the repository the reusable workflows come from are left as they are"

seed_armed
store "$GATE" 'name: an-older-gate'
output=$(PIPELINE_TOKEN_VALUE=$'a-pipeline\ntoken' run_script rob/target)
status=$?
expect exit 2 &&
  expect says "the cd-pipeline token holds a line break" &&
  expect no-calls
report "a pipeline token with a line break is refused before any call"

seed_armed
rm -f "$FORGE/files/${GATE//\//%}"
cp -r "$FORGE/files" "$FORGE/branch-files"
echo 'stale' | base64 -w0 >"$FORGE/branch-files/stale.txt"
output=$(run_script rob/target)
status=$?
close_pulls_of_queued_branch_deletes_after_the_run
expect exit 0 &&
  expect seed-pull-open &&
  expect not-called "DELETE /repos/rob/target/branches/forge-arm-seed" &&
  expect before "PATCH /repos/rob/target/branches/forge-arm-seed@POST /repos/rob/target/branches" &&
  expect before "DELETE /repos/rob/target/branches/forge-arm-seed-retired@POST /repos/rob/target/branches" &&
  expect before "POST /repos/rob/target/branches@POST /repos/rob/target/pulls" &&
  expect file-absent stale.txt &&
  expect says "left over from a closed pull request" &&
  expect says "seed pull request #7: opened"
report "a seed branch with no open pull request is made again from main, and no queued branch delete closes the new seed pull request"

seed_armed
rm -f "$FORGE/files/${GATE//\//%}"
cp -r "$FORGE/files" "$FORGE/branch-files"
mkdir -p "$FORGE/renamed/forge-arm-seed-retired"
output=$(run_script rob/target)
status=$?
close_pulls_of_queued_branch_deletes_after_the_run
expect exit 0 &&
  expect before "DELETE /repos/rob/target/branches/forge-arm-seed-retired@PATCH /repos/rob/target/branches/forge-arm-seed" &&
  expect says "seed pull request #7: opened" &&
  expect seed-pull-open
report "a retired seed branch that an interrupted run left is removed before the leftover seed branch takes its name"

seed_armed
cp -r "$FORGE/files" "$FORGE/branch-files"
echo '[{"number":4,"html_url":"https://forge.example/rob/target/pulls/4","user":{"login":"cd-pipeline"},"head":{"ref":"forge-arm-seed"}}]' >"$FORGE/pulls"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "rob/target is armed" &&
  expect setup-ran "rob/target"
report "once main carries the seed, the next run applies the protection through forge-setup.sh"

seed_armed
output=$(REGISTRY_KEY_VALUE=$REGISTRY_B64 run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect no-secret-writes &&
  expect off-argv "$REGISTRY_B64" &&
  expect silent "$REGISTRY_B64" &&
  expect says "rob/target is armed"
report "a REGISTRY_KEY_VALUE in the environment is ignored: the run sets no Actions secret"

seed_armed
template=$PWD/$TEMPLATE
placeholders=$(grep -oE 'REPLACE-WITH-[A-Z-]+' "$template" | sort | tr '\n' ' ')
[ "$placeholders" = "REPLACE-WITH-AUDIENCE " ] ||
  case_result="expected exactly the placeholder REPLACE-WITH-AUDIENCE, got: $placeholders"
output=$(grep -c 'REPLACE-WITH' "$template")
[ -n "$case_result" ] || [ "$output" = 1 ] || case_result="expected one placeholder line, got $output"
[ -n "$case_result" ] || grep -qE '^ +ref: refs/tags/stable$' "$template" ||
  case_result="expected the checkout ref to be refs/tags/stable"
report "the workflow template holds one placeholder and checks out the stable tag"

output=$(yq -o=json '.' "$template")
status=$?
check=$(jq -r '.jobs.arm.steps[0].run // ""' <<<"$output")
check_input() {
  local out
  out=$(mktemp)
  INPUT=$1 GITHUB_OUTPUT=$out bash -c "$check" >/dev/null 2>&1 || {
    rm -f "$out"
    return 1
  }
  sed -n 's/^repo=//p' "$out"
  rm -f "$out"
}
if [ "$status" -ne 0 ]; then
  case_result="the template is not YAML"
elif [ "$(jq -r '.jobs.arm.steps[0].shell // ""' <<<"$output")" != bash ]; then
  case_result="expected the first step to check the repo input with shell: bash, not the devenv shell"
elif ! jq -e '.jobs.arm.steps[0] | (.uses == null) and (.env.INPUT == "${{ inputs.repo }}")' <<<"$output" >/dev/null; then
  case_result="expected the first step to be the repo input check"
elif [ "$(check_input bearings-board)" != rob/bearings-board ]; then
  case_result="expected the bare name bearings-board to pass as rob/bearings-board"
elif [ "$(check_input rob/x)" != rob/x ]; then
  case_result="expected rob/x to pass as it is"
elif [ "$(check_input 'a, rob/b  c')" != 'rob/a rob/b rob/c' ]; then
  case_result="expected 'a, rob/b  c' to pass as rob/a rob/b rob/c"
elif [ "$(check_input all)" != all ]; then
  case_result="expected all to pass as all"
elif check_input 'a other/x' >/dev/null || check_input ' , ' >/dev/null || check_input '*' >/dev/null; then
  case_result="expected a list holding other/x, a list of only separators and the glob * to be refused"
elif check_input other/x >/dev/null || check_input a/b/c >/dev/null || check_input rob/a/b >/dev/null || check_input '' >/dev/null; then
  case_result="expected other/x, a/b/c, rob/a/b and an empty input to be refused"
elif ! grep -qF "repo must be rob/<name> or <name>; got 'other/x'" <<<"$(INPUT=other/x GITHUB_OUTPUT=/dev/null bash -c "$check" 2>&1)"; then
  case_result="expected the refusal to say what to type"
elif ! jq -e '[.jobs.arm.steps[] | select(.env.REPO != null)] | length > 0 and all(.env.REPO == "${{ steps.check.outputs.repo }}")' <<<"$output" >/dev/null; then
  case_result="expected the arm step to take REPO from the check step"
fi
report "the workflow template checks the repo input first, without devenv: a bare name is taken as rob/<name>, a list split by spaces or commas and all pass, and any other owner is refused"

output=$(yq -o=json '.' "$template")
if [ "$(jq -r '.jobs.arm.if' <<<"$output")" != "github.actor == 'rob'" ]; then
  case_result="expected the job to run only for the actor rob"
elif [ "$(jq -r '.on | keys | join(",")' <<<"$output")" != "workflow_dispatch" ]; then
  case_result="expected the template to run on workflow_dispatch only"
elif jq -e '[.jobs.arm.steps[] | .run // "" | contains("${{")] | any' <<<"$output" >/dev/null; then
  case_result="expected no run: block to hold an expression, so that every input reaches the shell through env:"
elif ! jq -e '.jobs.arm.steps[-1] | .if == "always()" and (.run | contains("--unset-all http.extraHeader"))' <<<"$output" >/dev/null; then
  case_result="expected the last step to remove the JWT header whatever happened before"
fi
report "the workflow template runs for rob only, keeps inputs out of the shell text and drops the JWT last"

output=$(yq -o=json '.' "$template")
if ! jq -e '(.on.workflow_dispatch.inputs // {}) | length > 0 and all(.[]; (.type // "") != "")' <<<"$output" >/dev/null; then
  case_result="expected every workflow_dispatch input to carry a non-empty type, which Forgejo needs to render the Run workflow form"
fi
report "every workflow_dispatch input in the template has a type"

output=$(yq -o=json '.' "$template")
arm_run=$(jq -r '.jobs.arm.steps[] | select(.env.REPO != null) | .run' <<<"$output")
create_dir=$(mktemp -d)
mkdir -p "$create_dir/forgejo" "$create_dir/bin"
printf '%s\n' 'printf "%s\n" "$*"' >"$create_dir/forgejo/forge-arm-batch.sh"
printf '%s\n' '#!/usr/bin/env bash' 'case "$*" in *extraHeader*) echo "Authorization: Bearer stub" ;; *) echo 0000 ;; esac' >"$create_dir/bin/git"
chmod +x "$create_dir/bin/git"
create_args() {
  (cd "$create_dir" && PATH="$create_dir/bin:$PATH" REPO=${2:-rob/target} ENVIRONMENT_TAG='' CREATE=$1 bash -c "$arm_run" | tail -n 1)
}
if ! jq -e '.on.workflow_dispatch.inputs.create | .type == "boolean" and .default == false' <<<"$output" >/dev/null; then
  case_result="expected a boolean input create that defaults to false"
elif [ "$(jq -r '.jobs.arm.steps[] | select(.env.REPO != null) | .env.CREATE' <<<"$output")" != '${{ inputs.create }}' ]; then
  case_result="expected the arm step to take CREATE from inputs.create"
elif [ "$(create_args true)" != "--create rob/target" ]; then
  case_result="expected create=true to pass --create, got: $(create_args true)"
elif [ "$(create_args false)" != "rob/target" ]; then
  case_result="expected create=false to pass no --create, got: $(create_args false)"
elif [ "$(create_args false 'rob/a rob/b')" != "rob/a rob/b" ]; then
  case_result="expected the arm step to hand each repository of the checked list to forge-arm-batch.sh, got: $(create_args false 'rob/a rob/b')"
fi
rm -r -- "$create_dir"
report "the workflow template passes --create only when the create box is ticked"

seed_armed
output=$(run_script --agent-user claude-bot --environment-tag stable,prod --environment-tag qa rob/target)
status=$?
expect exit 0 &&
  expect setup-ran "--agent-user claude-bot" &&
  expect setup-ran "--environment-tag stable,prod" &&
  expect setup-ran "--environment-tag qa"
report "agent user and environment tags reach forge-setup.sh"

seed_armed
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect setup-ran "--agent-user rob-bot"
report "with no --agent-user and no AGENT_USER, forge-setup.sh makes rob-bot a write collaborator"

seed_armed
output=$(run_script --agent-user claude-bot rob/target)
status=$?
if expect exit 0 && expect setup-ran "--agent-user claude-bot" && grep -qF -- "--agent-user rob-bot" "$FORGE/setup"; then
  case_result="expected --agent-user claude-bot to replace rob-bot, not join it"
fi
report "--agent-user names the bot in place of rob-bot"

seed
output=$(run_script rob/missing)
status=$?
expect exit 1 &&
  expect says "pass --create" &&
  expect no-writes &&
  expect setup-not-run
report "a missing repository without --create is refused before any write"

seed_armed
output=$(PIPELINE_TOKEN_VALUE=an-admin-token run_script rob/target)
status=$?
expect exit 2 &&
  expect says "pipeline's token must never be the repo-admin token" &&
  expect no-calls &&
  expect setup-not-run
report "the admin token equal to the cd-pipeline token is refused before any call"

seed_armed
output=$(env CD_PIPELINE_TOKEN=an-admin-token PATH="$stub:$PATH" FORGE_SETUP="$stub/forge-setup.sh" \
  FORGE_ADMIN_TOKEN=an-admin-token PIPELINE_TOKEN_VALUE=other bash "$SCRIPT_UNDER_TEST" rob/target 2>&1)
status=$?
expect exit 2 &&
  expect says "equals CD_PIPELINE_TOKEN" &&
  expect setup-not-run
report "an admin token that is the CD_PIPELINE_TOKEN in the environment is refused"

seed_armed
output=$(FORGE_ADMIN_TOKEN='' run_script rob/target)
status=$?
expect exit 2 &&
  expect says "the admin token is empty" &&
  expect no-calls
report "no admin token is refused"

seed_armed
output=$(PIPELINE_TOKEN_VALUE='' run_script rob/target)
status=$?
expect exit 2 &&
  expect says "the cd-pipeline token is empty" &&
  expect no-calls
report "no cd-pipeline token is refused"

seed_armed
output=$(run_script not-a-repo)
status=$?
expect exit 1 &&
  expect says "is not an owner/name" &&
  expect no-calls
report "a name that is not owner/name is refused"

seed
output=$(run_script rob/target rob/other)
status=$?
expect exit 2 &&
  expect says "arms one" &&
  expect no-calls
report "two repositories are refused"

seed_armed
echo 3 >"$FORGE/setup-exit"
output=$(run_script rob/target)
status=$?
expect exit 3 &&
  expect silent "is armed"
report "a red forge-setup.sh stops the run before the armed line"

seed_armed
rm -f "$FORGE/files/${GATE//\//%}"
echo 3 >"$FORGE/setup-exit"
output=$(run_script rob/target)
status=$?
expect exit 3 &&
  expect silent "seed pull request #" &&
  expect main-unwritten &&
  expect setup-ran "rob/target" &&
  expect not-called "POST /repos/rob/target/pulls"
report "a red forge-setup.sh stops the run before the seed pull request opens, so a protection that cannot be applied never leaves a pull request that cannot merge"

PREFIX=europe-west1-docker.pkg.dev/ai-ci-pipeline

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline = {
    # records.prefix = \"$PREFIX/old\";
    records.prefix = \"$PREFIX\";
    records.namespace = \"target\";
  };
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file devenv.nix: records config left as it is (records.prefix $PREFIX, records.namespace target)" &&
  expect silent "WARNING" &&
  expect says "is armed"
report "an existing devenv.nix that names the shared records prefix and a namespace is left as it is, and a commented-out prefix is not read"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records = {
    prefix = \"$PREFIX\";
    namespace = \"target\";
  };
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "records.namespace target)" &&
  expect says "is armed"
report "the records config is read from a records attribute set as well as from dotted names"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records.prefix = \"$PREFIX/target\";
}"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. devenv.nix on rob/target sets cd-pipeline.records.prefix to \"$PREFIX/target\"" &&
  expect says "cd-pipeline.records.prefix = \"$PREFIX\";" &&
  expect says "cd-pipeline.records.namespace = \"target\";" &&
  expect setup-not-run &&
  expect main-unwritten &&
  expect not-called "POST /repos/rob/target/pulls"
report "an existing devenv.nix whose records prefix names a path under the shared prefix is refused with the two lines to set, before forge-setup runs"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline = {
    consumerKind = \"flake-package\";
    records.prefix = \"$PREFIX/target\";
  };
}"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "inside its cd-pipeline attribute set" &&
  expect says "records.prefix = \"$PREFIX\";" &&
  expect says "records.namespace = \"target\";" &&
  expect not-says "cd-pipeline.records.prefix = \"$PREFIX\";" &&
  expect setup-not-run
report "a refused prefix written inside a cd-pipeline attribute set gets the two lines in that form, so pasting them in its place evaluates"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records = {
    prefix = \"$PREFIX/target\";
  };
}"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "inside its records attribute set" &&
  expect says "prefix = \"$PREFIX\";" &&
  expect says "namespace = \"target\";" &&
  expect not-says "records.prefix = \"$PREFIX\";" &&
  expect setup-not-run
report "a refused prefix written inside a records attribute set gets the two lines in that form"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline = {
    records.prefix = \"$PREFIX\";
  };
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "records.namespace = \"target\";" &&
  expect not-says "cd-pipeline.records.namespace = \"target\";" &&
  expect says "is armed"
report "the missing-namespace warning prints the namespace line in the form the file uses"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records.prefix = \"$PREFIX\";
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "WARNING: devenv.nix on rob/target sets cd-pipeline.records.prefix to the shared prefix $PREFIX and no cd-pipeline.records.namespace" &&
  expect says "cd-pipeline.records.namespace = \"target\";" &&
  expect says "is armed"
report "an existing devenv.nix on the shared prefix with no namespace is armed with a warning that names the namespace line"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records.prefix = \"europe-docker.pkg.dev/another-project/records\";
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file devenv.nix: records config left as it is (records.prefix europe-docker.pkg.dev/another-project/records, outside the shared registry)" &&
  expect silent "WARNING" &&
  expect says "is armed"
report "a records prefix outside the shared registry is the adopter's own, and is left as it is"

seed_armed
store devenv.nix "{ config, ... }: {
  cd-pipeline.records.prefix = config.my.prefix;
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "WARNING: this run could not read a literal cd-pipeline.records.prefix from devenv.nix on rob/target" &&
  expect says "cd-pipeline.records.prefix = \"$PREFIX\";" &&
  expect says "is armed"
report "a records prefix this run cannot read as a literal is armed with a warning, not refused"

seed_armed
store devenv.nix "{ ... }: {
  /* cd-pipeline.records.prefix = \"$PREFIX/old\"; */
  cd-pipeline.records.prefix = \"$PREFIX\";
  cd-pipeline.records.namespace = \"target\";
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect silent "REFUSED" &&
  expect says "records.namespace target)" &&
  expect says "is armed"
report "a prefix inside a block comment is not read"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records = {prefix = \"$PREFIX/target\";};
}"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "sets cd-pipeline.records.prefix to \"$PREFIX/target\"" &&
  expect setup-not-run
report "a refused prefix right after the opening brace of a records attribute set is read"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records = {
    extra = { a = 1; };
    prefix = \"$PREFIX/target\";
  };
}"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "sets cd-pipeline.records.prefix to \"$PREFIX/target\"" &&
  expect setup-not-run
report "a refused prefix after a nested attribute set inside the records attribute set is read"

seed_armed
store devenv.nix "{ lib, ... }: {
  cd-pipeline.records.prefix = lib.mkForce \"$PREFIX/target\";
}"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "sets cd-pipeline.records.prefix to \"$PREFIX/target\"" &&
  expect setup-not-run
report "a refused prefix given through lib.mkForce is read"

seed_armed
store devenv.nix "{ ... }: let base = \"$PREFIX\"; in {
  cd-pipeline.records.prefix = \"\${base}/target\";
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "WARNING: this run could not read a literal cd-pipeline.records.prefix" &&
  expect silent "outside the shared registry" &&
  expect says "is armed"
report "an interpolated records prefix is not read as a literal, and gets the warning"

seed_armed
store devenv.nix "{ pkgs, ... }: {
  packages = [ pkgs.skopeo ];
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "WARNING: this run could not read a literal cd-pipeline.records.prefix" &&
  expect says "cd-pipeline.records.prefix = \"$PREFIX\";" &&
  expect says "cd-pipeline.records.namespace = \"target\";" &&
  expect says "is armed"
report "a devenv.nix with no records config gets the warning with both lines as dotted names"

seed_armed
store devenv.nix "{ ... }: { }"
echo 500 >"$FORGE/nix-status"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. reading devenv.nix on rob/target returned HTTP 500." &&
  expect setup-not-run
report "a failed read of devenv.nix is refused, not taken as a file with no records config"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records.prefix = \"$PREFIX\";
}"
touch "$FORGE/as-cd"
output=$(run_script rob/continuous-delivery)
status=$?
rm -f "$FORGE/as-cd"
expect exit 0 &&
  expect says "no namespace, as rob/continuous-delivery keeps" &&
  expect silent "WARNING"
report "rob/continuous-delivery on the shared prefix with no namespace gets no warning"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records.prefix = \"$PREFIX-other/target\";
}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "outside the shared registry" &&
  expect says "is armed"
report "a prefix that only starts with the shared prefix's text is outside it, and is left as it is"

seed_armed
store devenv.nix "{ ... }: {
  cd-pipeline.records.prefix = \"$PREFIX/Target\";
}"
output=$(run_script rob/Target)
status=$?
expect exit 1 &&
  expect says "cd-pipeline.records.namespace = \"target\";" &&
  expect not-says "namespace = \"Target\";"
report "the namespace line names the repository in lower case"

seed_armed
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file devenv.nix: absent on main, so the records config is not checked" &&
  expect says "is armed"
report "a branch with devenv.yaml and no devenv.nix is armed, and says the records config went unchecked"

SECRET_DELETE="DELETE /repos/rob/target/actions/secrets/CD_PIPELINE_TOKEN"

seed_armed
mkdir -p "$FORGE/secrets"
: >"$FORGE/secrets/CD_PIPELINE_TOKEN"
: >"$FORGE/secrets/REGISTRY_KEY_BASE64"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes-except "$SECRET_DELETE" &&
  expect secrets-are "REGISTRY_KEY_BASE64 " &&
  expect says "secret CD_PIPELINE_TOKEN: deleted, since no workflow reads it" &&
  expect silent "secret REGISTRY_KEY_BASE64" &&
  expect admin-only "an-admin-token" &&
  expect says "rob/target is armed"
report "an armed repository that holds the old CD_PIPELINE_TOKEN secret, and no workflow that reads it, loses that secret and keeps every other one"

output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect says "secret CD_PIPELINE_TOKEN: none on rob/target, so there is nothing to delete" &&
  expect secrets-are "REGISTRY_KEY_BASE64 " &&
  expect says "rob/target is armed"
report "a second run finds no CD_PIPELINE_TOKEN secret, says so, and writes nothing"

seed_armed
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect called "GET /repos/rob/target/actions/secrets?limit=50" &&
  expect not-called "$SECRET_DELETE" &&
  expect says "secret CD_PIPELINE_TOKEN: none on rob/target, so there is nothing to delete"
report "a repository with no CD_PIPELINE_TOKEN secret is not an error: the run says it found none and deletes nothing"

seed_armed
mkdir -p "$FORGE/secrets"
: >"$FORGE/secrets/CD_PIPELINE_TOKEN"
store .forgejo/workflows/deploy.yml "$(printf 'name: deploy\non: push\njobs:\n  deploy:\n    runs-on: docker\n    env:\n      FJ_TOKEN: ${{ secrets.CD_PIPELINE_TOKEN }}\n    steps:\n      - run: cd-run ci:deploy\n')"
store .github/workflows/legacy.yaml "$(printf 'on: push\njobs:\n  a:\n    runs-on: docker\n    steps:\n      - run: echo "${{secrets.CD_PIPELINE_TOKEN}}" >/dev/null\n')"
store .forgejo/workflows/other.yml "$(printf 'on: push\njobs:\n  a:\n    runs-on: docker\n    steps:\n      - run: cd-forge-secret FJ_TOKEN "$CD_PIPELINE_TOKEN_SECRET" -- true\n      - run: echo ${{ secrets.CD_PIPELINE_TOKEN_OLD }}\n')"
store docs/CD_PIPELINE_TOKEN.md 'secrets.CD_PIPELINE_TOKEN is read nowhere'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect not-called "$SECRET_DELETE" &&
  expect secrets-are "CD_PIPELINE_TOKEN " &&
  expect says "secret CD_PIPELINE_TOKEN: kept, because a workflow still reads secrets.CD_PIPELINE_TOKEN: .forgejo/workflows/deploy.yml on main, .github/workflows/legacy.yaml on main. Run this command again once none reads it" &&
  expect silent "other.yml" &&
  expect silent "docs/CD_PIPELINE_TOKEN.md" &&
  expect says "rob/target is armed"
report "the CD_PIPELINE_TOKEN secret is kept while a workflow on main reads it, and the run names each such file and no other"

seed_armed
mkdir -p "$FORGE/secrets"
: >"$FORGE/secrets/CD_PIPELINE_TOKEN"
store .forgejo/workflows/other.yml "$(printf 'on: push\njobs:\n  a:\n    runs-on: docker\n    steps:\n      - run: cd-forge-secret FJ_TOKEN "$CD_PIPELINE_TOKEN_SECRET" -- true\n      - run: echo ${{ secrets.CD_PIPELINE_TOKEN_OLD }} ${{ vars.secrets.CD_PIPELINE_TOKEN }}\n')"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes-except "$SECRET_DELETE" &&
  expect secrets-are ""
report "a workflow that names CD_PIPELINE_TOKEN only inside a longer name does not keep the secret"

seed
: >"$FORGE/repo"
store README.md '# target'
mkdir -p "$FORGE/secrets"
: >"$FORGE/secrets/CD_PIPELINE_TOKEN"
jq '.callers["merge-request.yml"].secrets = {"CD_PIPELINE_TOKEN": "${{ secrets.CD_PIPELINE_TOKEN }}"}' "$CD_CALLER_MANIFEST" >"$FORGE/seed-manifest"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect not-called "$SECRET_DELETE" &&
  expect secrets-are "CD_PIPELINE_TOKEN " &&
  expect file-holds "$MERGE_REQUEST=CD_PIPELINE_TOKEN: \${{ secrets.CD_PIPELINE_TOKEN }}" &&
  expect says "secret CD_PIPELINE_TOKEN: kept, because a workflow still reads secrets.CD_PIPELINE_TOKEN: $MERGE_REQUEST in the seed pull request."
report "the CD_PIPELINE_TOKEN secret is kept while a caller the seed pull request carries reads it"

seed_armed
mkdir -p "$FORGE/secrets"
: >"$FORGE/secrets/CD_PIPELINE_TOKEN"
echo 403 >"$FORGE/delete-status"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. deleting the CD_PIPELINE_TOKEN secret of rob/target returned HTTP 403." &&
  expect setup-not-run &&
  expect silent "is armed"
report "a refused delete of the CD_PIPELINE_TOKEN secret stops the run before forge-setup.sh"

seed_armed
echo 403 >"$FORGE/delete-status"
: >"$FORGE/secrets-list-forbidden"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. listing the Actions secrets of rob/target returned HTTP 403." &&
  expect setup-not-run
report "a refused list of the Actions secrets stops the run before forge-setup.sh"

seed_armed
output=$(run_script --help)
status=$?
expect exit 0 &&
  expect says "usage: forgejo/forge-arm.sh" &&
  expect says "write:repository" &&
  expect says "and write:issue" &&
  expect no-calls
report "--help prints usage and calls nothing"

finish
