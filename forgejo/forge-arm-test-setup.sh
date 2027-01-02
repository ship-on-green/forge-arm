#!/usr/bin/env bash
# shellcheck disable=SC2034
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1

REPO_ROOT=$PWD
GATE=.forgejo/workflows/gates.yml
MERGE_REQUEST=.forgejo/workflows/merge-request.yml
MAIN_CALLER=.forgejo/workflows/main.yml
RELEASE_CALLER=.forgejo/workflows/release.yml
PROMOTION_CALLER=.forgejo/workflows/promotion.yml
MANIFEST=cd-pipeline/freeze-manifest.json
TAG=v1.9.9
REV=0123456789abcdef0123456789abcdef01234567
REV2=fedcba9876543210fedcba9876543210fedcba98
REV3=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
CALLEE=.cd/workflows/merge-request.yml
TEMPLATE=forgejo/forge-ops/forge-arm.yml
REAL_JQ=$(command -v jq)
REAL_DEVENV=$(command -v devenv)
REAL_RENDERER=$(command -v cd-forge-workflows)
REGISTRY_KEY='{"type":"service_account","project_id":"a-project"}'
REGISTRY_B64=$(printf '%s' "$REGISTRY_KEY" | base64 -w0)
export REAL_JQ REAL_RENDERER

test_name=$(basename "$0" .sh)
say() { echo "ci:commit:$test_name: $*"; }

if [ ! -r "${CD_TREE:-}/nix/forge-callers.nix" ]; then
  say "REFUSED. CD_TREE names no continuous-delivery tree this test can read, so it cannot build the tree forge-arm arms with. Run it inside the devenv shell."
  exit 1
fi
CD_SOURCE=$CD_TREE

if [ ! -r "${CD_CALLER_MANIFEST:-}" ]; then
  say "REFUSED. CD_CALLER_MANIFEST names no caller manifest this test can read, so it cannot check the callers forge-arm renders from it. Run it inside the devenv shell."
  exit 1
fi

merge_request_maps_manifest_secrets() {
  local line
  if [ -z "$MERGE_REQUEST_SECRETS" ]; then
    expect file-lacks "$MERGE_REQUEST=secrets:"
    return
  fi
  while IFS= read -r line; do
    expect file-holds "$MERGE_REQUEST=$line" || return 1
  done <<<"$MERGE_REQUEST_SECRETS"
}

failed=0
ran=0
output=
status=0

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

default_runners=$workdir/default-runner-callers.json
jq '.callers[].with |= with_entries(select(.key | endswith("-runs-on") or endswith("-tasks") or . == "automatic-promotion" | not))' "$CD_CALLER_MANIFEST" >"$default_runners"
export CD_CALLER_MANIFEST=$default_runners

nixpkgs=$(jq -r '.nodes.nixpkgs.locked | "github:\(.owner)/\(.repo)/\(.rev)"' "$CD_SOURCE/devenv.lock")
if ! nix eval --impure --json --expr "builtins.mapAttrs (_: caller: caller.firstRelease or \"\") (import $CD_SOURCE/nix/forge-callers.nix { inherit (builtins.getFlake \"$nixpkgs\") lib; }).table" >"$workdir/first-releases.json" 2>"$workdir/first-releases.err"; then
  sed 's/^/    /' "$workdir/first-releases.err"
  say "REFUSED. nix/forge-callers.nix in this tree did not evaluate, so this test cannot read the first release of each caller."
  exit 1
fi
member=$(jq -r '.member // "source"' "$CD_CALLER_MANIFEST")
if ! nix eval --impure --json --expr "let callers = import $CD_SOURCE/nix/forge-callers.nix { inherit (builtins.getFlake \"$nixpkgs\") lib; }; in (callers.manifestFor callers.defaultForge \"$member\").callers" >"$workdir/tree-callers.json" 2>"$workdir/tree-callers.err"; then
  sed 's/^/    /' "$workdir/tree-callers.err"
  say "REFUSED. nix/forge-callers.nix in this tree did not evaluate, so this test cannot read the callers this tree renders."
  exit 1
fi
find "$CD_SOURCE/.cd/workflows" -maxdepth 1 -name '*.yml' -printf '.cd/workflows/%f\n' | jq -Rn '[inputs]' >"$workdir/tree-callees.json"
REAL_MANIFEST=$workdir/caller-manifest.json
jq --slurpfile r "$workdir/first-releases.json" --slurpfile t "$workdir/tree-callers.json" --slurpfile c "$workdir/tree-callees.json" \
  '.callers |= (with_entries(select(.value.callee as $f | $c[0] | index($f) != null)) as $kept | $t[0] + $kept)
   | .callers |= with_entries($t[0][.key].with["runs-on"] as $runner | if $runner then .value.with["runs-on"] = $runner else . end)
   | .callers |= with_entries(.value["first-release"] = ($r[0][.value.callee | ltrimstr(".cd/workflows/") | rtrimstr(".yml")] // ""))' \
  "$CD_CALLER_MANIFEST" >"$REAL_MANIFEST"
CD_CALLER_MANIFEST=$REAL_MANIFEST
export REAL_MANIFEST CD_CALLER_MANIFEST
UPDATE_CALLER=.forgejo/workflows/update.yml
if jq -e '.callers | has("update.yml")' "$CD_CALLER_MANIFEST" >/dev/null; then
  SEEDS_UPDATE=true
  SEEDED_CALLERS='main, release, promotion, update'
else
  SEEDS_UPDATE=false
  SEEDED_CALLERS='main, release, promotion'
fi
MAIN_SECRETS=$(jq -c '.callers["main.yml"].secrets // {}' "$CD_CALLER_MANIFEST")
MERGE_REQUEST_SECRETS=$(jq -r '.callers["merge-request.yml"].secrets // {} | to_entries[] | "\(.key): \(.value)"' "$CD_CALLER_MANIFEST")
REQUIRED_CALLERS=(gates merge-request main release promotion)
[ "$SEEDS_UPDATE" = false ] || REQUIRED_CALLERS+=(update)
RETIRING_GATES=()
for name in acknowledgement-gate freeze-gate merge-request-title merge-train-gate; do
  if jq -e --arg f "$name.yml" '.callers | has($f)' "$CD_CALLER_MANIFEST" >/dev/null; then
    RETIRING_GATES+=("$name")
    SEEDED_CALLERS+=", $name"
  fi
done
REQUIRED_CALLERS+=("${RETIRING_GATES[@]}")

first_release() {
  jq -r --arg f "$1.yml" '.callers[$f]["first-release"] // "" | strings' "$REAL_MANIFEST"
}

is_release() {
  [[ $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

later_of() {
  printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1
}

before_release() {
  local major minor patch
  IFS=. read -r major minor patch <<<"${1#v}"
  if [ "$patch" -gt 0 ]; then
    echo "v$major.$minor.$((patch - 1))"
  elif [ "$minor" -gt 0 ]; then
    echo "v$major.$((minor - 1)).0"
  else
    echo "v$((major - 1)).0.0"
  fi
}

MIN_PIN=
MIN_CALLER=
for name in "${REQUIRED_CALLERS[@]}"; do
  release=$(first_release "$name")
  if ! is_release "$release"; then
    say "REFUSED. the caller manifest $REAL_MANIFEST lists no vX.Y.Z first-release for the $name caller, which forge-arm requires, so forge-arm cannot derive the oldest release it accepts. Add firstRelease for $name in nix/forge-callers.nix."
    exit 1
  fi
  if [ -z "$MIN_PIN" ] || [ "$(later_of "$MIN_PIN" "$release")" != "$MIN_PIN" ]; then
    MIN_PIN=$release
    MIN_CALLER=$name
  fi
done
AFTER_MIN_PIN=$(IFS=. read -r major minor _ <<<"${MIN_PIN#v}" && echo "v$major.$((minor + 1)).0")

stub=$workdir/bin
mkdir -p "$stub"
FORGE=$workdir/forge
export FORGE

src=$workdir/src
mkdir -p "$src/.forgejo/workflows" "$src/nix" "$src/.cd"
cp "$CD_SOURCE/nix/forge-callers.nix" "$src/nix/forge-callers.nix"
cp "$CD_SOURCE/devenv.lock" "$src/devenv.lock"
cp -r "$CD_SOURCE/.cd/workflows" "$src/.cd/workflows"
git -C "$src" init -q
git -C "$src" -c user.name=t -c user.email=t@example.com add -A
git -C "$src" -c user.name=t -c user.email=t@example.com commit -q -m fixture
git -C "$src" tag "$TAG"
SCRIPT_UNDER_TEST=$REPO_ROOT/forgejo/forge-arm.sh
chmod -R u+w "$src"
export CD_TREE=$src
unset CD_TREE_RELEASE

cat >"$stub/forge-setup.sh" <<'STUB'
#!/usr/bin/env bash
echo "setup $*" >>"$FORGE/setup"
echo "setup-token=$FORGE_ADMIN_TOKEN" >>"$FORGE/setup"
exit "$(cat "$FORGE/setup-exit" 2>/dev/null || echo 0)"
STUB
chmod +x "$stub/forge-setup.sh"

cat >"$stub/devenv" <<'STUB'
#!/usr/bin/env bash
echo "devenv $* (in $(basename "$PWD"))" >>"$FORGE/devenv"
if [ "$1" = update ] && [ "${2:-}" = cd-pipeline ]; then
  [ ! -e "$FORGE/update-fails" ] || { echo "error: cannot fetch the input" >&2; exit 1; }
  cp devenv.yaml "$FORGE/update-devenv.yaml"
  echo "XDG_CACHE_HOME=${XDG_CACHE_HOME:-}" >>"$FORGE/devenv"
  fresh=$(cat "$FORGE/fresh-rev" 2>/dev/null || echo fedcba9876543210fedcba9876543210fedcba98)
  "$REAL_JQ" --arg r "$fresh" '.nodes["cd-pipeline"].locked.rev = $r' devenv.lock >devenv.lock.new
  mv devenv.lock.new devenv.lock
  exit 0
fi
if [ "$1" = update ]; then
  [ ! -e "$FORGE/update-fails" ] || { echo "error: cannot fetch the input" >&2; exit 1; }
  cp devenv.yaml "$FORGE/seed-devenv.yaml"
  cp devenv.nix "$FORGE/seed-devenv.nix"
  echo '{"nodes":{"cd-pipeline":{"locked":{"rev":"0123456789abcdef0123456789abcdef01234567"}}}}' >devenv.lock
  exit 0
fi
if [ -e "$FORGE/verify-fails" ]; then
  echo "error: Profile 'acknowledgement-gate' not found" >&2
  exit 1
fi
echo "structuredAttrs is enabled"
echo "Running phase: buildPhase"
case $* in
  *forge-arm-shell-output-follows*) echo forge-arm-shell-output-follows ;;
esac
case $* in
  *CD_CALLER_MANIFEST*)
    [ ! -e "$FORGE/manifest-fails" ] || { echo "error: the shell holds no caller manifest" >&2; exit 1; }
    if [ -e "$FORGE/seed-manifest" ]; then cat "$FORGE/seed-manifest"; else cat "$CD_CALLER_MANIFEST"; fi
    exit 0
    ;;
  *cd-forge-workflows*)
    cp devenv.yaml "$FORGE/renderer-devenv.yaml"
    echo "$REAL_RENDERER"
    exit 0
    ;;
esac
echo /nix/store/stub-cd-builtins/bin/cd-acknowledgement-gate
STUB
chmod +x "$stub/devenv"

cat >"$stub/jq" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >>"$FORGE/argv"
exec "$REAL_JQ" "$@"
STUB
chmod +x "$stub/jq"

cat >"$stub/curl" <<'STUB'
#!/usr/bin/env bash
set -u
printf '%s\n' "$@" >>"$FORGE/argv"
url=
out=
method=GET
data=
tok=
while [ $# -gt 0 ]; do
  case $1 in
    -K)
      tok=$(sed -n 's/^header = "Authorization: token \(.*\)"$/\1/p')
      printf '%s\n' "$tok" >>"$FORGE/tokens"
      shift 2
      ;;
    -o) out=$2; shift 2 ;;
    -X) method=$2; shift 2 ;;
    --data | --data-raw) data=$2; shift 2 ;;
    --data-binary)
      file=${2#@}
      echo "$file" >>"$FORGE/bodyfiles"
      stat -c %a "$file" >>"$FORGE/bodymodes"
      data=$(cat "$file")
      shift 2
      ;;
    -w | -H | --connect-timeout | --max-time) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done

path=${url#*/api/v1}
if [ -e "$FORGE/as-cd" ]; then
  path=${path/#\/repos\/rob\/continuous-delivery/\/repos\/rob\/target}
fi
path=${path/#\/repos\/rob\/Target/\/repos\/rob\/target}
echo "$method $path" >>"$FORGE/calls"
echo "$tok $method $path" >>"$FORGE/authlog"
[ -z "$data" ] || printf '%s\n' "$data" >>"$FORGE/bodies"

status=200
body='{}'
case "$method $path" in
  "GET /repos/rob/target")
    if [ -e "$FORGE/empty" ]; then
      body='{"full_name":"rob/target","empty":true}'
    elif [ -e "$FORGE/repo" ]; then
      body='{"full_name":"rob/target","empty":false}'
    else
      status=404
    fi
    ;;
  "POST /user/repos")
    : >"$FORGE/repo"
    status=201
    body='{"full_name":"rob/target"}'
    ;;
  "GET /repos/rob/continuous-delivery/compare/"* | "GET /repos/rob/target/compare/"*)
    rev=${path#*/compare/}
    tag=${path##*...}
    rev=${rev%%...*}
    release=
    if [ -e "$FORGE/releases" ]; then
      while read -r r v; do [ "$r" != "$rev" ] || release=$v; done <"$FORGE/releases"
    fi
    if [ -e "$FORGE/compare-status" ]; then status=$(cat "$FORGE/compare-status"); fi
    if grep -qxF -- "$rev" "$FORGE/old-revs" 2>/dev/null; then
      body='{"total_commits":35}'
    elif [ -n "$release" ] && [ "$(printf '%s\n%s\n' "$tag" "$release" | sort -V | tail -n 1)" != "$release" ]; then
      body='{"total_commits":12}'
    else
      body='{"total_commits":0}'
    fi
    ;;
  "GET /repos/rob/continuous-delivery/contents/"*)
    f=${path#/repos/rob/continuous-delivery/contents/}
    ref=${f#*ref=}
    f=${f%%\?*}
    release=
    if [ -e "$FORGE/releases" ]; then
      while read -r r v; do [ "$r" != "$ref" ] || release=$v; done <"$FORGE/releases"
    fi
    if [ -n "$release" ]; then
      first=$("$REAL_JQ" -r --arg c "$f" '[.callers[] | select(.callee == $c) | .["first-release"]] | first // ""' "$REAL_MANIFEST")
      if [ -n "$first" ] && [ "$(printf '%s\n%s\n' "$first" "$release" | sort -V | tail -n 1)" != "$release" ]; then status=404; fi
    fi
    if [ -e "$FORGE/no-callee" ]; then status=404; fi
    if [ -e "$FORGE/callee-status" ]; then status=$(cat "$FORGE/callee-status"); fi
    ;;
  "GET /repos/rob/target/contents/"*)
    f=${path#/repos/rob/target/contents/}
    ref=${f#*ref=}
    f=${f%%\?*}
    dir=$FORGE/files
    if [ "$f" = devenv.lock ] && [ -e "$FORGE/lock-status" ]; then status=$(cat "$FORGE/lock-status"); fi
    if [ "$f" = devenv.nix ] && [ -e "$FORGE/nix-status" ]; then status=$(cat "$FORGE/nix-status"); fi
    [ "$ref" != forge-arm-seed ] || dir=$FORGE/branch-files
    if [ -e "$FORGE/empty" ] || [ "$f" = "$(cat "$FORGE/dir-path" 2>/dev/null)" ]; then
      body='[]'
    elif [ -e "$dir/${f//\//%}" ]; then
      body=$(jq -cn --arg c "$(cat "$dir/${f//\//%}")" '{sha: "abc", content: $c}')
    else
      status=404
    fi
    ;;
  "POST /repos/rob/target/contents/"* | "PUT /repos/rob/target/contents/"*)
    f=${path#/repos/rob/target/contents/}
    branch=$(jq -r .branch <<<"$data")
    if [ "$branch" = forge-arm-seed ]; then
      if [ -e "$FORGE/branch-denied" ]; then
        status=403
        body='{"message":"user should have a permission to write to this branch"}'
      else
        mkdir -p "$FORGE/branch-files"
        jq -r .content <<<"$data" >"$FORGE/branch-files/${f//\//%}"
        [ "$method" = POST ] && status=201 || status=200
      fi
    else
      echo "$method $f on $branch as $tok" >>"$FORGE/mainwrites"
      if [ -e "$FORGE/empty" ] && [ "$tok" = an-admin-token ] && [ "$method" = POST ]; then
        rm -f "$FORGE/empty"
        mkdir -p "$FORGE/files"
        jq -r .content <<<"$data" >"$FORGE/files/${f//\//%}"
        status=201
      elif [ "$tok" = a-pipeline-token ]; then
        mkdir -p "$FORGE/files"
        jq -r .content <<<"$data" >"$FORGE/files/${f//\//%}"
        [ "$method" = POST ] && status=201 || status=200
      else
        status=403
        body='{"message":"user should have a permission to write to this branch"}'
      fi
    fi
    ;;
  "DELETE /repos/rob/target/contents/"*)
    f=${path#/repos/rob/target/contents/}
    rm -f "$FORGE/branch-files/${f//\//%}"
    ;;
  "GET /repos/rob/target/git/trees/main?"*)
    page=$(sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p' <<<"$path")
    per_page=$(cat "$FORGE/tree-per-page" 2>/dev/null || echo 1000)
    body=$(find "$FORGE/files" -mindepth 1 -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort | tr % / |
      "$REAL_JQ" -Rnc --argjson p "${page:-1}" --argjson n "$per_page" \
        '[inputs] as $all | {tree: [$all[($p - 1) * $n:$p * $n][] | {path: ., type: "blob"}], truncated: ($p * $n < ($all | length))}')
    if [ -e "$FORGE/tree-status" ]; then status=$(cat "$FORGE/tree-status"); fi
    ;;
  "GET /repos/rob/target/branches/main")
    if [ -e "$FORGE/protected" ]; then body='{"protected":true}'; else body='{"protected":false}'; fi
    ;;
  "GET /repos/rob/target/branches/forge-arm-seed")
    [ -d "$FORGE/branch-files" ] || status=404
    ;;
  "POST /repos/rob/target/branches")
    if [ -e "$FORGE/empty" ]; then
      status=404
      body='{"message":"Git Repository is empty."}'
    elif [ -e "$FORGE/branch-create-denied" ]; then
      status=403
    else
      mkdir -p "$FORGE/files"
      cp -r "$FORGE/files" "$FORGE/branch-files"
      status=201
    fi
    ;;
  "PATCH /repos/rob/target/branches/forge-arm-seed")
    if [ -d "$FORGE/branch-files" ]; then
      to=$("$REAL_JQ" -r .name <<<"$data")
      mkdir -p "$FORGE/renamed"
      rm -rf "$FORGE/renamed/$to"
      mv "$FORGE/branch-files" "$FORGE/renamed/$to"
      status=204
    else
      status=404
    fi
    body=
    ;;
  "DELETE /repos/rob/target/branches/"*)
    name=${path#/repos/rob/target/branches/}
    if [ "$name" = forge-arm-seed ] && [ -d "$FORGE/branch-files" ]; then
      rm -rf "$FORGE/branch-files"
      status=204
    elif [ -d "$FORGE/renamed/$name" ]; then
      rm -rf "$FORGE/renamed/$name"
      status=204
    else
      status=404
    fi
    [ "$status" != 204 ] || echo "$name" >>"$FORGE/delete-queue"
    body=
    ;;
  "GET /repos/rob/target/pulls"*)
    if [ -e "$FORGE/pulls" ]; then body=$(cat "$FORGE/pulls"); else body='[]'; fi
    ;;
  "PATCH /repos/rob/target/pulls/"*)
    echo "$data" >"$FORGE/pull-patch"
    status=201
    ;;
  "POST /repos/rob/target/pulls")
    echo "$data" >"$FORGE/pull-request"
    "$REAL_JQ" -r .head <<<"$data" >"$FORGE/open-pull-head"
    echo "$tok" >"$FORGE/pull-author"
    status=201
    body='{"number":7,"html_url":"https://forge.example/rob/target/pulls/7"}'
    ;;
  "GET /repos/rob/target/actions/secrets"*)
    if [ -e "$FORGE/secrets-list-forbidden" ]; then status=403; fi
    body=$("$REAL_JQ" -cn '[$ARGS.positional[] | {name: .}]' --args $(ls "$FORGE/secrets" 2>/dev/null))
    ;;
  "DELETE /repos/rob/target/actions/secrets/"*)
    if [ -e "$FORGE/secrets/${path##*/}" ]; then
      rm -f "$FORGE/secrets/${path##*/}"
      status=204
    else
      status=404
    fi
    if [ -e "$FORGE/delete-status" ]; then status=$(cat "$FORGE/delete-status"); fi
    body=
    ;;
  "PUT /repos/rob/target/actions/secrets/"*)
    mkdir -p "$FORGE/secrets"
    "$REAL_JQ" -r .data <<<"$data" >"$FORGE/secrets/${path##*/}"
    if [ -e "$FORGE/put-status" ]; then status=$(cat "$FORGE/put-status"); else status=201; fi
    body=
    ;;
  *)
    status=404
    ;;
esac
printf '%s' "$body" >"$out"
printf '%s' "$status"
STUB
chmod +x "$stub/curl"

close_pulls_of_queued_branch_deletes_after_the_run() {
  [ -e "$FORGE/delete-queue" ] && [ -e "$FORGE/open-pull-head" ] || return 0
  if grep -qxF -- "$(cat "$FORGE/open-pull-head")" "$FORGE/delete-queue"; then
    rm -f "$FORGE/open-pull-head"
    : >"$FORGE/pull-closed-by-delete"
  fi
}

seed() {
  rm -rf "$FORGE"
  mkdir -p "$FORGE"
  : >"$FORGE/calls"
}

store() {
  mkdir -p "$FORGE/files"
  printf '%s' "$2" | base64 -w0 >"$FORGE/files/${1//\//%}"
}

devenv_yaml() {
  cat <<EOF
inputs:
  cd-pipeline:
    url: git+https://forge.example/rob/continuous-delivery?ref=$1
    flake: false
imports:
  - cd-pipeline/nix
EOF
}

armed_caller() {
  printf 'name: %s\non: push\njobs:\n  %s:\n    uses: rob/continuous-delivery/.cd/workflows/%s.yml@%s\n' "$1" "$1" "$1" "${2:-$REV}"
}

hand_written() {
  printf 'name: %s\non: push\njobs:\n  build:\n    runs-on: docker\n    steps:\n      - uses: actions/checkout@v4\n      - uses: %s\n      - run: cd-run ci:commit\n' "$1" "${2:-./.forgejo/actions/pipeline-credential}"
}

armed_nix() {
  printf '{ ... }: {\n  cd-pipeline = {\n    records.prefix = "europe-west1-docker.pkg.dev/ai-ci-pipeline";\n    records.namespace = "target";\n  };\n}\n'
}

seed_armed() {
  seed
  : >"$FORGE/repo"
  mkdir -p "$FORGE/files"
  store "$GATE" "$(armed_caller gates)"
  store "$MERGE_REQUEST" "$(armed_caller merge-request)"
  store "$MAIN_CALLER" "$(armed_caller main)"
  store "$RELEASE_CALLER" "$(armed_caller release)"
  store "$PROMOTION_CALLER" "$(armed_caller promotion)"
  [ "$SEEDS_UPDATE" = false ] || store "$UPDATE_CALLER" "$(armed_caller update)"
  local name
  for name in "${RETIRING_GATES[@]}"; do
    store ".forgejo/workflows/$name.yml" "$(armed_caller "$name")"
  done
  store "$MANIFEST" '[]'
  store devenv.yaml "$(devenv_yaml "refs/tags/$MIN_PIN")"
  store devenv.lock "{\"nodes\":{\"cd-pipeline\":{\"locked\":{\"rev\":\"$REV\"}}}}"
}

run_script() {
  : >"$FORGE/calls"
  : >"$FORGE/argv"
  : >"$FORGE/bodies"
  : >"$FORGE/tokens"
  : >"$FORGE/authlog"
  : >"$FORGE/bodyfiles"
  : >"$FORGE/bodymodes"
  rm -f "$FORGE/setup" "$FORGE/devenv" "$FORGE/mainwrites" "$FORGE/pull-request" "$FORGE/pull-author" "$FORGE/pull-patch"
  env -u CD_PIPELINE_TOKEN -u AGENT_USER PATH="$stub:$PATH" FORGE_SETUP="$stub/forge-setup.sh" \
    FORGE_API=https://forge.example/api/v1 \
    FORGE_ADMIN_TOKEN="${FORGE_ADMIN_TOKEN-an-admin-token}" \
    PIPELINE_TOKEN_VALUE="${PIPELINE_TOKEN_VALUE-a-pipeline-token}" \
    bash "$SCRIPT_UNDER_TEST" "$@" 2>&1
}

calls() { cat "$FORGE/calls"; }
writes() { grep -vE '^GET ' "$FORGE/calls"; }

callee_disagreements() {
  local caller=$1 json callee_json job uses callee key input name declared nodefault read written mapped problems=
  json=$(base64 -d <"$FORGE/branch-files/${caller//\//%}" 2>/dev/null | yq -o=json '.' 2>/dev/null) || {
    echo "$caller on the seed branch is absent or is not YAML"
    return 1
  }
  while IFS=$'\t' read -r job uses; do
    case $uses in
      rob/continuous-delivery/*@*) ;;
      *)
        problems+="job $job uses $uses, which is not a callee in rob/continuous-delivery at a rev; "
        continue
        ;;
    esac
    callee=${uses#rob/continuous-delivery/}
    callee=${callee%@*}
    if [ ! -f "$CD_SOURCE/$callee" ]; then
      problems+="job $job uses $callee, and this tree has no such file; "
      continue
    fi
    callee_json=$(yq -o=json '.' "$CD_SOURCE/$callee")
    declared=$(jq -r '(.on.workflow_call.inputs // {}) | keys[]' <<<"$callee_json")
    nodefault=$(jq -r '(.on.workflow_call.inputs // {}) | to_entries[] | select(.value | has("default") | not) | .key' <<<"$callee_json")
    read=$(grep -oE '(^|[^.A-Za-z_])secrets\.[A-Za-z0-9_]+' "$CD_SOURCE/$callee" | sed 's/.*secrets\.//' | sort -u | grep -Ev '^(GITHUB_TOKEN|GITEA_TOKEN|FORGEJO_TOKEN)$' || true)
    written=$(jq -r --arg j "$job" '.jobs[$j].with // {} | keys[]' <<<"$json")
    mapped=$(jq -r --arg j "$job" '.jobs[$j].secrets // {} | if type == "object" then keys[] else empty end' <<<"$json")
    for key in $written; do
      grep -qxF -- "$key" <<<"$declared" || problems+="job $job writes with: $key, and $callee declares no such input; "
    done
    for input in $nodefault; do
      grep -qxF -- "$input" <<<"$written" || problems+="$callee declares input $input with no default, and job $job does not write it; "
    done
    for name in $mapped; do
      grep -qxF -- "$name" <<<"$read" || grep -q 'toJSON(secrets)' "$CD_SOURCE/$callee" ||
        grep -qF -- "cd-forge-secret FJ_TOKEN \"\$${name}_SECRET\"" "$CD_SOURCE/$callee" ||
        problems+="job $job maps secret $name, and $callee never reads it; "
    done
  done < <(jq -r '.jobs // {} | to_entries[] | select(.value.uses) | [.key, .value.uses] | @tsv' <<<"$json")
  [ -z "$problems" ] && return 0
  echo "$problems"
  return 1
}

case_result=
expect() {
  local what=$1 wanted=${2:-}
  case "$what" in
    callee-agrees)
      local disagreements
      disagreements=$(callee_disagreements "$wanted") && return 0
      case_result="expected $wanted on the seed branch to agree with the callee it calls in this tree, got: $disagreements"
      ;;
    exit)
      [ "$status" = "$wanted" ] && return 0
      case_result="expected exit $wanted, got $status"
      ;;
    says)
      grep -qF -- "$wanted" <<<"$output" && return 0
      case_result="expected output to hold '$wanted'"
      ;;
    not-says)
      grep -qF -- "$wanted" <<<"$output" || return 0
      case_result="expected output not to hold '$wanted'"
      ;;
    silent)
      grep -qF -- "$wanted" <<<"$output" || return 0
      case_result="expected output not to hold '$wanted'"
      ;;
    called)
      grep -qxF -- "$wanted" "$FORGE/calls" && return 0
      case_result="expected the call '$wanted'"
      ;;
    not-called)
      grep -qxF -- "$wanted" "$FORGE/calls" || return 0
      case_result="expected no call '$wanted'"
      ;;
    no-writes)
      [ -z "$(writes)" ] && return 0
      case_result="expected no write, got: $(writes | tr '\n' ';')"
      ;;
    no-writes-except)
      [ "$(writes)" = "$wanted" ] && return 0
      case_result="expected the only write to be '$wanted', got: $(writes | tr '\n' ';')"
      ;;
    no-calls)
      [ ! -s "$FORGE/calls" ] && return 0
      case_result="expected no forge call"
      ;;
    setup-ran)
      grep -qF -- "$wanted" "$FORGE/setup" 2>/dev/null && return 0
      case_result="expected forge-setup.sh to run with '$wanted'"
      ;;
    setup-not-run)
      [ ! -e "$FORGE/setup" ] && return 0
      case_result="expected forge-setup.sh not to run"
      ;;
    file-is-gate)
      grep -qxF -- "    uses: rob/continuous-delivery/.cd/workflows/gates.yml@${wanted:-$REV}" <(base64 -d <"$FORGE/branch-files/${GATE//\//%}" 2>/dev/null) && return 0
      case_result="expected the seed branch's gate file to call the reusable gates workflow at ${wanted:-$REV}, got: $(base64 -d <"$FORGE/branch-files/${GATE//\//%}" 2>/dev/null | tr '\n' '|')"
      ;;
    file-holds)
      local path=${wanted%%=*} text=${wanted#*=}
      grep -qF -- "$text" <(base64 -d <"$FORGE/branch-files/${path//\//%}" 2>/dev/null) && return 0
      case_result="expected $path on the seed branch to hold '$text', got: $(base64 -d <"$FORGE/branch-files/${path//\//%}" 2>/dev/null | tr '\n' '|')"
      ;;
    file-exact)
      local path=${wanted%%=*} text=${wanted#*=}
      cmp -s <(base64 -d <"$FORGE/branch-files/${path//\//%}" 2>/dev/null) <(printf '%s' "$text") && return 0
      case_result="expected $path on the seed branch to match byte for byte, got: $(base64 -d <"$FORGE/branch-files/${path//\//%}" 2>/dev/null | od -An -c | tr -s ' ' | tail -3 | tr '\n' '|')"
      ;;
    file-is)
      local path=${wanted%%=*} text=${wanted#*=}
      [ "$(base64 -d <"$FORGE/branch-files/${path//\//%}" 2>/dev/null)" = "$text" ] && return 0
      case_result="expected $path on the seed branch to read '$text', got: $(base64 -d <"$FORGE/branch-files/${path//\//%}" 2>/dev/null | tr '\n' '|')"
      ;;
    file-lacks)
      local path=${wanted%%=*} text=${wanted#*=}
      grep -qF -- "$text" <(base64 -d <"$FORGE/branch-files/${path//\//%}" 2>/dev/null) || return 0
      case_result="expected $path on the seed branch not to hold '$text'"
      ;;
    file-absent)
      [ ! -e "$FORGE/branch-files/${wanted//\//%}" ] && return 0
      case_result="expected the seed branch to hold no $wanted"
      ;;
    main-unwritten)
      [ ! -s "$FORGE/mainwrites" ] && return 0
      case_result="expected no write to main, got: $(tr '\n' ';' <"$FORGE/mainwrites")"
      ;;
    main-gate-written)
      [ "$(cat "$FORGE/mainwrites" 2>/dev/null)" = "$wanted $GATE on main as a-pipeline-token" ] &&
        grep -qxF -- "    uses: rob/continuous-delivery/.cd/workflows/gates.yml@$REV" <(base64 -d <"$FORGE/files/${GATE//\//%}" 2>/dev/null) && return 0
      case_result="expected the only write to main to be '$wanted $GATE' as the pipeline token, leaving a caller of the reusable gates workflow at $REV there, got: $(tr '\n' ';' <"$FORGE/mainwrites" 2>/dev/null)"
      ;;
    pipeline-calls)
      [ "$(grep -v '^an-admin-token ' "$FORGE/authlog" | tr '\n' ';')" = "$wanted" ] && return 0
      case_result="expected the calls made with a token other than the admin one to be '$wanted', got: $(grep -v '^an-admin-token ' "$FORGE/authlog" | tr '\n' ';')"
      ;;
    pull-closed)
      [ "$(cat "$FORGE/pull-patch" 2>/dev/null)" = '{"state":"closed"}' ] && return 0
      case_result="expected a pull request to be closed"
      ;;
    seed-pull-open)
      [ -e "$FORGE/open-pull-head" ] && [ ! -e "$FORGE/pull-closed-by-delete" ] && return 0
      case_result="expected the seed pull request to stay open after the queued branch deletes ran, got: $(cat "$FORGE/delete-queue" 2>/dev/null | tr '\n' ' ')deleted, and the pull request $([ -e "$FORGE/pull-closed-by-delete" ] && echo closed || echo 'never opened')"
      ;;
    pull-lacks)
      grep -qF -- "$wanted" "$FORGE/pull-request" 2>/dev/null || return 0
      case_result="expected the pull request not to hold '$wanted'"
      ;;
    pull-holds)
      grep -qF -- "$wanted" "$FORGE/pull-request" 2>/dev/null && return 0
      case_result="expected the pull request to hold '$wanted'"
      ;;
    before)
      local first=${wanted%%@*} second=${wanted#*@} a b
      a=$(grep -nxF -- "$first" "$FORGE/calls" | head -n 1 | cut -d: -f1)
      b=$(grep -nxF -- "$second" "$FORGE/calls" | head -n 1 | cut -d: -f1)
      [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] && return 0
      case_result="expected the call '$first' before '$second'"
      ;;
    devenv-ran)
      grep -qF -- "$wanted" "$FORGE/devenv" 2>/dev/null && return 0
      case_result="expected devenv to run '$wanted'"
      ;;
    devenv-not-run)
      [ ! -e "$FORGE/devenv" ] && return 0
      case_result="expected devenv not to run"
      ;;
    no-secret-writes)
      writes | grep -qF -- "/actions/secrets" || return 0
      case_result="expected no Actions secret write, got: $(writes | grep -F -- "/actions/secrets" | tr '\n' ';')"
      ;;
    secrets-are)
      [ "$(ls "$FORGE/secrets" 2>/dev/null | tr '\n' ' ')" = "$wanted" ] && return 0
      case_result="expected the Actions secrets to be '$wanted', got: '$(ls "$FORGE/secrets" 2>/dev/null | tr '\n' ' ')'"
      ;;
    admin-only)
      [ -s "$FORGE/tokens" ] && ! grep -qvxF -- "$wanted" "$FORGE/tokens" && return 0
      case_result="expected every request to carry only the admin token"
      ;;
    body-files-private)
      [ -s "$FORGE/bodymodes" ] && ! grep -qvxF 600 "$FORGE/bodymodes" && return 0
      case_result="expected every request body to travel in a mode-600 file, got modes: $(tr '\n' ' ' <"$FORGE/bodymodes")"
      ;;
    body-files-gone)
      local f
      [ -s "$FORGE/bodyfiles" ] || {
        case_result="expected request bodies to travel in files"
        return 1
      }
      while IFS= read -r f; do
        [ ! -e "$f" ] || {
          case_result="expected the body file $f to be removed on exit"
          return 1
        }
      done <"$FORGE/bodyfiles"
      return 0
      ;;
    off-argv)
      grep -qF -- "$wanted" "$FORGE/argv" || return 0
      case_result="expected curl's argv not to hold '$wanted'"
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

finish() {
  echo
  if [ "$failed" -ne 0 ]; then
    say "REFUSED. $failed of $ran case(s) failed."
    exit 1
  fi
  say "$ran case(s) pass."
}
