#!/usr/bin/env bash
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1
# shellcheck source=forgejo/forge-arm-test-setup.sh
. forgejo/forge-arm-test-setup.sh

ref_home=$workdir/ref-home
ref_bare=$workdir/ref-cd.git
ref_stub=$workdir/ref-stub-flake
mkdir -p "$ref_home" "$ref_stub/src/modules"
echo '{ outputs = _: {}; }' >"$ref_stub/flake.nix"
echo '{ outputs = _: {}; }' >"$ref_stub/src/modules/flake.nix"
git -C "$ref_stub" init -q
git -C "$ref_stub" -c user.name=t -c user.email=t@example.com add -A
git -C "$ref_stub" -c user.name=t -c user.email=t@example.com commit -q -m stub
git clone -q --bare "$src" "$ref_bare"
ref_sha=$(git -C "$ref_bare" rev-parse HEAD)
for branch in my-branch other 'feat#1'; do
  git -C "$ref_bare" branch "$branch" "$ref_sha"
done
git -C "$ref_bare" update-ref refs/heads/other-qualified "$ref_sha"
git -C "$ref_bare" tag v9.9.9 "$ref_sha"

ref_shape() {
  local given=$1 want=$2 name=$3 seed_dir=$workdir/ref-seed locked
  seed_armed
  rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock" "$FORGE/seed-devenv.yaml" "$seed_dir"
  output=$(CD_PIPELINE_REF=$given run_script rob/target)
  status=$?
  if [ "$want" = refuse ]; then
    expect exit 1 &&
      expect says "REFUSED" &&
      expect no-writes &&
      expect setup-not-run
    [ -n "$case_result" ] || [ ! -e "$FORGE/seed-devenv.yaml" ] ||
      case_result="a refused ref still reached devenv update"
    report "CD_PIPELINE_REF $name is refused before seeding"
    return
  fi
  expect exit 0 &&
    expect file-holds "devenv.yaml=?$want" || {
      report "CD_PIPELINE_REF $name seeds"
      return
    }
  mkdir -p "$seed_dir"
  cp "$FORGE/seed-devenv.nix" "$seed_dir/devenv.nix"
  sed -e "s|url: git+https://forge.example/rob/continuous-delivery?|url: git+file://$ref_bare?|" \
    -e "s|url: github:cachix/devenv-nixpkgs/rolling|url: git+file://$ref_stub|" \
    -e "s|url: github:cachix/devenv?dir=src/modules|url: git+file://$ref_stub?dir=src/modules|" \
    "$FORGE/seed-devenv.yaml" >"$seed_dir/devenv.yaml"
  git -C "$seed_dir" init -q
  if ! (cd "$seed_dir" && env HOME="$ref_home" XDG_CACHE_HOME="$ref_home/cache" XDG_DATA_HOME="$ref_home/data" \
    XDG_CONFIG_HOME="$ref_home/config" NIX_CACHE_HOME="$ref_home/cache" "$REAL_DEVENV" update >"$workdir/ref-update.log" 2>&1); then
    case_result="forge-arm seeded ref $want but the real devenv update rejects it: $(grep -v '^$' "$workdir/ref-update.log" | tail -n 4 | tr '\n' '|')"
  else
    locked=$(jq -r '.nodes["cd-pipeline"].original | if .rev then "rev=\(.rev)" else "ref=\(.ref)" end' "$seed_dir/devenv.lock" 2>/dev/null)
    [ "$locked" = "$want" ] ||
      case_result="the real devenv update locked cd-pipeline at '$locked', not $want"
  fi
  report "CD_PIPELINE_REF $name locks under the real devenv update at $want"
}

ref_shape v9.9.9 ref=refs/tags/v9.9.9 "a tag"
ref_shape my-branch ref=refs/heads/my-branch "a branch"
ref_shape refs/heads/other-qualified ref=refs/heads/other-qualified "a refs/ name"
ref_shape "$ref_sha" "rev=$ref_sha" "a full commit sha"
ref_shape "  my-branch " ref=refs/heads/my-branch "a padded branch"
ref_shape "my branch" refuse "a ref with an inner space"
ref_shape 'feat#1' refuse "a ref with a #"
ref_shape 'feat?x' refuse "a ref with a ?"

seed_armed
rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes-except "$(printf '%s\n' 'POST /repos/rob/target/branches' 'POST /repos/rob/target/contents/devenv.nix' 'POST /repos/rob/target/contents/devenv.lock' 'POST /repos/rob/target/contents/devenv.yaml' 'POST /repos/rob/target/pulls')" &&
  expect file-is "$MERGE_REQUEST=$(armed_caller merge-request)"
report "the devenv seed on top of an armed repository is one branch, three files and one pull request, and the merge-request workflow is untouched"

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
store .gitignore $'node_modules/\nbuild'
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file .gitignore: left alone on main" &&
  expect not-called "PUT /repos/rob/target/contents/.gitignore" &&
  expect not-called "POST /repos/rob/target/contents/.gitignore" &&
  expect not-called "GET /repos/rob/target/contents/.gitignore?ref=main"
report "an existing .gitignore is left alone, because its default classification is production and the seed pull request would owe it a coverage record"

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
cp -r "$FORGE/files" "$FORGE/branch-files"
printf '%s' $'.devenv/\n' | base64 -w0 >"$FORGE/branch-files/.gitignore"
echo '[{"number":4,"html_url":"https://forge.example/rob/target/pulls/4","user":{"login":"cd-pipeline"},"head":{"ref":"forge-arm-seed"}}]' >"$FORGE/pulls"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect called "DELETE /repos/rob/target/contents/.gitignore" &&
  expect file-absent ".gitignore" &&
  expect main-unwritten
report "an open seed pull request that an earlier run gave a .gitignore line loses it when main has no .gitignore"

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
store .gitignore $'node_modules/\nbuild'
cp -r "$FORGE/files" "$FORGE/branch-files"
printf '%s' $'node_modules/\nbuild\n.devenv/\n' | base64 -w0 >"$FORGE/branch-files/.gitignore"
echo '[{"number":4,"html_url":"https://forge.example/rob/target/pulls/4","user":{"login":"cd-pipeline"},"head":{"ref":"forge-arm-seed"}}]' >"$FORGE/pulls"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect called "PUT /repos/rob/target/contents/.gitignore" &&
  expect file-is $'.gitignore=node_modules/\nbuild' &&
  expect not-called "DELETE /repos/rob/target/contents/.gitignore"
report "an open seed pull request that an earlier run gave a .devenv/ line goes back to the .gitignore main holds"

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
cp -r "$FORGE/files" "$FORGE/branch-files"
printf '%s' $'my own\n' | base64 -w0 >"$FORGE/branch-files/.gitignore"
echo '[{"number":4,"html_url":"https://forge.example/rob/target/pulls/4","user":{"login":"cd-pipeline"},"head":{"ref":"forge-arm-seed"}}]' >"$FORGE/pulls"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file .gitignore: differs from main on forge-arm-seed" &&
  expect not-called "DELETE /repos/rob/target/contents/.gitignore" &&
  expect not-called "PUT /repos/rob/target/contents/.gitignore" &&
  expect file-is $'.gitignore=my own'
report "a .gitignore on the seed branch that no earlier run wrote is left alone, and the run says so"

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
store devenv.nix '{ my = "own"; }'
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. devenv.nix on rob/target holds content this run did not write" &&
  expect no-writes &&
  expect setup-not-run
report "a devenv.nix with no devenv.yaml beside it is not overwritten"

for pin in "refs/tags/$MIN_PIN" "refs/tags/$AFTER_MIN_PIN" refs/tags/v2.0.0 refs/tags/v10.0.0 refs/tags/stable; do
  seed_armed
  store devenv.yaml "$(devenv_yaml "$pin")"
  output=$(run_script rob/target)
  status=$?
  expect exit 0 &&
    expect no-writes &&
    expect devenv-not-run &&
    expect says "file devenv.yaml: left as it is" &&
    expect says "file devenv.lock: left as it is (cd-pipeline locked at $REV, $MIN_PIN or later, so it holds every callee the callers need)" &&
    expect called "GET /repos/rob/continuous-delivery/compare/$REV...$MIN_PIN" &&
    expect says "rob/target is armed"
  report "an existing devenv.yaml pinned at $pin is accepted and never rewritten"
done

old_lock() {
  store devenv.yaml "$(devenv_yaml "$1")"
  store devenv.lock "{\"nodes\":{\"cd-pipeline\":{\"locked\":{\"rev\":\"$REV\"}},\"nixpkgs\":{\"locked\":{\"rev\":\"kept\"}}}}"
  echo "$REV" >"$FORGE/old-revs"
}

for gate in missing differs current; do
  seed_armed
  old_lock refs/tags/stable
  case $gate in
    missing)
      rm -f "$FORGE/files/${GATE//\//%}"
      where="missing on main"
      ;;
    differs)
      store "$GATE" 'name: an-older-gate'
      where="calls no reusable workflow on main"
      ;;
  esac
  output=$(run_script rob/target)
  status=$?
  expect exit 0 &&
    expect says "file devenv.lock: locks cd-pipeline at $REV, older than $MIN_PIN" &&
    expect devenv-ran "devenv update cd-pipeline" &&
    expect devenv-ran "XDG_CACHE_HOME=/" &&
    expect says "file devenv.lock: cd-pipeline moves from $REV to $REV2" &&
    expect file-holds "devenv.lock=\"rev\": \"$REV2\"" &&
    expect file-holds "devenv.lock=\"kept\"" &&
    expect main-unwritten &&
    expect pull-holds "older than $MIN_PIN" &&
    expect says "seed pull request #7: opened"
  if [ -z "$case_result" ] && [ "$(cat "$FORGE/update-devenv.yaml")" != "$(devenv_yaml refs/tags/stable)" ]; then
    case_result="expected devenv update to run on the devenv.yaml of main"
  fi
  if [ -z "$case_result" ] && [ "$gate" != current ]; then
    expect file-is-gate "$REV2" &&
      expect says "file $GATE: $where, and a caller of .cd/workflows/gates.yml at $REV2 goes in the seed pull request, not to main: it goes beside the updated devenv.lock"
  fi
  if [ -z "$case_result" ] && [ "$gate" = current ]; then
    expect says "file $GATE: left as it is" &&
      expect file-holds "$GATE=gates.yml@$REV"
  fi
  report "a devenv.lock older than $MIN_PIN under the stable tag moves forward on the seed pull request, and the gate on main ($gate) is not written there"
done

seed_armed
old_lock "refs/tags/$MIN_PIN"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file devenv.yaml: left as it is (cd-pipeline pinned at $MIN_PIN)" &&
  expect file-holds "devenv.lock=\"rev\": \"$REV2\"" &&
  expect main-unwritten
report "a devenv.lock older than $MIN_PIN under a vX.Y.Z pin moves forward on the seed pull request"

seed_armed
old_lock refs/tags/stable
echo "$REV" >"$FORGE/fresh-rev"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. devenv update cd-pipeline locked cd-pipeline at '$REV', which is not $MIN_PIN or later" &&
  expect no-writes &&
  expect setup-not-run
report "a devenv.lock that devenv update leaves older than $MIN_PIN is refused"

seed_armed
old_lock refs/tags/stable
touch "$FORGE/update-fails"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. devenv update cd-pipeline failed on the devenv.lock of rob/target" &&
  expect says "error: cannot fetch the input" &&
  expect no-writes &&
  expect setup-not-run
report "a failed devenv update of an old devenv.lock refuses before any write"

seed_armed
echo 500 >"$FORGE/compare-status"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. comparing cd-pipeline at $REV with $MIN_PIN on rob/continuous-delivery returned HTTP 500." &&
  expect no-writes &&
  expect setup-not-run
report "a failed comparison of the locked rev with $MIN_PIN refuses before any write"

for pin in refs/tags/v1.7.0 refs/tags/v1.2.0 refs/tags/v0.9.9 refs/heads/main abc1234 refs/tags/v1.8.0-rc1; do
  seed_armed
  store devenv.yaml "$(devenv_yaml "$pin")"
  output=$(run_script rob/target)
  status=$?
  expect exit 1 &&
    expect says "REFUSED. devenv.yaml on rob/target" &&
    expect says "This run will not rewrite devenv.yaml" &&
    expect no-writes &&
    expect setup-not-run &&
    expect silent "is armed"
  report "an existing devenv.yaml pinned at $pin is refused and not rewritten"
done

seed_armed
echo "$REV $MIN_PIN" >"$FORGE/releases"
rm -f "$FORGE/files/.forgejo%workflows%$MIN_CALLER.yml"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "file devenv.yaml: left as it is (cd-pipeline pinned at $MIN_PIN)" &&
  expect says "file devenv.lock: left as it is (cd-pipeline locked at $REV, $MIN_PIN or later" &&
  expect not-says "REFUSED" &&
  expect file-holds ".forgejo/workflows/$MIN_CALLER.yml=rob/continuous-delivery/.cd/workflows/$MIN_CALLER.yml@$REV" &&
  expect says "seed pull request #7: opened"
report "an adopter pinned and locked at $MIN_PIN, the oldest release the manifest accepts, is armed with no refusal after its pin is left as it is"

for name in "${REQUIRED_CALLERS[@]}"; do
  older=$(before_release "$(first_release "$name")")

  seed_armed
  store devenv.yaml "$(devenv_yaml refs/tags/stable)"
  printf '%s %s\n%s %s\n' "$REV" "$older" "$REV2" "$MIN_PIN" >"$FORGE/releases"
  rm -f "$FORGE/files/.forgejo%workflows%$name.yml"
  output=$(run_script rob/target)
  status=$?
  expect exit 0 &&
    expect says "file devenv.lock: locks cd-pipeline at $REV, older than $MIN_PIN" &&
    expect says "file devenv.lock: cd-pipeline moves from $REV to $REV2" &&
    expect not-says "file devenv.lock: left as it is" &&
    expect not-says "REFUSED" &&
    expect file-holds "devenv.lock=\"rev\": \"$REV2\"" &&
    expect file-holds ".forgejo/workflows/$name.yml=rob/continuous-delivery/.cd/workflows/$name.yml@$REV2" &&
    expect says "seed pull request #7: opened"
  report "a devenv.lock at $older, before the $name callee, moves to $MIN_PIN or later on the seed pull request and is never accepted first"

  seed_armed
  store devenv.yaml "$(devenv_yaml "refs/tags/$older")"
  echo "$REV $older" >"$FORGE/releases"
  rm -f "$FORGE/files/.forgejo%workflows%$name.yml"
  output=$(run_script rob/target)
  status=$?
  expect exit 1 &&
    expect says "REFUSED. devenv.yaml on rob/target pins cd-pipeline at $older, older than $MIN_PIN" &&
    expect says "move the pin to $MIN_PIN or later" &&
    expect not-says "left as it is" &&
    expect no-writes &&
    expect setup-not-run
  report "a devenv.yaml pinned at $older, before the $name callee, is refused at the start with $MIN_PIN to move to"
done

seed_armed
jq 'del(.callers["gates.yml"]) | .callers[] |= del(.["first-release"])' "$CD_CALLER_MANIFEST" >"$workdir/older-pin-manifest.json"
output=$(CD_CALLER_MANIFEST="$workdir/older-pin-manifest.json" run_script rob/target)
status=$?
expect exit 0 &&
  expect not-says "REFUSED" &&
  expect no-writes &&
  expect says "rob/target is armed"
report "a caller manifest from a pinned module older than this tree, with no gates caller and no first releases, still arms: the callers come from this tree (#1541)"

seed_armed
store devenv.yaml $'inputs:\n  cd-pipeline:\n    url: git+https://forge.example/rob/continuous-delivery?ref=refs/tags/'"$MIN_PIN"$'\n    flake: false\nimports:\n  - ./local\n'
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "does not import cd-pipeline/nix" &&
  expect no-writes &&
  expect setup-not-run
report "an existing devenv.yaml that does not import cd-pipeline/nix is refused"

seed_armed
store devenv.yaml $'imports: [cd-pipeline/nix\n  : :'
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "is not YAML this run can read" &&
  expect no-writes
report "an existing devenv.yaml that is not YAML is refused"

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
touch "$FORGE/branch-denied"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "returned HTTP 403" &&
  expect main-unwritten &&
  expect not-called "POST /repos/rob/target/pulls" &&
  expect setup-ran "rob/target" &&
  expect silent "is armed"
report "a refused write to the seed branch stops the run before any pull request, and main is never written"

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
touch "$FORGE/branch-create-denied"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "creating forge-arm-seed of rob/target returned HTTP 403" &&
  expect not-called "POST /repos/rob/target/pulls" &&
  expect main-unwritten &&
  expect setup-ran "rob/target"
report "a refused branch creation stops the run"

seed_armed
store "$GATE" "$(hand_written gates)"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect pull-lacks 'Re-run forge-ops' &&
  expect says "file $GATE: calls no reusable workflow on main, and a caller of .cd/workflows/gates.yml at $REV goes in the seed pull request, not to main: main holds no devenv.nix yet" &&
  expect called "PUT /repos/rob/target/contents/$GATE" &&
  expect file-is-gate &&
  expect file-lacks "$GATE=steps:" &&
  expect callee-agrees "$GATE" &&
  expect main-unwritten &&
  expect setup-ran "rob/target"
report "a hand-written gates workflow on a main that holds no devenv.nix is replaced on the seed branch by a caller of the reusable gates workflow, not on main"

for ref in "$REV3" v1.9.0; do
  seed_armed
  gate_text=$(printf 'name: gates\non: pull_request\njobs:\n  gates:\n    uses: rob/continuous-delivery/.cd/workflows/gates.yml@%s\n    with:\n      gate-reviewer: a-reviewer-of-our-own\n      runs-on: our-own-runner\n' "$ref")
  store "$GATE" "$gate_text"
  output=$(run_script rob/target)
  status=$?
  expect exit 0 &&
    expect no-writes &&
    expect says "file $GATE: left as it is" &&
    expect says "rob/target is armed" &&
    expect silent "seed pull request"
  if [ -z "$case_result" ] && [ "$(base64 -d <"$FORGE/files/${GATE//\//%}")" != "$gate_text" ]; then
    case_result="expected the gates caller on main to keep its own reviewer, runner and ref"
  fi
  report "a gates caller at $ref, with a reviewer and runner of its own, is left as it is on main"
done

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
touch "$FORGE/update-fails"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "REFUSED. devenv update failed on the seed" &&
  expect says "cannot fetch the input" &&
  expect no-writes &&
  expect setup-not-run
report "a failed devenv update opens no branch and no pull request"

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
touch "$FORGE/verify-fails"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "does not give the acknowledgement-gate profile cd-acknowledgement-gate" &&
  expect says "Profile 'acknowledgement-gate' not found" &&
  expect no-writes &&
  expect setup-not-run
report "a seed whose profile does not resolve opens no branch and no pull request"

SHA40=$(git -C "$src" rev-parse HEAD)
for pin in "my-branch:ref=refs/heads/my-branch" "v9.9.9:ref=refs/tags/v9.9.9" "$SHA40:rev=$SHA40" "refs/heads/other:ref=refs/heads/other"; do
  seed_armed
  rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock"
  output=$(CD_PIPELINE_REF=${pin%%:*} run_script rob/target)
  status=$?
  expect exit 0 &&
    expect says "cd-pipeline pinned at ${pin%%:*}" &&
    expect file-holds "devenv.yaml=?${pin#*:}"
  report "CD_PIPELINE_REF ${pin%%:*} pins cd-pipeline at ${pin#*:}"
done

seed_armed
rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock"
git -C "$src" tag -d "$TAG" >/dev/null
output=$(CD_PIPELINE_REF=my-branch run_script rob/target)
status=$?
expect exit 0 &&
  expect file-holds "devenv.yaml=?ref=refs/heads/my-branch"
report "CD_PIPELINE_REF needs no release tag on the checkout"
git -C "$src" tag "$TAG"

seed_armed
rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock"
output=$(CD_PIPELINE_REF="  my-branch " run_script rob/target)
status=$?
expect exit 0 &&
  expect file-holds "devenv.yaml=?ref=refs/heads/my-branch"
report "CD_PIPELINE_REF with leading and trailing space is trimmed"

seed_armed
rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock"
output=$(CD_PIPELINE_REF="my branch" run_script rob/target)
status=$?
expect exit 1 &&
  expect says "contains whitespace" &&
  expect no-writes &&
  expect setup-not-run
report "CD_PIPELINE_REF with an inner space is refused"

seed_armed
rm -rf "$FORGE/files/devenv.yaml" "$FORGE/files/devenv.lock"
output=$(CD_PIPELINE_REF="   " run_script rob/target)
status=$?
expect exit 0 &&
  expect file-holds "devenv.yaml=?ref=refs/tags/$TAG"
report "a whitespace-only CD_PIPELINE_REF counts as unset"

seed_armed
rm -rf "$FORGE/files/devenv.yaml"
git -C "$src" tag -d "$TAG" >/dev/null
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "at no vX.Y.Z release tag" &&
  expect no-writes &&
  expect setup-not-run
report "a checkout at no release tag cannot pick a pin and refuses before any write"

seed_armed
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes &&
  expect silent "at no vX.Y.Z release tag"
report "the release tag is read only when a seed is needed"

origin=$workdir/origin.git
git init -q --bare "$origin"
git -C "$src" tag "$TAG"
git -C "$src" push -q "$origin" "refs/tags/$TAG" HEAD:refs/heads/main
git -C "$src" tag -d "$TAG" >/dev/null
git -C "$src" remote add origin "$origin"
seed_armed
rm -rf "$FORGE/files/devenv.yaml"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect says "cd-pipeline pinned at $TAG" &&
  expect file-holds "devenv.yaml=?ref=refs/tags/$TAG"
report "a checkout that holds no tag of its own asks the remote which release it is"
git -C "$src" tag "$TAG"

seed_armed
rm -f "$FORGE/files/${MERGE_REQUEST//\//%}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect no-writes-except "$(printf '%s\n' 'POST /repos/rob/target/branches' "POST /repos/rob/target/contents/$MERGE_REQUEST" 'POST /repos/rob/target/pulls')" &&
  expect called "GET /repos/rob/continuous-delivery/contents/$CALLEE?ref=$REV" &&
  expect file-holds "$MERGE_REQUEST=uses: rob/continuous-delivery/$CALLEE@$REV" &&
  expect file-holds "$MERGE_REQUEST=runs-on: nix-host-1cpu-2gb" &&
  expect pull-holds "$MERGE_REQUEST" &&
  expect pull-lacks 'Re-run forge-ops' &&
  expect pull-lacks 'Setup is not finished' &&
  expect silent 'then run this command again' &&
  expect devenv-not-run &&
  expect setup-ran "rob/target"
report "a repository without merge-request.yml gets a caller at the rev its devenv.lock holds, so ci:acceptance runs on the seed pull request"

seed_armed
rm -f "$FORGE/files/${MERGE_REQUEST//\//%}"
store devenv.lock "{\"nodes\":{\"cd-pipeline\":{\"locked\":{\"rev\":\"$REV2\"}}}}"
output=$(run_script rob/target)
status=$?
expect exit 0 &&
  expect file-holds "$MERGE_REQUEST=@$REV2" &&
  expect pull-holds "$MERGE_REQUEST"
report "the caller names the rev of the lock on main, not a fixed one"

seed_armed
rm -f "$FORGE/files/${MERGE_REQUEST//\//%}"
store devenv.lock '{"nodes":{"cd-pipeline":{"locked":{"rev":"v1.9.0"}}}}'
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "holds no 40-hex rev for the cd-pipeline input" &&
  expect no-writes &&
  expect setup-not-run
report "a lock with no 40-hex rev refuses before any write"

seed_armed
rm -f "$FORGE/files/${MERGE_REQUEST//\//%}"
rm -f "$FORGE/files/devenv.lock"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "reading devenv.lock on rob/target" &&
  expect no-writes
report "a repository with a devenv.yaml and no devenv.lock cannot get a caller and refuses before any write"

seed_armed
rm -f "$FORGE/files/${MERGE_REQUEST//\//%}"
touch "$FORGE/no-callee"
output=$(run_script rob/target)
status=$?
expect exit 1 &&
  expect says "holds no $CALLEE (HTTP 404)" &&
  expect no-writes
report "a rev with no reusable merge-request workflow refuses before any write"

finish
