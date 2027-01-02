#!/usr/bin/env bash
set -euo pipefail

NAME=forge-arm-lab
OWNER=rob
CD_NAME=continuous-delivery
LAB_TAG=v1.99.0
SEED_BRANCH=forge-arm-seed
OLD_ARM_REV=v1.67.1
SHAPES=(
  new
  new-pytest
  new-bun
  workload-pruner
  proton-drive-mount
  hand-written
  fos-rulings-research
  records-under
  records-set
  records-computed
  records-none
  pin-old
  pin-branch
  pin-no-train
  lock-old
  stale-caller
  upgrade
  cd-self
  empty
  queue-stop
)
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$HERE/.." && pwd)
CD_URL=$(jq -r '.nodes["cd-pipeline"].locked.url // ""' "$REPO_ROOT/devenv.lock")
CORPUS=$HERE/forge-arm-lab/corpus
GOLDEN=$HERE/forge-arm-lab/golden
ARM=$HERE/forge-arm.sh

say() { echo "$NAME: $*"; }

usage() {
  cat <<EOF
usage: forgejo/forge-arm-lab.sh [--bless] [<shape>]...

Starts a throwaway Forgejo on 127.0.0.1 under a mktemp directory, puts the
continuous-delivery tree on it as $OWNER/$CD_NAME at $LAB_TAG, makes one repository per
shape from forgejo/forge-arm-lab/corpus through the API, runs the real
forge-arm.sh on each, merges each seed pull request it opens and runs the arm
again, and compares what the arm printed and what the forge holds with
forgejo/forge-arm-lab/golden/<shape>.txt. It stops Forgejo and removes the
directory on exit. It reaches no other forge, except to clone $CD_URL once
before Forgejo starts.

The continuous-delivery tree is CD_ROOT when it names a checkout with its
history and v* tags. Otherwise the lab clones $CD_URL and checks out the
cd-pipeline rev this repository's devenv.lock holds, so a pin bump runs the lab
against the new release. queue-stop runs the cd-merge-queue on the PATH, which
the devenv shell takes from the same release.

Run it inside the devenv shell, which carries forgejo:

  devenv shell -- forgejo/forge-arm-lab.sh

  --bless   write what each shape gave to its golden instead of comparing.
  --required-contexts   test pin upgrades using Forgejo's real commit statuses.
                        Fetch fixture tags the CD tree lacks from its origin into the lab.
  <shape>   run only these shapes. The shapes: ${SHAPES[*]}.

It prints one "$NAME::<shape> is green|red, expected green" line per shape it
compares, the verdict line cd-pipeline reads from ci:acceptance.
EOF
}

bless=false
required_contexts=false
chosen=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --required-contexts)
      required_contexts=true
      shift
      ;;
    --bless)
      bless=true
      shift
      ;;
    -*)
      say "REFUSED. '$1' is not an option of this command."
      usage >&2
      exit 2
      ;;
    *)
      if ! printf '%s\n' "${SHAPES[@]}" | grep -qxF -- "$1"; then
        say "REFUSED. '$1' is not a shape. The shapes: ${SHAPES[*]}."
        exit 2
      fi
      chosen+=("$1")
      shift
      ;;
  esac
done
if [ "$required_contexts" = true ] && { [ "$bless" = true ] || [ "${#chosen[@]}" -gt 0 ]; }; then
  say "REFUSED. --required-contexts runs by itself."
  exit 2
fi
[ "${#chosen[@]}" -gt 0 ] || chosen=("${SHAPES[@]}")

for tool in forgejo git curl jq yq devenv base64 setsid cd-merge-queue; do
  command -v "$tool" >/dev/null 2>&1 || {
    say "REFUSED. '$tool' is not on the PATH. Run this inside the devenv shell: devenv shell -- forgejo/forge-arm-lab.sh"
    exit 1
  }
done
[ -n "${CD_CALLER_MANIFEST:-}" ] || {
  say "REFUSED. CD_CALLER_MANIFEST is not set, so forge-arm.sh cannot render the callers. Run this inside the devenv shell."
  exit 1
}

LAB=$(mktemp -d "${TMPDIR:-/tmp}/forge-arm-lab.XXXXXX")
forgejo_pid=
stop_lab() {
  if [ -n "$forgejo_pid" ] && kill -0 "$forgejo_pid" 2>/dev/null; then
    kill "$forgejo_pid" 2>/dev/null || true
    for _ in $(seq 1 50); do
      kill -0 "$forgejo_pid" 2>/dev/null || break
      sleep 0.1
    done
    kill -9 "$forgejo_pid" 2>/dev/null || true
  fi
  case $LAB in
    "${TMPDIR:-/tmp}"/forge-arm-lab.??????) rm -rf "$LAB" ;;
  esac
}
trap stop_lab EXIT

if [ -n "${CD_ROOT:-}" ]; then
  CD_ROOT=$(cd "$CD_ROOT" && pwd)
  say "the continuous-delivery tree is CD_ROOT, $CD_ROOT"
else
  cd_lock_rev=$(jq -er '.nodes["cd-pipeline"].locked.rev' "$REPO_ROOT/devenv.lock") || {
    say "REFUSED. devenv.lock of this repository locks no cd-pipeline rev, so the lab cannot tell which continuous-delivery tree to arm with."
    exit 1
  }
  CD_ROOT=$LAB/cd
  say "cloning $CD_URL at $cd_lock_rev, the cd-pipeline rev devenv.lock holds"
  git clone -q --no-checkout "$CD_URL" "$CD_ROOT"
  git -C "$CD_ROOT" -c advice.detachedHead=false checkout -q "$cd_lock_rev"
fi
export CD_TREE=$CD_ROOT
# The shapes stand on a Forgejo, whatever forge this repository's own pipeline runs on.
export CD_FORGE_KIND=forgejo
unset CD_TREE_RELEASE

if [ "$required_contexts" = true ]; then
  shopt -s inherit_errexit
  # shellcheck source=forgejo/forge-arm-lab/required-contexts.sh
  source "$HERE/forge-arm-lab/required-contexts.sh"
  fetch_required_context_pins "$LAB/pins.git"
fi

export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=false SSH_ASKPASS=false SSH_ASKPASS_REQUIRE=never
unset DISPLAY WAYLAND_DISPLAY AGENT_USER FORGE_API FORGE_SETUP CD_PIPELINE_TOKEN FORGE_ADMIN_TOKEN
git_config() {
  local n=${GIT_CONFIG_COUNT:-0}
  export "GIT_CONFIG_KEY_$n=$1" "GIT_CONFIG_VALUE_$n=$2"
  export GIT_CONFIG_COUNT=$((n + 1))
}
git_config credential.helper ''
git_config url.http://127.0.0.1:9/no-real-forge/.insteadOf https://forgejo.clarob.uk/
git_config url.http://127.0.0.1:9/no-real-forge-ssh/.insteadOf ssh://forgejo@forgejo.clarob.uk:2222/

free_port() {
  local port
  for _ in $(seq 1 50); do
    port=$((20000 + RANDOM % 20000))
    if ! (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      echo "$port"
      return 0
    fi
  done
  say "REFUSED. no free port on 127.0.0.1 after 50 tries."
  exit 1
}

PORT=$(free_port)
FORGE=http://127.0.0.1:$PORT
API=$FORGE/api/v1
case $API in
  http://127.0.0.1:*/api/v1) ;;
  *)
    say "REFUSED. the lab forge $API is not on 127.0.0.1."
    exit 1
    ;;
esac
WORK=$LAB/forgejo
INI=$WORK/custom/conf/app.ini
mkdir -p "$WORK/custom/conf" "$WORK/data" "$WORK/repos" "$LAB/home"

lab_forgejo() {
  env -i HOME="$LAB/home" PATH="$PATH" TZ=UTC FORGEJO_WORK_DIR="$WORK" FORGEJO_CUSTOM="$WORK/custom" forgejo --config "$INI" "$@"
}

cat >"$INI" <<EOF
APP_NAME = $NAME
RUN_MODE = prod
WORK_PATH = $WORK
[database]
DB_TYPE = sqlite3
PATH = $WORK/data/forgejo.db
[server]
HTTP_ADDR = 127.0.0.1
HTTP_PORT = $PORT
DOMAIN = 127.0.0.1
ROOT_URL = $FORGE/
DISABLE_SSH = true
START_SSH_SERVER = false
OFFLINE_MODE = true
APP_DATA_PATH = $WORK/data
[repository]
ROOT = $WORK/repos
[security]
INSTALL_LOCK = true
SECRET_KEY = $(lab_forgejo generate secret SECRET_KEY)
INTERNAL_TOKEN = $(lab_forgejo generate secret INTERNAL_TOKEN)
[oauth2]
JWT_SECRET = $(lab_forgejo generate secret JWT_SECRET)
[service]
DISABLE_REGISTRATION = true
[log]
MODE = console
LEVEL = Warn
[actions]
ENABLED = true
[mailer]
ENABLED = false
[session]
PROVIDER = file
[cron]
ENABLED = false
EOF

started=$(date +%s)
say "starting Forgejo $(lab_forgejo --version | awk '{print $3}') on $FORGE in $LAB"
lab_forgejo migrate >"$LAB/forgejo-admin.log" 2>&1
password=$(lab_forgejo generate secret SECRET_KEY | head -c 32)
make_user() {
  local user=$1
  shift
  lab_forgejo admin user create "$@" --username "$user" --password "$password" --email "$user@lab.invalid" --must-change-password=false >>"$LAB/forgejo-admin.log" 2>&1
  lab_forgejo admin user generate-access-token --username "$user" --token-name lab --scopes all --raw 2>>"$LAB/forgejo-admin.log"
}
OWNER_TOKEN=$(make_user "$OWNER" --admin)
PIPELINE_TOKEN=$(make_user cd-pipeline)
make_user rob-bot >/dev/null
make_user cd-renovate >/dev/null
setsid env -i HOME="$LAB/home" PATH="$PATH" TZ=UTC FORGEJO_WORK_DIR="$WORK" FORGEJO_CUSTOM="$WORK/custom" forgejo --config "$INI" web >"$LAB/forgejo-web.log" 2>&1 </dev/null &
forgejo_pid=$!
for _ in $(seq 1 300); do
  curl -fsS "$API/version" >/dev/null 2>&1 && break
  kill -0 "$forgejo_pid" 2>/dev/null || {
    say "REFUSED. Forgejo stopped before it answered:"
    tail -n 20 "$LAB/forgejo-web.log"
    exit 1
  }
  sleep 0.1
done
curl -fsS "$API/version" >/dev/null || {
  say "REFUSED. Forgejo did not answer on $API within 30 s."
  exit 1
}

response=$LAB/response
code=
api() {
  local method=$1 path=$2 body=${3:-}
  local args=(-sS -o "$response" -w '%{http_code}' -X "$method" -H "Authorization: token $OWNER_TOKEN" -H 'Content-Type: application/json')
  [ -z "$body" ] || args+=(--data "$body")
  code=$(curl "${args[@]}" "$API$path")
}
want() {
  [ "$code" = "$1" ] || {
    say "REFUSED. $2 answered HTTP $code, not $1:"
    head -c 2000 "$response"
    echo
    exit 1
  }
}

say "putting the continuous-delivery tree on the lab forge as $OWNER/$CD_NAME at $LAB_TAG"
CD_BARE=$WORK/repos/$OWNER/$CD_NAME.git
git init -q --bare -b main "$CD_BARE"
if [ "$required_contexts" = true ]; then
  put_required_context_pins "$CD_BARE" "$LAB/pins.git"
else
  git -C "$CD_BARE" fetch -q --no-tags "$CD_ROOT" "+HEAD:refs/heads/main" "+refs/tags/v*:refs/tags/v*"
  [ "$(git -C "$CD_BARE" rev-parse --is-shallow-repository)" = false ] || {
    say "REFUSED. the continuous-delivery tree is shallow, so the lab forge cannot compare the corpus locks with $LAB_TAG."
    exit 1
  }
fi
index=$LAB/cd-index
GIT_INDEX_FILE=$index git --git-dir="$CD_BARE" --work-tree="$CD_ROOT" read-tree main
GIT_INDEX_FILE=$index git --git-dir="$CD_BARE" --work-tree="$CD_ROOT" add -A
tree=$(GIT_INDEX_FILE=$index git --git-dir="$CD_BARE" write-tree)
CD_REV=$(git -C "$CD_BARE" rev-parse main)
if [ "$tree" != "$(git -C "$CD_BARE" rev-parse 'main^{tree}')" ]; then
  CD_REV=$(GIT_AUTHOR_NAME=$NAME GIT_AUTHOR_EMAIL=$NAME@lab.invalid GIT_AUTHOR_DATE="2001-09-09T01:46:40Z" GIT_COMMITTER_NAME=$NAME GIT_COMMITTER_EMAIL=$NAME@lab.invalid GIT_COMMITTER_DATE="2001-09-09T01:46:40Z" \
    git -C "$CD_BARE" commit-tree "$tree" -p main -m "$NAME: the working tree")
  git -C "$CD_BARE" update-ref refs/heads/main "$CD_REV"
fi
git -C "$CD_BARE" tag "$LAB_TAG" "$CD_REV"
git -C "$CD_BARE" tag stable "$CD_REV"
api POST "/admin/unadopted/$OWNER/$CD_NAME"
want 204 "adopting $OWNER/$CD_NAME"
api PATCH "/repos/$OWNER/$CD_NAME" '{"private":false}'
want 200 "making $OWNER/$CD_NAME public"
if [ "$required_contexts" = true ]; then
  test_required_contexts
  exit
fi
CD_SELF_LOCK_REV=$(jq -r '.nodes["cd-pipeline"].locked.rev // ""' "$CD_ROOT/devenv.lock")
CD_SELF_PIN=$(yq -r '.inputs["cd-pipeline"].url // ""' "$CD_ROOT/devenv.yaml" | sed -n 's#.*ref=refs/tags/\(v[0-9.]*\)$#\1#p')

OLD_ARM=$LAB/old-arm
mkdir -p "$OLD_ARM"
git -C "$CD_ROOT" archive "$OLD_ARM_REV" | tar -x -C "$OLD_ARM"
OLD_ARM_COMMIT=$(git -C "$CD_ROOT" rev-parse "$OLD_ARM_REV^{commit}")
# The old arm reads the callers of its release from CD_CALLER_MANIFEST and has no
# way to read them from its own tree, so give it the manifest $OLD_ARM_REV renders.
OLD_ARM_MANIFEST=$LAB/old-arm-manifest.json
old_arm_nixpkgs=$(jq -er '.nodes.nixpkgs.locked | "github:\(.owner)/\(.repo)/\(.rev)"' "$OLD_ARM/devenv.lock")
nix eval --impure --json --expr "let callers = import $OLD_ARM/nix/forge-callers.nix { inherit (builtins.getFlake \"$old_arm_nixpkgs\") lib; }; in callers.manifestFor callers.defaultForge \"source\"" >"$OLD_ARM_MANIFEST"

export FORGE_ADMIN_TOKEN=$OWNER_TOKEN
export PIPELINE_TOKEN_VALUE=$PIPELINE_TOKEN
OLD_ARM_REGISTRY_KEY=$(printf '%s' '{"type":"service_account","project_id":"lab"}' | base64 -w0)
export CD_PIPELINE_REF=$LAB_TAG

normalise() {
  local args=(-e "s#$FORGE#@FORGE@#g" -e "s#$CD_REV#<cd-rev>#g" -e "s#${CD_REV:0:12}#<cd-rev>#g" -e "s#/nix/store/[0-9a-z]\{32\}-source#/nix/store/<source>#g" -e "s#/nix/store/[0-9a-z]\{32\}-cd-builtins-[^/]*/#/nix/store/<cd-builtins>/#g")
  [ "$repo" != "$OWNER/upgrade" ] || args+=(-e "s#$OLD_ARM_COMMIT#<old-arm-rev>#g")
  [ -z "$CD_SELF_LOCK_REV" ] || args+=(-e "s#$CD_SELF_LOCK_REV#<cd-self-lock-rev>#g")
  [ -z "$CD_SELF_PIN" ] || [ "$repo" != "$OWNER/$CD_NAME" ] || args+=(-e "s#pinned at $CD_SELF_PIN)#pinned at <cd-self-pin>)#g")
  sed "${args[@]}"
}

out=
arm() {
  local label=$1 script=$2 rc=0 begun
  shift 2
  begun=$(date +%s)
  bash "$script" "$@" --forge "$API" "$repo" >"$LAB/arm.log" 2>&1 || rc=$?
  if grep -q 'forgejo\.clarob\.uk' "$LAB/arm.log"; then
    say "REFUSED. the arm named forgejo.clarob.uk on shape $shape, and the lab never reaches that forge:"
    grep 'forgejo\.clarob\.uk' "$LAB/arm.log"
    exit 1
  fi
  {
    echo "== $label: rc=$rc"
    normalise <"$LAB/arm.log"
    echo
  } >>"$out"
  say "  $label: rc=$rc in $(($(date +%s) - begun)) s"
  return "$rc"
}

seed_pr() {
  api GET "/repos/$repo/pulls?state=open&limit=50"
  want 200 "listing the pull requests of $repo"
  jq -r --arg b "$SEED_BRANCH" '[.[] | select(.head.ref == $b)][0].number // ""' "$response"
}

merge_seed() {
  local number=$1 style
  api GET "/repos/$repo"
  want 200 "reading $repo"
  style=$(jq -r '.default_merge_style' "$response")
  for _ in $(seq 1 50); do
    api POST "/repos/$repo/pulls/$number/merge" "$(jq -cn --arg s "$style" '{Do: $s, force_merge: true}')"
    [ "$code" = 405 ] || break
    sleep 0.2
  done
  echo "== $style merge of seed pull request #$number as $OWNER: HTTP $code" >>"$out"
  echo >>"$out"
  want 200 "merging seed pull request #$number of $repo"
}

clone=
fetch_repo() {
  git -C "$clone" -c "http.extraHeader=Authorization: token $OWNER_TOKEN" fetch -q --prune "$FORGE/$repo.git" '+refs/heads/*:refs/heads/*'
}

describe() {
  local ref=$1 path=$2 blob cd_blob
  blob=$(git -C "$clone" rev-parse "$ref:$path")
  cd_blob=$(git -C "$CD_BARE" rev-parse -q --verify "$CD_REV:$path" 2>/dev/null || true)
  if [ "$blob" = "$cd_blob" ]; then
    echo "$path: same as $OWNER/$CD_NAME"
  elif [ -f "$fixture/$path" ] && [ "$blob" = "$(git hash-object "$fixture/$path")" ]; then
    echo "$path: as the fixture"
  elif [ "$path" = devenv.lock ]; then
    git -C "$clone" show "$ref:$path" | jq -r '"devenv.lock: inputs \(.nodes | keys - ["root"] | join(" ")); cd-pipeline locked at \(.nodes["cd-pipeline"].locked | "\(.rev) \(.ref // "") from \(.url)")"' | normalise
  else
    echo "$path:"
    git -C "$clone" show "$ref:$path" | normalise | sed 's/^/  | /'
  fi
}

record_files() {
  local label=$1 status path
  fetch_repo
  local same="^$^"
  [ "$repo" != "$OWNER/$CD_NAME" ] || same=": same as $OWNER/$CD_NAME\$"
  echo "== files on main $label" >>"$out"
  git -C "$clone" ls-tree -r --name-only main | while IFS= read -r path; do
    describe main "$path"
  done | { grep -v -e "$same" || true; } >>"$out"
  if git -C "$clone" rev-parse -q --verify "refs/heads/$SEED_BRANCH" >/dev/null; then
    echo "== files $SEED_BRANCH changes from main $label" >>"$out"
    git -C "$clone" diff --no-renames --name-status main "$SEED_BRANCH" | while IFS=$'\t' read -r status path; do
      case $status in
        D) echo "$path: deleted" ;;
        *) describe "$SEED_BRANCH" "$path" ;;
      esac
    done >>"$out"
  fi
  echo >>"$out"
}

record_forge() {
  {
    echo "== forge state"
    api GET "/repos/$repo"
    jq -S '{default_merge_style, allow_squash_merge, allow_merge_commits, allow_rebase, allow_rebase_explicit, allow_fast_forward_only_merge}' "$response"
    api GET "/repos/$repo/collaborators"
    printf 'collaborators:'
    jq -r '[.[].login] | sort | map(" " + .) | join("")' "$response"
    api GET "/repos/$repo/actions/secrets?limit=50"
    printf 'secrets:'
    jq -r '[.[].name] | sort | map(" " + .) | join("")' "$response"
    api GET "/repos/$repo/branch_protections"
    echo "branch protections:"
    jq -S 'map(del(.created_at, .updated_at)) | sort_by(.rule_name)' "$response"
    api GET "/repos/$repo/tag_protections"
    echo "tag protections:"
    jq -S 'map(del(.id, .created_at, .updated_at)) | sort_by(.name_pattern)' "$response"
    api GET "/repos/$repo/pulls?state=all&limit=50"
    echo "pull requests:"
    jq -r --arg code "$code" 'if type == "array" then (sort_by(.number) | .[] | "#\(.number) \(.state) merged=\(.merged) by \(.user.login) from \(.head.ref): \(.title)") else "HTTP \($code): \(tojson)" end' "$response"
  } | normalise >>"$out"
}

layers_of() {
  case $1 in
    new | upgrade | cd-self | empty | queue-stop) ;;
    records-* | pin-*) echo "workload-pruner $1" ;;
    lock-old) echo "fos-rulings-research lock-old" ;;
    stale-caller) echo "fos-rulings-research stale-caller" ;;
    hand-written) echo "proton-drive-mount hand-written" ;;
    *) echo "$1" ;;
  esac
}

make_repo() {
  local layer src body
  mkdir -p "$fixture"
  for layer in $(layers_of "$shape"); do
    while IFS= read -r -d '' src; do
      body=${src#"$CORPUS/$layer/"}
      mkdir -p "$(dirname "$fixture/${body%.in}")"
      sed "s#@FORGE@#$FORGE#g" "$src" >"$fixture/${body%.in}"
    done < <(find "$CORPUS/$layer" -type f -name '*.in' -print0)
  done
  if [ "$shape" = empty ]; then
    api POST /user/repos '{"name": "empty", "auto_init": false, "default_branch": "main"}'
    want 201 "creating the empty $repo"
    api GET "/repos/$repo"
    want 200 "reading $repo"
    echo "== lab: $repo before the arm: $(jq -c '{empty}' "$response")" >>"$out"
    echo >>"$out"
    return 0
  fi
  [ -n "$(layers_of "$shape")" ] || return 0
  api POST /user/repos "$(jq -cn --arg n "$shape" '{name: $n, auto_init: true, default_branch: "main"}')"
  want 201 "creating $repo"
  body=$(cd "$fixture" && find . -type f -print0 | sort -z | while IFS= read -r -d '' src; do
    jq -cn --arg p "${src#./}" --arg c "$(base64 -w0 <"$src")" '{operation: "create", path: $p, content: $c}'
  done | jq -cs '{branch: "main", message: "fixture", files: .}')
  api POST "/repos/$repo/contents" "$body"
  want 201 "putting the fixture on $repo"
}

arm_until_armed() {
  local script=$1 label=$2 number
  shift 2
  arm "$label" "$script" "$@" || return 0
  record_files "after $label"
  number=$(seed_pr)
  if [ -z "$number" ]; then
    arm "$label again, nothing left to do" "$script" || true
    return 0
  fi
  arm "$label again, seed pull request #$number open" "$script" || return 0
  merge_seed "$number"
  arm "$label after the merge" "$script" || return 0
  record_files "after $label after the merge"
}

QUEUE_LABELS=(needs-rebase in-merge-train merge-train-failed)
QUEUE_CONTEXT=lab-ci
QUEUE_GATE="gates / cd-gates (pull_request_target)"

pipeline_api() {
  local method=$1 path=$2 body=${3:-}
  local args=(-sS -o "$response" -w '%{http_code}' -X "$method" -H "Authorization: token $PIPELINE_TOKEN" -H 'Content-Type: application/json')
  [ -z "$body" ] || args+=(--data "$body")
  code=$(curl "${args[@]}" "$API$path")
}

record_pull() {
  local number=$1 label=$2
  {
    echo "== $label"
    api GET "/repos/$repo/pulls/$number"
    want 200 "reading pull request #$number of $repo"
    jq -r '"#\(.number) \(.state) merged=\(.merged) labels:\([.labels[].name] | sort | map(" " + .) | join(""))"' "$response"
    api GET "/repos/$repo/pulls/$number/reviews"
    want 200 "listing the reviews of pull request #$number of $repo"
    jq -r '.[] | "review by \(.user.login): \(.state) official=\(.official) stale=\(.stale) dismissed=\(.dismissed)"' "$response"
    echo
  } >>"$out"
}

queue() {
  local label=$1 rc=0
  (cd "$LAB/queue-work" && env FJ_TOKEN="$PIPELINE_TOKEN" GITHUB_SERVER_URL="$FORGE" GITHUB_REPOSITORY="$repo" "$QUEUE" advance) >"$LAB/queue.log" 2>&1 || rc=$?
  {
    echo "== $label: rc=$rc"
    grep -v -x -F '::add-mask::'"$PIPELINE_TOKEN" "$LAB/queue.log" | sed -E 's/\b[0-9a-f]{40}\b/<sha>/g; s/review [0-9]+ by/review <id> by/g' | normalise
    echo
  } >>"$out"
  say "  $label: rc=$rc"
}

run_queue_stop() {
  local number sha label body review
  QUEUE=$(command -v cd-merge-queue)
  api POST /user/repos "$(jq -cn --arg n "$shape" '{name: $n, auto_init: true, default_branch: "main"}')"
  want 201 "creating $repo"
  api PUT "/repos/$repo/collaborators/cd-pipeline" '{"permission":"write"}'
  want 204 "giving cd-pipeline write on $repo"
  for label in "${QUEUE_LABELS[@]}"; do
    api POST "/repos/$repo/labels" "$(jq -cn --arg n "$label" '{name: $n, color: "#5319e7"}')"
    want 201 "creating the label $label on $repo"
  done
  api POST "/repos/$repo/branch_protections" "$(jq -cn --arg c "$QUEUE_CONTEXT" '{rule_name: "main", block_on_rejected_reviews: true, enable_status_check: true, status_check_contexts: [$c]}')"
  want 201 "protecting main of $repo"
  body=$(jq -cn --arg c "$(printf 'one\n' | base64 -w0)" '{branch: "main", new_branch: "change", message: "the change", files: [{operation: "create", path: "change.txt", content: $c}]}')
  api POST "/repos/$repo/contents" "$body"
  want 201 "putting the change on a branch of $repo"
  api POST "/repos/$repo/pulls" '{"head":"change","base":"main","title":"the change"}'
  want 201 "opening the pull request of $repo"
  number=$(jq -r .number "$response")
  sha=$(jq -r .head.sha "$response")
  api POST "/repos/$repo/statuses/$sha" "$(jq -cn --arg c "$QUEUE_CONTEXT" '{state: "pending", context: $c}')"
  want 201 "marking CI pending on #$number"
  api POST "/repos/$repo/pulls/$number/merge" '{"Do":"squash","merge_when_checks_succeed":true}'
  echo "== $OWNER schedules #$number to merge when checks succeed: HTTP $code" >>"$out"
  pipeline_api POST "/repos/$repo/pulls/$number/reviews" '{"event":"REQUEST_CHANGES","body":"lab: the acknowledgement stop"}'
  want 200 "posting the stop on #$number as cd-pipeline"
  git -C "$clone" -c "http.extraHeader=Authorization: token $OWNER_TOKEN" fetch -q "$FORGE/$repo.git" +refs/heads/change:refs/heads/change
  body=$(printf 'two\n' | git -C "$clone" hash-object -w --stdin)
  body=$( (git -C "$clone" ls-tree change && printf '100644 blob %s\tlater.txt\n' "$body") | git -C "$clone" mktree)
  sha=$(GIT_AUTHOR_NAME=$NAME GIT_AUTHOR_EMAIL=$NAME@lab.invalid GIT_COMMITTER_NAME=$NAME GIT_COMMITTER_EMAIL=$NAME@lab.invalid \
    git -C "$clone" commit-tree -p change -m "a later push" "$body")
  git -C "$clone" -c "http.extraHeader=Authorization: token $OWNER_TOKEN" push -q "$FORGE/$repo.git" "$sha:refs/heads/change"
  for _ in $(seq 1 100); do
    api GET "/repos/$repo/pulls/$number/reviews"
    want 200 "listing the reviews of #$number"
    [ "$(jq -r '[.[] | select(.stale)] | length' "$response")" = 0 ] || break
    sleep 0.1
  done
  api POST "/repos/$repo/statuses/$sha" "$(jq -cn --arg c "$QUEUE_CONTEXT" '{state: "success", context: $c}')"
  want 201 "marking CI green on #$number"
  record_pull "$number" "#$number after a later push made the stop stale, with CI green"
  for _ in $(seq 1 100); do
    api POST "/repos/$repo/pulls/$number/merge" '{"Do":"squash"}'
    [ "$(jq -r '.message // empty' "$response")" = "Please try again later" ] || break
    sleep 0.1
  done
  echo "== $OWNER merges #$number: HTTP $code $(jq -r '.message // empty' "$response")" >>"$out"
  echo >>"$out"
  git init -q "$LAB/queue-work"
  queue "the queue with #$number waiting"
  api GET "/repos/$repo/labels"
  want 200 "listing the labels of $repo"
  api POST "/repos/$repo/issues/$number/labels" "$(jq -c '{labels: [.[] | select(.name == "in-merge-train") | .id]}' "$response")"
  want 200 "putting #$number on the train by hand"
  queue "the queue with #$number on the train"
  record_pull "$number" "#$number after the queue"
  api GET "/repos/$repo/pulls/$number/reviews"
  want 200 "listing the reviews of #$number"
  review=$(jq -r '.[0].id' "$response")
  # An armed repository requires the gates job, which refuses a pull request of two
  # commits. Without it Forgejo merges #$number itself when the stop goes, in a race
  # with the queue below.
  api POST "/repos/$repo/statuses/$sha" "$(jq -cn --arg c "$QUEUE_GATE" '{state: "failure", context: $c}')"
  want 201 "marking the gates job red on #$number"
  api PATCH "/repos/$repo/branch_protections/main" "$(jq -cn --arg c "$QUEUE_CONTEXT" --arg g "$QUEUE_GATE" '{status_check_contexts: [$c, $g]}')"
  want 200 "requiring the gates job on main of $repo"
  api POST "/repos/$repo/pulls/$number/reviews/$review/dismissals" '{"message":"lab: read"}'
  want 200 "dismissing the stop on #$number as $OWNER"
  queue "the queue after $OWNER dismissed the stop"
  record_pull "$number" "#$number after the queue boarded it"
}

run_shape() {
  local begun
  begun=$(date +%s)
  repo=$OWNER/$shape
  [ "$shape" != cd-self ] || repo=$OWNER/$CD_NAME
  fixture=$LAB/fixture/$shape
  out=$LAB/actual/$shape.txt
  mkdir -p "$LAB/actual"
  clone=$LAB/clone/$shape
  git init -q --bare "$clone"
  : >"$out"
  say "shape $shape: $repo"
  make_repo
  case $shape in
    queue-stop) run_queue_stop ;;
    new) arm_until_armed "$ARM" "arm --create" --create ;;
    upgrade)
      CD_CALLER_MANIFEST=$OLD_ARM_MANIFEST CD_PIPELINE_REF=$OLD_ARM_REV REGISTRY_KEY_VALUE=$OLD_ARM_REGISTRY_KEY arm_until_armed "$OLD_ARM/forgejo/forge-arm.sh" "arm of $OLD_ARM_REV --create" --create
      arm_until_armed "$ARM" "arm"
      ;;
    *) arm_until_armed "$ARM" "arm" ;;
  esac
  record_forge
  say "  shape $shape took $(($(date +%s) - begun)) s"
}

failed=()
for shape in "${chosen[@]}"; do
  run_shape
  if [ "$bless" = true ]; then
    mkdir -p "$GOLDEN"
    cp "$out" "$GOLDEN/$shape.txt"
    say "  wrote $GOLDEN/$shape.txt"
  elif diff -u --label "golden/$shape.txt" --label "lab/$shape.txt" "$GOLDEN/$shape.txt" "$out"; then
    echo "$NAME::$shape is green, expected green"
  else
    failed+=("$shape")
    echo "$NAME::$shape is red, expected green"
  fi
done

say "${#chosen[@]} shape(s) in $(($(date +%s) - started)) s"
if [ "${#failed[@]}" -gt 0 ]; then
  say "REFUSED. ${#failed[@]} of ${#chosen[@]} shape(s) differ from their golden: ${failed[*]}. Run with --bless to accept what the lab gave, then review the golden diff."
  exit 1
fi
[ "$bless" = true ] || say "${#chosen[@]} shape(s) match their golden"
