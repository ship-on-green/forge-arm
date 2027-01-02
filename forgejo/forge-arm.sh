#!/usr/bin/env bash
set -euo pipefail

NAME=forge-arm
DEFAULT_FORGE_API=https://forgejo.clarob.uk/api/v1
PIPELINE_USER=cd-pipeline
AGENT_BOT=rob-bot
BRANCH=main
GATES=(gates)
GATES_FILE=.forgejo/workflows/gates.yml
MERGE_REQUEST_FILE=.forgejo/workflows/merge-request.yml
MERGE_REQUEST_CALLEE=.cd/workflows/merge-request.yml
CALLER_DIR=.forgejo/workflows
CALLERS=(main release promotion)
RETIRING_GATES=(acknowledgement-gate freeze-gate merge-request-title merge-train-gate)
MANIFEST_FILE=cd-pipeline/freeze-manifest.json
SEED_BRANCH=forge-arm-seed
SEED_RETIRED=forge-arm-seed-retired
SEED_TITLE='ci: seed the devenv and the cd-pipeline workflows'
CD_REPO=rob/continuous-delivery
REGISTRY_PREFIX=europe-west1-docker.pkg.dev/ai-ci-pipeline
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SOURCE_ROOT=${CD_TREE:-}
FORGE_SETUP=${FORGE_SETUP:-$HERE/forge-setup.sh}

say() { echo "$NAME: $*"; }

usage() {
  cat <<EOF
usage: forgejo/forge-arm.sh [--create] [--token <token>] [--pipeline-token <token>] [--agent-user <login>] [--environment-tag <tag>]... [--forge <url>] <owner/name>

Arms the acknowledgement gate on <owner/name> in one command:
  1. with --create, creates the repository if the forge holds none (an existing one is taken as it is);
  2. sets no Actions secret: a cd-pipeline at v1.36.0 or later reads each secret its callees need from
     Secret Manager, through cd-forge-secret, so the seed pull request runs its checks without one. A
     repository that pins an older cd-pipeline and holds no CD_PIPELINE_TOKEN or REGISTRY_KEY_BASE64
     secret fails those checks until it moves its pin. Once step 3 has planned the seed, it deletes the
     old CD_PIPELINE_TOKEN Actions secret when the repository holds one, so no second credential is
     left to confuse. It keeps the secret, and names each file, while a workflow on $BRANCH or in the
     seed (under .forgejo/workflows or .github/workflows) still reads secrets.CD_PIPELINE_TOKEN. It
     touches no other Actions secret;
  3. works out what $BRANCH lacks: the devenv (devenv.yaml with cd-pipeline pinned to the release tag
     of the continuous-delivery tree in CD_TREE, devenv.nix and devenv.lock) when $BRANCH holds
     no devenv.yaml, a merge-request caller of the reusable merge-request workflow at the rev in
     devenv.lock when $BRANCH holds no merge-request workflow, and a minimal freeze manifest (cd-pipeline/freeze-manifest.json, marking
     README.md and .gitignore non-production) when $BRANCH holds none. When $BRANCH holds a pytest
     suite (test_*.py or *_test.py) or, beside a bun.lock, bun.lockb or bunfig.toml, a bun test suite,
     but not both, the seeded devenv.nix runs it as ci:acceptance and under coverage as
     cd-pipeline.coverage.run. A bun suite runs under coverage as ci:acceptance too, and a pytest
     suite runs there with pytest alone. Otherwise it keeps a placeholder ci:acceptance, and this run warns that
     every pull request that changes production code fails ci:acceptance:spec-reach until the
     repository has tests and sets cd-pipeline.coverage.run. A devenv.yaml that exists is never
     rewritten; this run refuses unless it imports cd-pipeline/nix at the minimum release or later. The
     minimum release is the latest first-release among the callers this run requires (the gates, the
     merge-request caller and the callers below), as the caller manifest records them, so it is the
     oldest release that holds every callee those callers need. This run works it out before it calls
     the forge, and checks devenv.yaml and devenv.lock against it before it plans or writes any other
     file. Beside it,
     devenv.nix is never rewritten either: this run refuses one whose cd-pipeline.records.prefix names a
     path under $REGISTRY_PREFIX, which no shared repository backs, and prints the prefix and
     records.namespace lines to set. It warns when the prefix is $REGISTRY_PREFIX with no namespace, or
     is no string literal it can read. devenv runs the
     rev devenv.lock holds, not the ref devenv.yaml names, so when devenv.lock on $BRANCH locks
     cd-pipeline at a rev older than the minimum release (a lock that tracks the stable tag keeps the rev of the day
     it was made), the seed carries devenv.lock with only its cd-pipeline input updated, by devenv update
     cd-pipeline, and the gates caller goes in the seed beside it, not to $BRANCH. An existing
     merge-request workflow that calls a reusable workflow is left as it is, except that a uses: line naming the reusable workflow at a
     40-hex rev, bare or in quotes, moves to the rev in devenv.lock, so a re-run repins a caller that went
     stale. The lock decides the direction: a caller newer than the lock moves back to it. A tag or
     branch ref, a caller of another repository and every other byte stay. It also seeds the main,
     release and promotion callers ($CALLER_DIR/main.yml, release.yml and promotion.yml), and the
     update caller (update.yml) when the caller manifest lists it, that $BRANCH lacks, while $BRANCH holds
     no devenv.nix. Once $BRANCH holds devenv.nix, the repository is armed and this run seeds none of
     these callers: its pin bump runs cd-forge-workflows write, which writes the callers the
     repository's own caller manifest lists. Each seeded caller is a caller of its reusable workflow at the rev in devenv.lock, rendered from the caller
     manifest that CD_CALLER_MANIFEST names (the devenv shell sets it from nix/forge-callers.nix of the
     pinned module; a caller that nix/forge-callers.nix in CD_TREE also renders comes from there) by
     cd-forge-workflows, so each holds the bytes cd-forge-workflows check expects; when this run
     seeds the devenv, that manifest is the one the seeded devenv's shell names, not this shell's,
     so the callers match the verbs the seed sets. The cd-forge-workflows that renders them is the
     one at the pin the seed holds: the seeded devenv's, or for a repository with devenv.yaml, the
     one a scratch devenv shell on its devenv.lock gives, never this shell's, which may be older
     and drop what it does not know. Without that manifest, a missing caller is
     refused rather than reported as unchanged. An existing caller
     that calls a reusable workflow, at any ref, is left as it is, and so are its with: options. A
     merge-request, main, release, promotion or gates workflow that calls no reusable workflow (no uses: line naming a .yml or .yaml file at a
     ref) is a hand-written copy of the pipeline that a pin bump never reaches: outside $CD_REPO, the
     seed replaces it with the rendered caller and says so. A local action under .forgejo/actions is left as it is; when no
     workflow on $BRANCH, after the seed, uses it, the run names it so it can be removed in a pull
     request of its own. An existing freeze manifest is never rewritten;
  4. runs forgejo/forge-setup.sh (merge styles, branch and tag protection, collaborators, and the agent
     bot as a write collaborator: $AGENT_BOT unless --agent-user or AGENT_USER names another). $BRANCH is protected with the checks
     that can pass on it: merge-request / ci:acceptance once $BRANCH holds the merge queue's caller,
     update.yml, and merge-request / ci:commit until then, so the seed pull request can merge; and the
     gate job, cd-gates, only when $BRANCH already holds its workflow file. A gate job requirement that cannot report is dropped,
     and so is a requirement on the acknowledgement gate's job: the gate is a review, not a check;
  5. when $BRANCH lacks the gates workflow or holds a hand-written one, writes a caller of
     the reusable gates workflow at the rev in devenv.lock, rendered from the caller
     manifest like the other callers, to $BRANCH as $PIPELINE_USER, the one user the protection lets push
     there, so every pull request from then on runs this gate. This is the only file this run writes to
     $BRANCH. The gate realises the devenv shell of $BRANCH, so the caller goes in the seed instead when
     $BRANCH holds no devenv.nix yet, when the seed carries the devenv, or while devenv.lock on $BRANCH
     is older than the minimum release (step 3). It is never written to $BRANCH on $CD_REPO, whose workflows
     change only through a pull request;
  6. when anything else is lacking, opens a pull request from $SEED_BRANCH that carries it, as
     $PIPELINE_USER, then stops. The gate posts no stop on a pull request that $PIPELINE_USER opened, so
     the pull request merges through the repository's own required checks with no review to dismiss. An
     open seed pull request that another user opened, or whose checks ran under the gate step 5 replaced,
     is closed and opened again.
When the gates workflow goes in the seed, the gate job is not required until the seed pull request has
merged and this command runs again; the pull request description says so, and that gap is accepted.
It is idempotent: on an
armed repository it writes nothing. It stores nothing. It uses the $PIPELINE_USER token only for steps 5
and 6, and never loosens the protection of $BRANCH beyond dropping a requirement that cannot report. It
needs devenv, yq and git on the PATH to seed or to update a devenv.lock older than the minimum release,
and a caller manifest in CD_CALLER_MANIFEST to work out that release.
It reads the continuous-delivery tree it arms with from CD_TREE: its nix/forge-callers.nix, devenv.lock
and .cd/workflows, and its release tag, which CD_TREE_RELEASE names when CD_TREE is no git checkout. The
devenv shell of rob/forge-arm sets both from the cd-pipeline release its devenv.yaml pins.
No token reaches a command line: each goes to curl through a mode-600 temporary file.

  --create                 create the repository when it does not exist.
  --token <token>          a repo-admin token (owner or admin collaborator, write:repository
                           and write:issue, plus write:user to create). Without it, FORGE_ADMIN_TOKEN supplies it.
  --pipeline-token <token> the $PIPELINE_USER user's token, for steps 5 and 6.
                           Without it, PIPELINE_TOKEN_VALUE supplies it. It is never the admin
                           token, and this run refuses when the two are equal.
  CD_PIPELINE_REF          from the environment only: the branch, vX.Y.Z tag, full commit sha or qualified
                           refs/... name to pin cd-pipeline at when $BRANCH holds no devenv.yaml, instead of
                           the release tag of CD_TREE. Blank keeps the release tag; it never changes
                           an existing devenv.yaml.
  --agent-user <login>     passed to forge-setup.sh (else AGENT_USER, else $AGENT_BOT).
  --environment-tag <tag>  passed to forge-setup.sh. Repeatable.
  --forge <url>            the forge API. Without it, FORGE_API supplies it, else $DEFAULT_FORGE_API.
  -h, --help               print this usage and exit.

It runs against Forgejo only. "Arming an existing repository off Forgejo" in
.claude/skills/assess-adoption/adoption-contract.md of rob/continuous-delivery says which steps an adopter on another forge can take.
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
pipeline_token=${PIPELINE_TOKEN_VALUE:-}
forge_api=${FORGE_API:-$DEFAULT_FORGE_API}
agent_user=${AGENT_USER:-$AGENT_BOT}
create=0
setup_args=()
repos=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --create)
      create=1
      shift
      ;;
    --token)
      need_value "$1" "$#"
      token=$2
      shift 2
      ;;
    --pipeline-token)
      need_value "$1" "$#"
      pipeline_token=$2
      shift 2
      ;;
    --agent-user)
      need_value "$1" "$#"
      agent_user=$2
      shift 2
      ;;
    --environment-tag)
      need_value "$1" "$#"
      setup_args+=(--environment-tag "$2")
      shift 2
      ;;
    --forge)
      need_value "$1" "$#"
      forge_api=$2
      shift 2
      ;;
    --)
      shift
      repos+=("$@")
      break
      ;;
    -*) refuse_usage "'$1' is not an option of this command." ;;
    *)
      repos+=("$1")
      shift
      ;;
  esac
done

[ "${#repos[@]}" -gt 0 ] || refuse_usage "no repository was named, so this run cannot tell which one to arm."
[ "${#repos[@]}" -eq 1 ] || refuse_usage "${#repos[@]} repositories were named, and this run arms one."
REPO=${repos[0]}
[ -n "$token" ] || refuse_usage "the admin token is empty: pass --token or set FORGE_ADMIN_TOKEN."
[ -n "$pipeline_token" ] || refuse_usage "the $PIPELINE_USER token is empty: pass --pipeline-token or set PIPELINE_TOKEN_VALUE."
[[ $token != *[$'\n\r']* ]] || refuse_usage "the admin token holds a line break, so it cannot go into a request header."
[[ $pipeline_token != *[$'\n\r']* ]] || refuse_usage "the $PIPELINE_USER token holds a line break, so it cannot go into a request header."
[ "$token" != "$pipeline_token" ] ||
  refuse_usage "the admin token equals the $PIPELINE_USER token: the pipeline's token must never be the repo-admin token."
if [ -n "${CD_PIPELINE_TOKEN:-}" ] && [ "$token" = "$CD_PIPELINE_TOKEN" ]; then
  refuse_usage "the admin token equals CD_PIPELINE_TOKEN: the pipeline's token must never be the repo-admin token."
fi
forge_api=${forge_api%/}

if ! [[ $REPO =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
  say "REFUSED. '$REPO' is not an owner/name, so this run cannot tell which repository to arm."
  exit 1
fi
RNAME=${REPO#*/}

tree_manifest=$(mktemp)
trap 'rm -f "$tree_manifest"' EXIT
read_tree_callers() {
  local manifest=${CD_CALLER_MANIFEST:-} nixpkgs member callers callees
  if [ -z "$manifest" ] || [ ! -r "$manifest" ]; then
    say "REFUSED. CD_CALLER_MANIFEST names no caller manifest this run can read, so it cannot tell the oldest cd-pipeline release that holds every callee the callers of $REPO need. Run this inside the devenv shell. $REPO is not armed."
    exit 1
  fi
  if [ -z "$SOURCE_ROOT" ] || [ ! -r "$SOURCE_ROOT/nix/forge-callers.nix" ]; then
    say "REFUSED. CD_TREE names no continuous-delivery tree this run can read, so it cannot tell which callers that release renders. Run this inside the devenv shell of rob/forge-arm. $REPO is not armed."
    exit 1
  fi
  member=$(jq -r '.member // "source"' "$manifest")
  if ! nixpkgs=$(jq -er '.nodes.nixpkgs.locked | "github:\(.owner)/\(.repo)/\(.rev)"' "$SOURCE_ROOT/devenv.lock" 2>"$tree_manifest") ||
    ! callers=$(nix eval --impure --json --expr "let callers = import $SOURCE_ROOT/nix/forge-callers.nix { inherit (builtins.getFlake \"$nixpkgs\") lib; }; in (callers.manifestFor callers.defaultForge \"$member\").callers" 2>"$tree_manifest"); then
    sed 's/^/    /' "$tree_manifest"
    say "REFUSED. nix/forge-callers.nix in $SOURCE_ROOT did not evaluate with the nixpkgs its devenv.lock pins, so this run cannot tell which callers this tree renders. $REPO is not armed."
    exit 1
  fi
  callees=$(find "$SOURCE_ROOT/.cd/workflows" -maxdepth 1 -name '*.yml' -printf '.cd/workflows/%f\n' | jq -Rn '[inputs]')
  jq --argjson t "$callers" --argjson c "$callees" \
    '.callers |= (with_entries(select(.value.callee as $f | $c | index($f) != null)) as $kept | $kept + $t | with_entries(.value["first-release"] = ($t[.key]["first-release"] // .value["first-release"])))' \
    "$manifest" >"$tree_manifest"
  CD_CALLER_MANIFEST=$tree_manifest
}
read_tree_callers

MIN_PIN=
MIN_CALLER=
derive_min_pin() {
  local manifest=$CD_CALLER_MANIFEST name release
  if jq -e '.callers | has("update.yml")' "$manifest" >/dev/null 2>&1; then
    CALLERS+=(update)
  fi
  for name in "${RETIRING_GATES[@]}"; do
    if jq -e --arg f "$name.yml" '.callers | has($f)' "$manifest" >/dev/null 2>&1; then
      CALLERS+=("$name")
    fi
  done
  for name in "${GATES[@]}" merge-request "${CALLERS[@]}"; do
    release=$(jq -r --arg f "$name.yml" '.callers[$f]["first-release"] // "" | strings' "$manifest" 2>/dev/null) || release=
    if ! [[ $release =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      say "REFUSED. the caller manifest $manifest lists no $name.yml caller with a vX.Y.Z first-release, so this run cannot tell the oldest cd-pipeline release that holds its callee. Without the $name caller, $REPO is not armed."
      exit 1
    fi
    if [ -z "$MIN_PIN" ] || [ "$(printf '%s\n%s\n' "$MIN_PIN" "$release" | sort -V | tail -n 1)" != "$MIN_PIN" ]; then
      MIN_PIN=$release
      MIN_CALLER=$name
    fi
  done
}
derive_min_pin
MIN_WHY="the first release that holds .cd/workflows/$MIN_CALLER.yml, which the $MIN_CALLER caller needs"

response=$(mktemp)
request_body=$(mktemp)
seed_manifest=$(mktemp)
pin_dir=
trap 'rm -f "$tree_manifest" "$response" "$request_body" "$seed_manifest"; [ -z "$pin_dir" ] || rm -rf "$pin_dir"' EXIT

auth_config=${token//\\/\\\\}
auth_config="header = \"Authorization: token ${auth_config//\"/\\\"}\""
pipeline_auth_config=${pipeline_token//\\/\\\\}
pipeline_auth_config="header = \"Authorization: token ${pipeline_auth_config//\"/\\\"}\""

code=
api() {
  local method=$1 url=$2 data=${3:-} auth=${4:-$auth_config}
  local args=(-sS --connect-timeout 10 --max-time 60 -K - -o "$response" -w '%{http_code}' -X "$method")
  if [ -n "$data" ]; then
    printf '%s' "$data" >"$request_body"
    args+=(-H "Content-Type: application/json" --data-binary "@$request_body")
  fi
  if ! code=$(curl "${args[@]}" "$url" <<<"$auth"); then
    say "REFUSED. $method $url failed before any HTTP status arrived."
    exit 1
  fi
}

refuse_code() {
  say "REFUSED. $1 returned HTTP $code."
  head -c 400 "$response"
  echo
  exit 1
}

want_code() {
  local wanted=$1 what=$2
  [ "$code" = "$wanted" ] || refuse_code "$what"
}

read_file() {
  local f=$1 ref=$2
  api GET "$REPO_API/contents/$f?ref=$ref"
  if [ "$code" = 200 ] && jq -e 'type == "array"' "$response" >/dev/null 2>&1; then
    say "REFUSED. $f on $ref of $REPO is a directory, not a file, so this run cannot read it. Move the directory out of the way, then run this command again."
    exit 1
  fi
}

REPO_API=$forge_api/repos/$REPO

say "arming $REPO through $forge_api"

api GET "$REPO_API"
case "$code" in
  200)
    if [ "$(jq -r '.empty // false' "$response")" = true ]; then
      api POST "$REPO_API/contents/README.md" \
        "$(jq -cn --arg c "$(printf '# %s\n' "$RNAME" | base64 -w0)" --arg b "$BRANCH" '{content: $c, branch: $b, message: "docs: add README.md as the first commit"}')"
      want_code 201 "writing README.md to $BRANCH of the empty $REPO"
      say "repository $REPO: empty, so README.md is written to $BRANCH as its first commit"
    else
      say "repository $REPO: exists, taken as it is"
    fi
    ;;
  404)
    [ "$create" = 1 ] || {
      say "REFUSED. $forge_api holds no repository $REPO that the token can see; pass --create to create it."
      exit 1
    }
    api POST "$forge_api/user/repos" \
      "$(jq -cn --arg n "$RNAME" --arg b "$BRANCH" '{name: $n, auto_init: true, default_branch: $b, private: true}')"
    want_code 201 "creating $REPO"
    got=$(jq -r '.full_name // ""' "$response")
    [ "${got,,}" = "${REPO,,}" ] || {
      say "REFUSED. the forge created $got, not $REPO: the token creates repositories under its own user."
      exit 1
    }
    say "repository $REPO: created"
    ;;
  *) refuse_code "reading $REPO" ;;
esac

plan_paths=()
plan_b64=()
freeze_absent=false
caller_repinned=false
manifest_planned=false
callers_planned=()
replaced_files=()

plan_file() {
  local f=$1 want=$2 keep=${3:-} have
  read_file "$f" "$BRANCH"
  case "$code" in
    200)
      have=$(jq -r '.content // ""' "$response" | tr -d '\n')
      if [ "$have" = "$want" ]; then
        say "file $f: unchanged on $BRANCH"
        return 0
      fi
      if [ -n "$keep" ]; then
        say "REFUSED. $f on $REPO holds content this run did not write, and $BRANCH holds no devenv.yaml. This run will not overwrite it: add the devenv.yaml by hand, or remove $f."
        exit 1
      fi
      ;;
    404) ;;
    *) refuse_code "reading $f on $REPO" ;;
  esac
  plan_paths+=("$f")
  plan_b64+=("$want")
}

branch_put() {
  local f=$1 want=$2 have sha
  read_file "$f" "$SEED_BRANCH"
  case "$code" in
    200)
      have=$(jq -r '.content // ""' "$response" | tr -d '\n')
      if [ "$have" = "$want" ]; then
        say "file $f: unchanged on $SEED_BRANCH"
        return 0
      fi
      sha=$(jq -r '.sha' "$response")
      api PUT "$REPO_API/contents/$f" \
        "$(jq -cn --arg c "$want" --arg s "$sha" --arg b "$SEED_BRANCH" --arg m "ci: update $f" '{content: $c, sha: $s, branch: $b, message: $m}')"
      want_code 200 "updating $f on $SEED_BRANCH of $REPO"
      say "file $f: updated on $SEED_BRANCH"
      ;;
    404)
      api POST "$REPO_API/contents/$f" \
        "$(jq -cn --arg c "$want" --arg b "$SEED_BRANCH" --arg m "ci: add $f" '{content: $c, branch: $b, message: $m}')"
      want_code 201 "creating $f on $SEED_BRANCH of $REPO"
      say "file $f: created on $SEED_BRANCH"
      ;;
    *) refuse_code "reading $f on $SEED_BRANCH of $REPO" ;;
  esac
}

branch_retire_gitignore() {
  local seeded sha base base_exists stale tmp
  read_file ".gitignore" "$SEED_BRANCH"
  case "$code" in
    200) ;;
    404) return 0 ;;
    *) refuse_code "reading .gitignore on $SEED_BRANCH of $REPO" ;;
  esac
  seeded=$(jq -r '.content // ""' "$response" | tr -d '\n')
  sha=$(jq -r '.sha' "$response")
  read_file ".gitignore" "$BRANCH"
  case "$code" in
    200)
      base_exists=1
      base=$(jq -r '.content // ""' "$response" | tr -d '\n')
      ;;
    404)
      base_exists=0
      base=
      ;;
    *) refuse_code "reading .gitignore on $REPO" ;;
  esac
  [ "$seeded" != "$base" ] || return 0
  tmp=$(mktemp)
  base64 -d <<<"$base" >"$tmp"
  if [ -s "$tmp" ] && [ -n "$(tail -c 1 "$tmp")" ]; then
    echo >>"$tmp"
  fi
  echo '.devenv/' >>"$tmp"
  stale=$(base64 -w0 <"$tmp")
  rm -f "$tmp"
  if [ "$seeded" != "$stale" ]; then
    say "file .gitignore: differs from $BRANCH on $SEED_BRANCH, and an earlier run of this command did not write it, so it is left. It is a production path in the seed pull request."
    return 0
  fi
  if [ "$base_exists" = 1 ]; then
    api PUT "$REPO_API/contents/.gitignore" \
      "$(jq -cn --arg c "$base" --arg s "$sha" --arg b "$SEED_BRANCH" --arg m "ci: leave .gitignore as $BRANCH has it" '{content: $c, sha: $s, branch: $b, message: $m}')"
    want_code 200 "restoring .gitignore on $SEED_BRANCH of $REPO"
  else
    api DELETE "$REPO_API/contents/.gitignore" \
      "$(jq -cn --arg s "$sha" --arg b "$SEED_BRANCH" --arg m "ci: leave .gitignore out of the seed" '{sha: $s, branch: $b, message: $m}')"
    want_code 200 "removing .gitignore from $SEED_BRANCH of $REPO"
  fi
  say "file .gitignore: an earlier seed added .devenv/ to it, so $SEED_BRANCH is put back to what $BRANCH holds"
}

release_tag() {
  local head tags
  if [ -n "${CD_TREE_RELEASE:-}" ]; then
    echo "$CD_TREE_RELEASE"
    return
  fi
  head=$(git -C "$SOURCE_ROOT" rev-parse HEAD 2>/dev/null) || return 1
  tags=$(git -C "$SOURCE_ROOT" tag --points-at HEAD 2>/dev/null || true)
  if ! grep -qE '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$tags"; then
    tags=$(git -C "$SOURCE_ROOT" ls-remote --tags origin 2>/dev/null |
      awk -v h="$head" '$1 == h { sub(/^refs\/tags\//, "", $2); sub(/\^\{\}$/, "", $2); print $2 }' || true)
  fi
  grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$tags" | sort -V | tail -n 1
}

check_existing_devenv() {
  local yaml json url ref
  yaml=$(jq -r '.content // ""' "$response" | tr -d '\n' | base64 -d 2>/dev/null) || yaml=
  if ! json=$(printf '%s' "$yaml" | yq -o=json '.' 2>/dev/null) || [ -z "$json" ]; then
    say "REFUSED. devenv.yaml on $REPO is not YAML this run can read, so it cannot tell whether the devenv shell the gates workflow runs in holds its gates."
    exit 1
  fi
  if ! jq -e '(.imports // []) | index("cd-pipeline/nix") != null' <<<"$json" >/dev/null 2>&1; then
    say "REFUSED. devenv.yaml on $REPO does not import cd-pipeline/nix, so the devenv shell the gates workflow runs in holds none of its gates. This run will not rewrite devenv.yaml: add the import at $MIN_PIN or later."
    exit 1
  fi
  url=$(jq -r '.inputs["cd-pipeline"].url // ""' <<<"$json")
  if [[ $url =~ [?\&]ref=([^\&]+) ]]; then
    ref=${BASH_REMATCH[1]#refs/tags/}
  else
    ref=
  fi
  if [ "$ref" = stable ]; then
    say "file devenv.yaml: left as it is (cd-pipeline tracks the stable tag)"
  else
    if ! [[ $ref =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      say "REFUSED. devenv.yaml on $REPO pins cd-pipeline at '${ref:-no ref}', so this run cannot tell it is $MIN_PIN or later ($MIN_WHY). This run will not rewrite devenv.yaml: pin a vX.Y.Z tag at $MIN_PIN or later, or refs/tags/stable."
      exit 1
    fi
    if [ "$(printf '%s\n%s\n' "$MIN_PIN" "$ref" | sort -V | head -n 1)" != "$MIN_PIN" ]; then
      say "REFUSED. devenv.yaml on $REPO pins cd-pipeline at $ref, older than $MIN_PIN, $MIN_WHY. This run will not rewrite devenv.yaml: move the pin to $MIN_PIN or later."
      exit 1
    fi
    say "file devenv.yaml: left as it is (cd-pipeline pinned at $ref)"
  fi
  pin_yaml=$yaml
  check_existing_lock "$yaml"
  check_existing_records
}

records_literal() {
  local flat=$1 key=$2 lit dotted nested
  lit='[[:space:]]*=[[:space:]]*(lib\.mk[A-Za-z]+[[:space:]]+)?"([^"$\\]*)"[[:space:]]*;'
  dotted="records\\.$key$lit"
  nested="records[[:space:]]*=[[:space:]]*\\{(([^{}]|\\{[^{}]*\\})*[;[:space:]])?$key$lit"
  if [[ $flat =~ $dotted ]]; then
    printf '%s' "${BASH_REMATCH[-1]}"
  elif [[ $flat =~ $nested ]]; then
    printf '%s' "${BASH_REMATCH[-1]}"
  fi
}

records_form() {
  local flat=$1 full='cd-pipeline\.records\.(prefix|namespace)[[:space:]]*=' inner='records\.(prefix|namespace)[[:space:]]*=' set='records[[:space:]]*=[[:space:]]*\{'
  if [[ $flat =~ $full ]]; then
    printf 'cd-pipeline.records.\t'
  elif [[ $flat =~ $inner ]]; then
    printf 'records.\t, inside its cd-pipeline attribute set'
  elif [[ $flat =~ $set ]]; then
    printf '\t, inside its records attribute set'
  else
    printf 'cd-pipeline.records.\t'
  fi
}

check_existing_records() {
  local nix flat prefix namespace want_ns=${RNAME,,} form lead where lines
  read_file "devenv.nix" "$BRANCH"
  case "$code" in
    200) ;;
    404)
      say "file devenv.nix: absent on $BRANCH, so the records config is not checked"
      devenv_nix_absent=true
      return 0
      ;;
    *) refuse_code "reading devenv.nix on $REPO" ;;
  esac
  nix=$(jq -r '.content // ""' "$response" | tr -d '\n' | base64 -d 2>/dev/null) || nix=
  flat=$(printf '%s\n' "$nix" | sed -e 's/#.*$//' | tr '\n' ' ' | sed -E 's:/\*([^*]|\*+[^*/])*\*+/::g')
  prefix=$(records_literal "$flat" prefix)
  namespace=$(records_literal "$flat" namespace)
  form=$(records_form "$flat")
  lead=${form%%$'\t'*}
  where=${form#*$'\t'}
  lines="${lead}prefix = \"$REGISTRY_PREFIX\";"$'\n'"${lead}namespace = \"$want_ns\";"
  if [ -z "$prefix" ]; then
    say "WARNING: this run could not read a literal cd-pipeline.records.prefix from devenv.nix on $REPO, so it cannot tell whether ci:acceptance can read and write its record. On the shared registry, devenv.nix sets:"
    printf '%s\n' "$lines"
    return 0
  fi
  case $prefix in
    "$REGISTRY_PREFIX")
      if [ -n "$namespace" ]; then
        say "file devenv.nix: records config left as it is (records.prefix $prefix, records.namespace $namespace)"
      elif [ "${REPO,,}" = "${CD_REPO,,}" ]; then
        say "file devenv.nix: records config left as it is (records.prefix $prefix, no namespace, as $CD_REPO keeps)"
      else
        say "WARNING: devenv.nix on $REPO sets cd-pipeline.records.prefix to the shared prefix $REGISTRY_PREFIX and no cd-pipeline.records.namespace, so its acceptance records share one path with every other repository that does the same. Add this line$where:"
        printf '%s\n' "${lead}namespace = \"$want_ns\";"
      fi
      ;;
    "$REGISTRY_PREFIX"/*)
      say "REFUSED. devenv.nix on $REPO sets cd-pipeline.records.prefix to \"$prefix\", a path under the shared registry that no shared repository backs, so ci:acceptance would read its record as broken (HTTP 403) and fail. This run will not rewrite devenv.nix. Set these two lines in its place$where:"
      printf '%s\n' "$lines"
      exit 1
      ;;
    *)
      say "file devenv.nix: records config left as it is (records.prefix $prefix, outside the shared registry)"
      ;;
  esac
}

lock_rev() {
  jq -r '.nodes["cd-pipeline"].locked.rev // ""' 2>/dev/null || true
}

holds_min_pin() {
  local behind
  api GET "$forge_api/repos/$CD_REPO/compare/$1...$MIN_PIN"
  [ "$code" = 200 ] || refuse_code "comparing cd-pipeline at $1 with $MIN_PIN on $CD_REPO"
  behind=$(jq -r '.total_commits // ""' "$response")
  case $behind in
    0) return 0 ;;
    '' | *[!0-9]*)
      say "REFUSED. comparing cd-pipeline at $1 with $MIN_PIN on $CD_REPO gave no commit count, so this run cannot tell whether the lock holds every callee the callers need."
      exit 1
      ;;
  esac
  return 1
}

lock_refreshed=false
lock_old_rev=

check_existing_lock() {
  local yaml=$1 lock rev lock_dir new_lock new_rev
  read_file "devenv.lock" "$BRANCH"
  case "$code" in
    200) ;;
    404) return 0 ;;
    *) refuse_code "reading devenv.lock on $REPO" ;;
  esac
  lock=$(jq -r '.content // ""' "$response" | tr -d '\n' | base64 -d 2>/dev/null) || lock=
  rev=$(lock_rev <<<"$lock")
  [[ $rev =~ ^[0-9a-f]{40}$ ]] || return 0
  pin_lock=$lock
  if holds_min_pin "$rev"; then
    say "file devenv.lock: left as it is (cd-pipeline locked at $rev, $MIN_PIN or later, so it holds every callee the callers need)"
    return 0
  fi
  say "file devenv.lock: locks cd-pipeline at $rev, older than $MIN_PIN, $MIN_WHY. Its cd-pipeline input is updated to the ref devenv.yaml names."
  for tool in devenv git; do
    command -v "$tool" >/dev/null 2>&1 || {
      say "REFUSED. devenv.lock on $REPO is older than $MIN_PIN, and updating it needs '$tool', which is not on the PATH. Run this inside the devenv shell."
      exit 1
    }
  done
  lock_dir=$(mktemp -d)
  printf '%s\n' "$yaml" >"$lock_dir/devenv.yaml"
  printf '%s\n' "$lock" >"$lock_dir/devenv.lock"
  printf '{ ... }: { }\n' >"$lock_dir/devenv.nix"
  git -C "$lock_dir" init -q
  if ! (cd "$lock_dir" && XDG_CACHE_HOME="$lock_dir/cache" devenv update cd-pipeline) >"$lock_dir/update.log" 2>&1; then
    say "REFUSED. devenv update cd-pipeline failed on the devenv.lock of $REPO, so $REPO gets no seed pull request:"
    tail -n 15 "$lock_dir/update.log"
    rm -rf "$lock_dir"
    exit 1
  fi
  new_lock=$(base64 -w0 <"$lock_dir/devenv.lock")
  pin_lock=$(cat "$lock_dir/devenv.lock")
  new_rev=$(lock_rev <"$lock_dir/devenv.lock")
  rm -rf "$lock_dir"
  if ! [[ $new_rev =~ ^[0-9a-f]{40}$ ]] || ! holds_min_pin "$new_rev"; then
    say "REFUSED. devenv update cd-pipeline locked cd-pipeline at '${new_rev:-no rev}', which is not $MIN_PIN or later ($MIN_WHY). This run will not rewrite devenv.yaml: move its pin to $MIN_PIN or later, or refs/tags/stable."
    exit 1
  fi
  say "file devenv.lock: cd-pipeline moves from $rev to $new_rev"
  cd_rev=$new_rev
  lock_old_rev=$rev
  lock_refreshed=true
  plan_file devenv.lock "$new_lock"
}

cd_rev=
seed_suite=
devenv_seeded=false
devenv_nix_absent=false
caller_manifest=${CD_CALLER_MANIFEST:-}
pin_yaml=
pin_lock=
render_bin=

branch_paths() {
  local page=1 more=true
  paths=''
  while [ "$more" = true ]; do
    api GET "$REPO_API/git/trees/$BRANCH?recursive=true&per_page=1000&page=$page"
    case "$code" in
      200) ;;
      404) break ;;
      *) refuse_code "listing the files on $BRANCH of $REPO" ;;
    esac
    paths+=$(jq -r '.tree[]? | select(.type == "blob") | .path' "$response")$'\n'
    more=$(jq -r '.truncated == true and (.tree | length) > 0' "$response")
    page=$((page + 1))
  done
}

detect_suite() {
  local paths files
  branch_paths
  files=$(grep -vE '(^|/)(\.venv|venv|site-packages|node_modules|\.devenv|\.direnv)/' <<<"$paths")
  local python=false bun=false
  ! grep -qE '(^|/)(test_[^/]*|[^/]*_test)\.py$' <<<"$files" || python=true
  if grep -qxE 'bun\.lockb?|bunfig\.toml' <<<"$files" &&
    grep -qE '(^|/)[^/]*[._](test|spec)\.(js|jsx|ts|tsx|mjs|cjs|mts|cts)$' <<<"$files"; then
    bun=true
  fi
  case "$python $bun" in
    "true false") seed_suite=python ;;
    "false true") seed_suite=bun ;;
    "true true") seed_suite=both ;;
    *) seed_suite=none ;;
  esac
}

seed_devenv() {
  local tag pin_ref namespace cd_url yaml_text nix_text seed_dir gate_bin
  local nix_head nix_packages nix_why nix_coverage nix_acceptance
  local ref=${CD_PIPELINE_REF:-}
  ref=${ref#"${ref%%[![:space:]]*}"}
  ref=${ref%"${ref##*[![:space:]]}"}
  if [[ $ref =~ [[:space:]] ]]; then
    say "REFUSED. CD_PIPELINE_REF \"$ref\" contains whitespace, so it is not a valid git ref and cannot go in the cd-pipeline input URL."
    exit 1
  fi
  if [[ $ref == *[\#?]* ]]; then
    say "REFUSED. CD_PIPELINE_REF \"$ref\" contains # or ?, which Nix reads as the start of the URL fragment or query, so it cannot go in the cd-pipeline input URL."
    exit 1
  fi
  if [ -n "$ref" ]; then
    tag=$ref
  else
    tag=$(release_tag) || tag=
  fi
  if [ -z "$tag" ]; then
    say "REFUSED. $BRANCH of $REPO holds no devenv.yaml, and the continuous-delivery tree in CD_TREE ($SOURCE_ROOT) is at no vX.Y.Z release tag, so this run cannot tell which release to pin cd-pipeline at."
    exit 1
  fi
  for tool in devenv yq git; do
    command -v "$tool" >/dev/null 2>&1 || {
      say "REFUSED. $BRANCH of $REPO holds no devenv.yaml, and seeding it needs '$tool', which is not on the PATH. Run this inside the devenv shell."
      exit 1
    }
  done
  case $tag in
    refs/*) pin_ref=ref=$tag ;;
    *)
      if [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        pin_ref=ref=refs/tags/$tag
      elif [[ $tag =~ ^[0-9a-f]{40}$ ]]; then
        pin_ref=rev=$tag
      else
        pin_ref=ref=refs/heads/$tag
      fi
      ;;
  esac
  namespace=${RNAME,,}
  cd_url=${forge_api%/api/v1}/$CD_REPO
  yaml_text=$(
    cat <<EOF
# yaml-language-server: \$schema=https://devenv.sh/devenv.schema.json
inputs:
  nixpkgs:
    url: github:cachix/devenv-nixpkgs/rolling
  devenv:
    url: github:cachix/devenv?dir=src/modules
  cd-pipeline:
    url: git+$cd_url?$pin_ref
    flake: false
imports:
  - cd-pipeline/nix
# cd-pipeline reads CD_PIPELINE_SUBSTITUTE when it evaluates. devenv 2.5.0 hides the environment without this.
impure: true
require_version: ">=2.1.2, <3"
EOF
  )
  detect_suite
  case $seed_suite in
    python | bun)
      if [ "$seed_suite" = python ]; then
        coverage_script=python.pytest
        nix_packages='pkgs.skopeo (pkgs.python3.withPackages (ps: [ ps.coverage ps.pytest ]))'
        seed_runs="ci:acceptance runs it with pytest alone, and
    # coverage.run runs the same script under coverage in the substitute run"
        nix_acceptance="acceptance.tasks.suite.exec = coverageScript;"
        nix_checks=$'    # The shell gets python from packages, not languages.python, so ci:commit:python-lint\n    # is on only when asked for. Configure its rules in ruff.toml or [tool.ruff].\n    languageChecks.python.lint.enable = true;\n\n'
      else
        coverage_script=javascript.bun-test
        nix_packages='pkgs.skopeo pkgs.bun'
        seed_runs="ci:acceptance runs it under coverage, and
    # coverage.run runs the same script in the substitute run"
        nix_acceptance="acceptance.tasks.suite.exec = ''\${coverageScript} --lcov \"\$(mktemp -d)/coverage.info\"'';"
        nix_checks=
      fi
      nix_head=$(printf '{ pkgs, lib, config, ... }:\nlet\n  coverageScript = lib.getExe config.cd-pipeline.coverage.scripts.%s;\nin\n{' "$coverage_script")
      nix_why=$(
        cat <<EOF
    # forge-arm found a $seed_suite test suite on $BRANCH. $seed_runs,
    # where spec reach reads the LCOV it writes, so a pull request that changes production code is
    # measured against these tests. Add the packages the tests import to packages above.
    # servingCheck exits 0 without checking anything: replace it when the repo deploys.
EOF
      )
      nix_coverage=$'    coverage.run = [ coverageScript ];\n\n'
      ;;
    *)
      nix_head='{ pkgs, ... }: {'
      nix_packages='pkgs.skopeo'
      nix_why=$(
        cat <<'EOF'
    # So acceptance holds a placeholder that passes for nothing and servingCheck exits 0 without
    # checking anything: replace both when the repo has a real acceptance test.
EOF
      )
      nix_coverage=
      nix_checks=
      nix_acceptance="acceptance.tasks.placeholder.exec = \"echo 'ci:acceptance: placeholder from forge-arm: this repo has no acceptance test yet'\";"
      ;;
  esac
  nix_text=$(
    cat <<EOF
$nix_head
  # ci:acceptance reads and writes its record in the registry with skopeo, and a devenv shell holds
  # none until the repo asks for one.
  packages = [ $nix_packages ];

  cd-pipeline = {
    records.prefix = "$REGISTRY_PREFIX";
    records.namespace = "$namespace";

    # The seeded merge-request caller runs all five verbs, and a verb left at its default exits 1
    # with "not implemented", so every verb is either null (opted out, exits 0) or live. commit is
    # always live: commit = { } runs the checks the module builds in (secret-scan, ignored-files,
    # forge-workflows, merge-request-title and the language checks), and every repo runs them from
    # its first pull request. The required ci:acceptance also refuses a repo whose module generates
    # no ci:acceptance:spec-reach, and the module generates that only for a live acceptance, which
    # in turn needs a servingCheck.
$nix_why
    servingCheck = "exit 0";

${nix_coverage}${nix_checks}    verbs = {
      commit = { };
      artifact = null;
      deploy = null;
      non-functional-requirements = null;
      $nix_acceptance
    };
  };
}
EOF
  )
  say "devenv.yaml is absent on $BRANCH: seeding the devenv, cd-pipeline pinned at $tag"
  case $seed_suite in
    python | bun)
      if [ "$seed_suite" = python ]; then
        say "test suite: $BRANCH holds a python test suite, so the seed runs it with pytest alone as ci:acceptance and under coverage as cd-pipeline.coverage.run. Add the packages its tests import to devenv.nix."
      else
        say "test suite: $BRANCH holds a $seed_suite test suite, so the seed runs it under coverage as ci:acceptance and as cd-pipeline.coverage.run. Add the packages its tests import to devenv.nix."
      fi
      ;;
    both)
      say "WARNING: $BRANCH holds both a pytest and a bun test suite, and the seed runs neither: it keeps a placeholder ci:acceptance and sets no cd-pipeline.coverage.run. Every pull request that changes production code fails ci:acceptance:spec-reach until devenv.nix sets cd-pipeline.coverage.run to a script that runs the tests."
      ;;
    *)
      say "WARNING: $BRANCH holds no pytest or bun test suite, so the seed keeps a placeholder ci:acceptance and sets no cd-pipeline.coverage.run. Every pull request that changes production code fails ci:acceptance:spec-reach until the repository has tests and devenv.nix sets cd-pipeline.coverage.run to a script that runs them."
      ;;
  esac

  plan_file devenv.nix "$(printf '%s\n' "$nix_text" | base64 -w0)" keep

  say "file .gitignore: left alone on $BRANCH. Its default classification is production, so a line added to it would make the seed pull request owe a coverage record; ignore .devenv/ in a pull request of its own."

  seed_dir=$(mktemp -d)
  printf '%s\n' "$yaml_text" >"$seed_dir/devenv.yaml"
  printf '%s\n' "$nix_text" >"$seed_dir/devenv.nix"
  git -C "$seed_dir" init -q
  say "locking the devenv inputs"
  if ! (cd "$seed_dir" && devenv update) >"$seed_dir/update.log" 2>&1; then
    say "REFUSED. devenv update failed on the seed, so $REPO gets no seed pull request:"
    tail -n 15 "$seed_dir/update.log"
    rm -rf "$seed_dir"
    exit 1
  fi
  gate_bin=$(acknowledgement_shell "$seed_dir" "$seed_dir/verify.log" 'command -v cd-acknowledgement-gate') || gate_bin=
  if [ -z "$gate_bin" ]; then
    say "REFUSED. the seed does not give the acknowledgement-gate profile cd-acknowledgement-gate, so $REPO gets no seed pull request:"
    tail -n 15 "$seed_dir/verify.log"
    rm -rf "$seed_dir"
    exit 1
  fi
  say "the seed gives the acknowledgement-gate profile cd-acknowledgement-gate"
  if ! acknowledgement_shell "$seed_dir" "$seed_dir/manifest.log" 'cat "$CD_CALLER_MANIFEST"' >"$seed_manifest" ||
    ! jq -e '.callers | objects' "$seed_manifest" >/dev/null 2>&1; then
    say "REFUSED. the seed's devenv shell gave no caller manifest, so this run cannot render the callers that ci:commit:forge-workflows on the seed branch checks, and $REPO gets no seed pull request:"
    tail -n 15 "$seed_dir/manifest.log"
    rm -rf "$seed_dir"
    exit 1
  fi
  caller_manifest=$seed_manifest
  devenv_seeded=true
  cd_rev=$(lock_rev <"$seed_dir/devenv.lock")
  plan_file devenv.lock "$(base64 -w0 <"$seed_dir/devenv.lock")"
  pin_dir=$seed_dir
  pin_renderer "the seed's devenv shell"
  plan_file devenv.yaml "$(printf '%s\n' "$yaml_text" | base64 -w0)"
}

merge_request_caller() {
  cat <<EOF
name: merge-request
on:
  pull_request:
    types: [opened, synchronize, reopened]
concurrency:
  group: cd-environment-pr-\${{ github.event.pull_request.number }}
  cancel-in-progress: \${{ github.event.action != 'reopened' }}
jobs:
  cd-pipeline:
    uses: $CD_REPO/$MERGE_REQUEST_CALLEE@$1
    with:
      acceptance-budget: "600"
      commit-budget: "300"
      gate-reviewer: $PIPELINE_USER
      runs-on: nix-host-1cpu-2gb
EOF
  merge_request_secrets
}

merge_request_secrets() {
  local manifest=$caller_manifest secrets
  if [ -n "$manifest" ] && [ -r "$manifest" ] &&
    secrets=$(jq -ce '.callers["merge-request.yml"].secrets // {} | objects' "$manifest" 2>/dev/null); then
    [ "$secrets" != '{}' ] || return 0
    printf '    secrets:\n'
    jq -r 'to_entries[] | "      \(.key): \(.value)"' <<<"$secrets"
  fi
}

read_lock_rev() {
  lock_code=200
  if [ -z "$cd_rev" ]; then
    read_file "devenv.lock" "$BRANCH"
    lock_code=$code
    [ "$code" = 200 ] || return 1
    pin_lock=$(jq -r '.content // ""' "$response" | tr -d '\n' | base64 -d 2>/dev/null) || pin_lock=
    cd_rev=$(lock_rev <<<"$pin_lock")
  fi
  [[ $cd_rev =~ ^[0-9a-f]{40}$ ]]
}

callee_exists() {
  api GET "$forge_api/repos/$CD_REPO/contents/${2:-$MERGE_REQUEST_CALLEE}?ref=$1"
  [ "$code" = 200 ]
}

parse_uses() {
  local rest quote=
  [[ $1 =~ ^([[:space:]]*uses:[[:space:]]*)(.*)$ ]] || return 1
  uses_prefix=${BASH_REMATCH[1]}
  rest=${BASH_REMATCH[2]}
  case $rest in
    \"* | \'*)
      quote=${rest:0:1}
      rest=${rest:1}
      uses_prefix+=$quote
      ;;
  esac
  [[ $rest == "$CD_REPO/$MERGE_REQUEST_CALLEE@"* ]] || return 1
  rest=${rest#"$CD_REPO/$MERGE_REQUEST_CALLEE@"}
  [[ $rest =~ ^([0-9a-f]{40})([\"\']?([[:space:]].*)?)$ ]] || return 1
  uses_rev=${BASH_REMATCH[1]}
  uses_suffix=${BASH_REMATCH[2]}
}

caller_revs() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    if parse_uses "$line"; then echo "$uses_rev"; fi
  done < <(printf '%s' "$1")
}

repin_lines() {
  local line newline
  while :; do
    if IFS= read -r line; then
      newline=$'\n'
    elif [ -n "$line" ]; then
      newline=
    else
      break
    fi
    if parse_uses "$line"; then
      line="$uses_prefix$CD_REPO/$MERGE_REQUEST_CALLEE@$cd_rev$uses_suffix"
    fi
    printf '%s%s' "$line" "$newline"
  done < <(printf '%s' "$1")
}

repin_merge_request() {
  local text=$1 olds why new_text
  olds=$(caller_revs "$text" | sort -u)
  if [ -z "$olds" ]; then
    say "file $MERGE_REQUEST_FILE: left as it is"
    return 0
  fi
  if ! read_lock_rev; then
    if [ "$lock_code" != 200 ] && [ "$lock_code" != 404 ]; then
      refuse_code "reading devenv.lock on $REPO"
    fi
    say "file $MERGE_REQUEST_FILE: left as it is (it names $(tr '\n' ' ' <<<"$olds" | sed 's/ $//'), and devenv.lock on $BRANCH holds no 40-hex cd-pipeline rev to move it to)"
    return 0
  fi
  if [ "$olds" = "$cd_rev" ]; then
    say "file $MERGE_REQUEST_FILE: left as it is"
    return 0
  fi
  if ! callee_exists "$cd_rev"; then
    if [ "$code" != 404 ]; then
      refuse_code "reading $MERGE_REQUEST_CALLEE of $CD_REPO at $cd_rev"
    fi
    say "file $MERGE_REQUEST_FILE: left as it is (it names $(tr '\n' ' ' <<<"$olds" | sed 's/ $//'), and cd-pipeline at $cd_rev holds no $MERGE_REQUEST_CALLEE (HTTP $code))"
    return 0
  fi
  new_text=$(
    repin_lines "$text"
    printf x
  )
  new_text=${new_text%x}
  why=$(tr '\n' ' ' <<<"$olds" | sed 's/ $//')
  say "file $MERGE_REQUEST_FILE: repinned from $why to $cd_rev, the rev devenv.lock holds"
  plan_paths+=("$MERGE_REQUEST_FILE")
  plan_b64+=("$(printf '%s' "$new_text" | base64 -w0)")
  caller_repinned=true
}

content_text() {
  local text
  if text=$(jq -r '.content // ""' "$response" | tr -d '\n' | base64 -d 2>/dev/null && printf x); then
    printf '%s' "${text%x}"
  fi
}

calls_a_workflow() {
  [ "${REPO,,}" != "${CD_REPO,,}" ] || return 0
  grep -qE "^[[:space:]]*uses:[[:space:]]*[\"']?[^[:space:]\"'#]+\.ya?ml@" <<<"$1"
}

HAND_WRITTEN_WHY="it calls no reusable workflow: it is a hand-written copy of the pipeline, and a pin bump never brings it the changes to the reusable workflows"

plan_merge_request() {
  local text replacing=false
  read_file "$MERGE_REQUEST_FILE" "$BRANCH"
  case "$code" in
    200)
      text=$(
        content_text
        printf x
      )
      text=${text%x}
      if calls_a_workflow "$text"; then
        repin_merge_request "$text"
        return 0
      fi
      replacing=true
      ;;
    404) ;;
    *) refuse_code "reading $MERGE_REQUEST_FILE on $REPO" ;;
  esac
  if ! read_lock_rev && [ "$lock_code" != 200 ]; then
    refuse_code "reading devenv.lock on $REPO, which the merge-request caller's rev comes from"
  fi
  if ! [[ $cd_rev =~ ^[0-9a-f]{40}$ ]]; then
    say "REFUSED. devenv.lock on $REPO holds no 40-hex rev for the cd-pipeline input, so this run cannot write a merge-request caller that names the rev the lock holds."
    exit 1
  fi
  if ! callee_exists "$cd_rev"; then
    say "REFUSED. cd-pipeline at $cd_rev holds no $MERGE_REQUEST_CALLEE (HTTP $code), so that pin predates the reusable workflows and a merge-request caller cannot use it. Move the pin to a release that has them."
    exit 1
  fi
  if [ "$replacing" = true ]; then
    say "file $MERGE_REQUEST_FILE: replaced in the seed pull request by a caller of $MERGE_REQUEST_CALLEE at $cd_rev, because $HAND_WRITTEN_WHY"
    replaced_files+=("$MERGE_REQUEST_FILE")
  else
    say "file $MERGE_REQUEST_FILE: a caller of $MERGE_REQUEST_CALLEE at $cd_rev"
  fi
  plan_paths+=("$MERGE_REQUEST_FILE")
  plan_b64+=("$(merge_request_caller "$cd_rev" | base64 -w0)")
}

caller_entry() {
  local manifest=$caller_manifest holds=${2:-no $CALLER_DIR/$1.yml}
  if ! entry=$(jq -ce --arg f "$1.yml" '.callers[$f] | select(type == "object" and (.callee | type) == "string" and (.callee | test("^\\.cd/workflows/[a-z-]+\\.yml$")) and (.job | type) == "string" and (.job | test("^[a-z-]+$")))' "$manifest" 2>/dev/null); then
    say "REFUSED. $BRANCH of $REPO holds $holds, and the caller manifest $manifest lists no $1.yml caller, so this run cannot render it. Without the $1 caller, $REPO is not armed."
    exit 1
  fi
}

SHELL_MARK=forge-arm-shell-output-follows
acknowledgement_shell() {
  local out
  out=$(cd "$1" && devenv --profile acknowledgement-gate shell bash -- -c "echo $SHELL_MARK; $3" 2>"$2") || return 1
  [[ $out == *"$SHELL_MARK"* ]] || return 1
  printf '%s\n' "${out#*"$SHELL_MARK"$'\n'}"
}

pin_renderer() {
  render_bin=$(acknowledgement_shell "$pin_dir" "$pin_dir/renderer.log" 'command -v cd-forge-workflows') || render_bin=
  if [ -z "$render_bin" ]; then
    say "REFUSED. $1 gives the acknowledgement-gate profile no cd-forge-workflows, so this run cannot render the callers that ci:commit:forge-workflows at that pin checks, and $REPO gets no seed pull request:"
    tail -n 15 "$pin_dir/renderer.log"
    exit 1
  fi
  say "callers are rendered by $render_bin, from $1"
}

existing_pin_renderer() {
  command -v devenv >/dev/null 2>&1 || {
    say "REFUSED. rendering a caller for $REPO needs the cd-forge-workflows its devenv.lock pins, and finding it needs 'devenv', which is not on the PATH. Run this inside the devenv shell."
    exit 1
  }
  pin_dir=$(mktemp -d)
  if ! printf '%s\n' "$pin_yaml" | yq '.imports = ["cd-pipeline/nix"]' >"$pin_dir/devenv.yaml" 2>"$pin_dir/renderer.log"; then
    say "REFUSED. devenv.yaml on $REPO is not YAML this run can read, so it cannot find the cd-forge-workflows its devenv.lock pins."
    exit 1
  fi
  printf '%s\n' "$pin_lock" >"$pin_dir/devenv.lock"
  cat >"$pin_dir/devenv.nix" <<'EOF'
{ ... }: {
  cd-pipeline.records.prefix = "forge-arm.invalid/records";
  cd-pipeline.records.namespace = "forge-arm";
  cd-pipeline.verbs = { commit = { }; artifact = null; deploy = null; non-functional-requirements = null; acceptance = null; };
}
EOF
  git -C "$pin_dir" init -q
  pin_renderer "the devenv shell of the devenv.lock on $BRANCH"
}

render_caller() {
  local dir text status=0
  dir=$(mktemp -d)
  mkdir "$dir/checkout"
  if jq -c --arg f "$3.yml" '{callers: {($f): .}}' <<<"$1" >"$dir/manifest.json" &&
    jq -n --arg rev "$2" '{nodes: {"cd-pipeline": {locked: {type: "git", url: "https://forgejo.clarob.uk/rob/continuous-delivery", rev: $rev}}}, root: "root", version: 7}' >"$dir/checkout/devenv.lock" &&
    git -C "$dir/checkout" init -q &&
    git -C "$dir/checkout" remote add origin "${forge_api%/api/v1}/$REPO.git" &&
    (cd "$dir/checkout" && CD_FORGE_KIND=forgejo CD_CALLER_MANIFEST=$dir/manifest.json "$render_bin" write >/dev/null); then
    text=$(cat "$dir/checkout/$CALLER_DIR/$3.yml") || status=1
  else
    status=1
  fi
  rm -rf "$dir"
  [ "$status" = 0 ] || return 1
  printf '%s\n' "$text"
}

render_planned_caller() {
  local name=$1 replacing=$2
  if [ "$replacing" = true ]; then
    caller_entry "$name" "a $CALLER_DIR/$name.yml that calls no reusable workflow"
  else
    caller_entry "$name"
  fi
  caller_callee=$(jq -r .callee <<<"$entry")
  if ! read_lock_rev && [ "$lock_code" != 200 ]; then
    refuse_code "reading devenv.lock on $REPO, which the $name caller's rev comes from"
  fi
  if ! [[ $cd_rev =~ ^[0-9a-f]{40}$ ]]; then
    say "REFUSED. devenv.lock on $REPO holds no 40-hex rev for the cd-pipeline input, so this run cannot write a $name caller that names the rev the lock holds. Without the $name caller, $REPO is not armed."
    exit 1
  fi
  if ! callee_exists "$cd_rev" "$caller_callee"; then
    [ "$code" = 404 ] || refuse_code "reading $caller_callee of $CD_REPO at $cd_rev"
    say "REFUSED. cd-pipeline at $cd_rev holds no $caller_callee (HTTP $code), so a $name caller cannot use that pin. Move the pin to a release that has it. Without the $name caller, $REPO is not armed."
    exit 1
  fi
  [ -n "$render_bin" ] || existing_pin_renderer
  if ! caller_text=$(render_caller "$entry" "$cd_rev" "$name") || [ -z "$caller_text" ]; then
    say "REFUSED. cd-forge-workflows could not render the $name caller from the caller manifest at $cd_rev. Run this inside the devenv shell, which carries cd-forge-workflows. Without the $name caller, $REPO is not armed."
    exit 1
  fi
}

plan_callers() {
  local name f replacing
  for name in "${CALLERS[@]}"; do
    f=$CALLER_DIR/$name.yml
    replacing=false
    read_file "$f" "$BRANCH"
    case "$code" in
      200)
        if calls_a_workflow "$(content_text)"; then
          say "file $f: left as it is"
          continue
        fi
        replacing=true
        ;;
      404)
        if [ "$devenv_seeded" = false ] && [ "$devenv_nix_absent" = false ]; then
          say "file $f: missing on $BRANCH, and not seeded: $BRANCH holds devenv.nix, so the pin bump of $REPO writes the callers its own caller manifest lists"
          continue
        fi
        ;;
      *) refuse_code "reading $f on $REPO" ;;
    esac
    render_planned_caller "$name" "$replacing"
    if [ "$replacing" = true ]; then
      say "file $f: replaced in the seed pull request by a caller of $caller_callee at $cd_rev, because $HAND_WRITTEN_WHY"
      replaced_files+=("$f")
    else
      say "file $f: missing on $BRANCH, so a caller of $caller_callee at $cd_rev is seeded"
      callers_planned+=("$name")
    fi
    plan_paths+=("$f")
    plan_b64+=("$(printf '%s\n' "$caller_text" | base64 -w0)")
  done
}

OLD_SECRET=CD_PIPELINE_TOKEN

workflow_file() {
  case $1 in
    .forgejo/workflows/*.yml | .forgejo/workflows/*.yaml | .github/workflows/*.yml | .github/workflows/*.yaml) return 0 ;;
  esac
  return 1
}

reads_old_secret() {
  grep -qE "(^|[^A-Za-z0-9_.])secrets\.$OLD_SECRET([^A-Za-z0-9_]|$)" <<<"$1"
}

retire_old_secret() {
  local paths f i text readers=''
  api GET "$REPO_API/actions/secrets?limit=50"
  want_code 200 "listing the Actions secrets of $REPO"
  if ! jq -e --arg n "$OLD_SECRET" 'any(.[]?; .name == $n)' "$response" >/dev/null; then
    say "secret $OLD_SECRET: none on $REPO, so there is nothing to delete"
    return 0
  fi
  branch_paths
  while IFS= read -r f; do
    [ -n "$f" ] && workflow_file "$f" || continue
    read_file "$f" "$BRANCH"
    [ "$code" = 200 ] || refuse_code "reading $f on $REPO"
    text=$(content_text)
    ! reads_old_secret "$text" || readers+=${readers:+, }"$f on $BRANCH"
  done <<<"$paths"
  for i in "${!plan_paths[@]}"; do
    f=${plan_paths[$i]}
    workflow_file "$f" || continue
    text=$(base64 -d <<<"${plan_b64[$i]}" 2>/dev/null) || text=
    ! reads_old_secret "$text" || readers+=${readers:+, }"$f in the seed pull request"
  done
  if [ -n "$readers" ]; then
    say "secret $OLD_SECRET: kept, because a workflow still reads secrets.$OLD_SECRET: $readers. Run this command again once none reads it, and it deletes the secret."
    return 0
  fi
  api DELETE "$REPO_API/actions/secrets/$OLD_SECRET"
  case "$code" in
    204) say "secret $OLD_SECRET: deleted, since no workflow reads it: a cd-pipeline at v1.36.0 or later reads the token from Secret Manager" ;;
    404) say "secret $OLD_SECRET: none on $REPO, so there is nothing to delete" ;;
    *) refuse_code "deleting the $OLD_SECRET secret of $REPO" ;;
  esac
}

ACTION_DIR=.forgejo/actions
unused_actions=()

note_unused_actions() {
  local paths actions used name f i text refs='' planned after
  branch_paths
  actions=$({ grep -E '^\.forgejo/actions/[^/]+/action\.ya?ml$' <<<"$paths" || true; } | cut -d/ -f3 | sort -u)
  [ -n "$actions" ] || return 0
  while IFS= read -r f; do
    case $f in
      "$CALLER_DIR"/*.yml | "$CALLER_DIR"/*.yaml | "$ACTION_DIR"/*/action.yml | "$ACTION_DIR"/*/action.yaml) ;;
      *) continue ;;
    esac
    planned=
    for i in "${!plan_paths[@]}"; do
      [ "${plan_paths[$i]}" != "$f" ] || planned=${plan_b64[$i]}
    done
    if [ -n "$planned" ]; then
      text=$(base64 -d <<<"$planned" 2>/dev/null) || text=
    else
      read_file "$f" "$BRANCH"
      [ "$code" = 200 ] || refuse_code "reading $f on $REPO"
      text=$(content_text)
    fi
    refs+=$text$'\n'
  done <<<"$paths"
  if [ "${#plan_paths[@]}" -gt 0 ]; then
    after="once the seed pull request merges"
  else
    after="on $BRANCH"
  fi
  used=$({ grep -oE "\./\.forgejo/actions/[^/\"'[:space:]]+" <<<"$refs" || true; } | cut -d/ -f4 | sort -u)
  while IFS= read -r name; do
    if ! grep -qxF -- "$name" <<<"$used"; then
      say "directory $ACTION_DIR/$name: left as it is, though no workflow uses it $after. Remove it in a pull request of its own."
      unused_actions+=("$ACTION_DIR/$name")
    fi
  done <<<"$actions"
}

freeze_manifest() {
  cat <<'EOF'
[
  { "glob": "README.md", "category": "non-production" },
  { "glob": ".gitignore", "category": "non-production" }
]
EOF
}

plan_freeze_manifest() {
  read_file "$MANIFEST_FILE" "$BRANCH"
  case "$code" in
    200)
      say "file $MANIFEST_FILE: left as it is"
      return 0
      ;;
    404) ;;
    *) refuse_code "reading $MANIFEST_FILE on $REPO" ;;
  esac
  say "file $MANIFEST_FILE: a freeze manifest that marks README.md and .gitignore non-production"
  plan_paths+=("$MANIFEST_FILE")
  plan_b64+=("$(freeze_manifest | base64 -w0)")
  manifest_planned=true
}

gate_want=
gate_sha=
gate_refresh=false
gate_refreshed=false

gate_not_ready_why() {
  if [ "${REPO,,}" = "${CD_REPO,,}" ]; then
    echo "$CD_REPO holds the reusable workflow the gate calls, and its workflows change only through a pull request"
  elif [ "$lock_refreshed" = true ]; then
    echo "it goes beside the updated devenv.lock: on $BRANCH it would run under the old lock, older than $MIN_PIN"
  elif [ "$devenv_seeded" = true ] || [ "$devenv_nix_absent" = true ]; then
    echo "$BRANCH holds no devenv.nix yet, and the gate realises the devenv shell of $BRANCH, so there it would fail on every pull request until the seed merges"
  fi
}

plan_gates() {
  local name f replacing where why
  for name in "${GATES[@]}"; do
    f=$CALLER_DIR/$name.yml
    replacing=false
    read_file "$f" "$BRANCH"
    case "$code" in
      200)
        if calls_a_workflow "$(content_text)"; then
          say "file $f: left as it is"
          continue
        fi
        replacing=true
        where="calls no reusable workflow on $BRANCH"
        gate_sha=$(jq -r '.sha' "$response")
        ;;
      404)
        where="missing on $BRANCH"
        ;;
      *) refuse_code "reading $f on $REPO" ;;
    esac
    render_planned_caller "$name" "$replacing"
    why=$(gate_not_ready_why)
    if [ -z "$why" ]; then
      if [ "$replacing" = true ]; then
        say "file $f: $where, so it is replaced there by a caller of $caller_callee at $cd_rev, written as $PIPELINE_USER before any pull request, because $HAND_WRITTEN_WHY"
      else
        say "file $f: $where, so a caller of $caller_callee at $cd_rev is written there as $PIPELINE_USER before any pull request"
      fi
      gate_want=$(printf '%s\n' "$caller_text" | base64 -w0)
      gate_refresh=true
      continue
    fi
    say "file $f: $where, and a caller of $caller_callee at $cd_rev goes in the seed pull request, not to $BRANCH: $why"
    [ "$replacing" = true ] || freeze_absent=true
    [ "$replacing" != true ] || replaced_files+=("$f")
    plan_paths+=("$f")
    plan_b64+=("$(printf '%s\n' "$caller_text" | base64 -w0)")
  done
}

refresh_main_gate() {
  local f=$GATES_FILE message="ci: write the gates workflow of cd-pipeline [skip ci]"
  if [ -n "$gate_sha" ]; then
    api PUT "$REPO_API/contents/$f" \
      "$(jq -cn --arg c "$gate_want" --arg s "$gate_sha" --arg b "$BRANCH" --arg m "$message" '{content: $c, sha: $s, branch: $b, message: $m}')" \
      "$pipeline_auth_config"
    want_code 200 "updating $f on $BRANCH of $REPO as $PIPELINE_USER"
  else
    api POST "$REPO_API/contents/$f" \
      "$(jq -cn --arg c "$gate_want" --arg b "$BRANCH" --arg m "$message" '{content: $c, branch: $b, message: $m}')" \
      "$pipeline_auth_config"
    want_code 201 "creating $f on $BRANCH of $REPO as $PIPELINE_USER"
  fi
  gate_refreshed=true
  say "file $f: written to $BRANCH as $PIPELINE_USER, so every pull request from here on runs this gate"
}

remove_seed_branch_without_queueing_its_delete() {
  api DELETE "$REPO_API/branches/$SEED_RETIRED"
  case "$code" in
    204) say "branch $SEED_RETIRED: left by an earlier run, removed" ;;
    404) ;;
    *) refuse_code "deleting $SEED_RETIRED of $REPO" ;;
  esac
  api PATCH "$REPO_API/branches/$SEED_BRANCH" "$(jq -cn --arg n "$SEED_RETIRED" '{name: $n}')"
  want_code 204 "renaming $SEED_BRANCH of $REPO to $SEED_RETIRED"
  api DELETE "$REPO_API/branches/$SEED_RETIRED"
  want_code 204 "deleting $SEED_RETIRED of $REPO"
}

open_seed_pr() {
  local i existing number author url why='' replaced='' body listing
  api GET "$REPO_API/pulls?state=open&limit=50"
  want_code 200 "listing the open pull requests of $REPO"
  existing=$(jq -r --arg h "$SEED_BRANCH" '[.[] | select(.head.ref == $h)][0] | if . then "\(.number) \(.user.login) \(.html_url)" else "" end' "$response")
  if [ -n "$existing" ]; then
    read -r number author url <<<"$existing"
    if [ "$author" != "$PIPELINE_USER" ]; then
      why="$author opened it, and only a pull request that $PIPELINE_USER opens is spared the stop of the acknowledgement gate"
    elif [ "$gate_refreshed" = true ]; then
      why="its checks ran under the acknowledgement gate that $BRANCH held before this run"
    fi
    if [ -n "$why" ]; then
      api PATCH "$REPO_API/pulls/$number" '{"state":"closed"}'
      want_code 201 "closing seed pull request #$number of $REPO"
      say "seed pull request #$number: closed, because $why. A new one is opened as $PIPELINE_USER."
      replaced=$number
      existing=
    fi
  fi

  api GET "$REPO_API/branches/$SEED_BRANCH"
  case "$code" in
    200)
      if [ -z "$existing" ]; then
        say "branch $SEED_BRANCH: left over from a closed pull request, so it is renamed to $SEED_RETIRED, removed and made again from $BRANCH"
        remove_seed_branch_without_queueing_its_delete
        api POST "$REPO_API/branches" \
          "$(jq -cn --arg n "$SEED_BRANCH" --arg o "$BRANCH" '{new_branch_name: $n, old_branch_name: $o}')"
        want_code 201 "creating $SEED_BRANCH of $REPO"
      else
        say "branch $SEED_BRANCH: holds the open seed pull request, so it is updated"
        branch_retire_gitignore
      fi
      ;;
    404)
      api POST "$REPO_API/branches" \
        "$(jq -cn --arg n "$SEED_BRANCH" --arg o "$BRANCH" '{new_branch_name: $n, old_branch_name: $o}')"
      want_code 201 "creating $SEED_BRANCH of $REPO"
      say "branch $SEED_BRANCH: created from $BRANCH"
      ;;
    *) refuse_code "reading branch $SEED_BRANCH of $REPO" ;;
  esac

  for i in "${!plan_paths[@]}"; do
    branch_put "${plan_paths[$i]}" "${plan_b64[$i]}"
  done

  if [ -n "$existing" ]; then
    say "seed pull request #$number: already open at $url, updated"
  else
    listing=$(printf -- '- %s\n' "${plan_paths[@]}")
    body=$(printf 'Opened by forgejo/forge-arm.sh as %s. It carries what %s lacks so the repository can use cd-pipeline:\n\n%s\n\nIt merges through the required checks of the repository.' "$PIPELINE_USER" "$BRANCH" "$listing")
    if [ -n "$replaced" ]; then
      body+=$(printf '\n\nIt replaces #%s.' "$replaced")
    fi
    if [ "$lock_refreshed" = true ]; then
      body+=$(printf '\n\ndevenv.lock on %s locked cd-pipeline at %s, older than %s, %s. This pull request moves only the cd-pipeline input of devenv.lock, to %s, the rev the ref in devenv.yaml names. The gate runs from the devenv of %s, so until this pull request merges it runs under the old lock, on this pull request too. The gate is not a required check.' "$BRANCH" "$lock_old_rev" "$MIN_PIN" "$MIN_WHY" "$cd_rev" "$BRANCH")
    fi
    if [ "$caller_repinned" = true ]; then
      body+=$(printf '\n\nThe merge-request caller names the rev devenv.lock holds. It named an older rev before, so the reusable workflow ran older than the pin.')
    fi
    if [ "${#replaced_files[@]}" -gt 0 ]; then
      body+=$(printf '\n\nThese workflow files called no reusable workflow. Each was a hand-written copy of the pipeline, so a pin bump never brought it the changes to the reusable workflows of cd-pipeline. This pull request replaces each with the caller of its reusable workflow at the rev devenv.lock holds. After it merges, a pin bump and cd-forge-workflows write carry every later change:\n\n%s' "$(printf -- '- %s\n' "${replaced_files[@]}")")
    fi
    if [ "${#unused_actions[@]}" -gt 0 ]; then
      body+=$(printf '\n\nNo workflow uses these local actions once this pull request merges. This pull request leaves them as they are. Remove them in a pull request of their own:\n\n%s' "$(printf -- '- %s\n' "${unused_actions[@]}")")
    fi
    if [ "${#callers_planned[@]}" -gt 0 ]; then
      body+=$(printf '\n\nThe %s callers come from the caller manifest of nix/forge-callers.nix and name the rev devenv.lock holds. The main caller runs on every push to %s and moves releasable; the release and promotion callers run only when a human dispatches them.' "$(printf '%s, ' "${callers_planned[@]}" | sed 's/, $//')" "$BRANCH")
    fi
    case $seed_suite in
      python | bun)
        if [ "$seed_suite" = python ]; then
          body+=$(printf '\n\nThe seeded devenv.nix runs the python test suite on %s with pytest alone as ci:acceptance, and under coverage as cd-pipeline.coverage.run, so spec reach measures a later pull request that changes production code. Add the packages the tests import to its packages.' "$BRANCH")
        else
          body+=$(printf '\n\nThe seeded devenv.nix runs the %s test suite on %s under coverage, as ci:acceptance and as cd-pipeline.coverage.run, so spec reach measures a later pull request that changes production code. Add the packages the tests import to its packages.' "$seed_suite" "$BRANCH")
        fi
        ;;
      none | both)
        body+=$(printf '\n\n%s holds no single pytest or bun test suite, so the seeded devenv.nix keeps a placeholder ci:acceptance and sets no cd-pipeline.coverage.run. Every later pull request that changes production code fails ci:acceptance:spec-reach until the repository has tests and devenv.nix sets cd-pipeline.coverage.run to a script that runs them.' "$BRANCH")
        ;;
    esac
    if [ "$manifest_planned" = true ]; then
      body+=$(printf '\n\nThe freeze manifest names the files spec reach does not measure. Spec reach reads it from the base, so add the repository'"'"'s own non-code files to it in a pull request of their own, before the pull request that changes them.')
    fi
    if [ "$freeze_absent" = true ]; then
      body+=$(printf '\n\nSetup is not finished. %s holds no %s, so the gate job cannot report there and forge-setup did not require it. Next steps, in order:\n\n1. Merge this pull request.\n2. Re-run forge-ops, so it turns the gate check on.' "$BRANCH" "$GATES_FILE")
    fi
    api POST "$REPO_API/pulls" \
      "$(jq -cn --arg h "$SEED_BRANCH" --arg b "$BRANCH" --arg t "$SEED_TITLE" --arg d "$body" '{head: $h, base: $b, title: $t, body: $d}')" \
      "$pipeline_auth_config"
    want_code 201 "opening the seed pull request of $REPO as $PIPELINE_USER"
    number=$(jq -r '.number' "$response")
    url=$(jq -r '.html_url' "$response")
    say "seed pull request #$number: opened at $url"
  fi

  if [ "$freeze_absent" = true ]; then
    say "merge the seed pull request through the required checks of $REPO, then run this command again: forge-setup.sh then requires the gate job, whose workflow file the merge puts on $BRANCH."
  else
    say "merge the seed pull request through the required checks of $REPO."
  fi
}

read_file "devenv.yaml" "$BRANCH"
case "$code" in
  200) check_existing_devenv ;;
  404) seed_devenv ;;
  *) refuse_code "reading devenv.yaml on $REPO" ;;
esac

plan_gates
plan_merge_request
plan_callers
plan_freeze_manifest
note_unused_actions
retire_old_secret

setup_args+=(--forge "$forge_api" --agent-user "$agent_user")
say "running forge-setup.sh on $REPO"
FORGE_ADMIN_TOKEN=$token bash "$FORGE_SETUP" "${setup_args[@]}" "$REPO"

if [ "$gate_refresh" = true ]; then
  refresh_main_gate
fi

if [ "${#plan_paths[@]}" -gt 0 ]; then
  open_seed_pr
  exit 0
fi

say "$REPO is armed"
