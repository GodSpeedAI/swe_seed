#!/usr/bin/env bash
# Tests for the run: step scripts in .github/workflows/release.yml.
#
# Four step scripts are extracted VERBATIM from the workflow file and executed
# against a fixture-serving fake `gh` in a temp dir that is prepended to PATH
# for the child process only. The fake applies `--jq` expressions with the real
# jq binary, exactly like `gh api` does, and never execs anything found on
# PATH (the only external program it runs is the absolute-path jq handed to it
# via FAKE_GH_JQ). A missing ref fixture is answered like the real `gh` (a 404
# on stderr, exit 1); a marker file under the fixture's fail/ directory makes
# an endpoint class answer like an API failure (exit 1).
#
# Covered behavior:
#   resolve  fresh path   release_created=true -> verify + emit job outputs;
#                         refuses while another draft is pending
#   resolve  resume path  exactly one pending vX.Y.Z draft -> verify + outputs
#   resolve  fail-closed  bad sha, unreachable commit, tag/commit mismatch,
#                         0 or >1 pending drafts, and every failed API call
#   ci-gate               green push CI run required for exactly the release
#                         commit; other events, commits and workflows do not
#                         count; polling; timeout
#   publish guard         the release is still the draft for the built commit;
#                         already published at that commit -> nothing to do;
#                         anything else refused
#   publish step          the release must still be the draft for the built
#                         commit, and the tag absent or at it, when written;
#                         the tag is read again after publication
#   output pairing        keys written to $GITHUB_OUTPUT by resolve == keys
#                         the workflow YAML reads from the step and passes
#                         to downstream jobs
#
# Every case asserts the script's exit status. A refusal must also say why
# ("ERROR: ..." in the log): a crash is not a refusal.
#
# Only the constant deadline (35*60 -> 2) and the poll sleep (30 -> 0.5) of
# the ci-gate script are shortened for local speed; everything else is the
# workflow's own text.
#
# Usage: scripts/tests/release-workflow.test.sh
#        RELEASE_YML=/path/to/copy release-workflow.test.sh  (for RED demos)
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RELEASE_YML="${RELEASE_YML:-$ROOT/.github/workflows/release.yml}"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

[ -f "$RELEASE_YML" ] || die "workflow not found: $RELEASE_YML"
JQ_BIN="$(command -v jq)" || die "jq is required"
# A shim (mise, asdf) needs its manager's own environment, which the steps, run
# under `env -i`, do not have: a jq found through a shims directory is replaced
# by the binary mise manages, or by the plain one of the default PATH.
case "$JQ_BIN" in
  */shims/jq)
    shim="$JQ_BIN"
    JQ_BIN="$(mise which jq 2>/dev/null)" || JQ_BIN="$(command -v -p jq)" \
      || die "jq is only a shim here ($shim); a plain jq is needed"
    [ "$JQ_BIN" != "$shim" ] || die "the jq on the default PATH is the shim itself"
    echo "note: using $JQ_BIN instead of the shim $shim"
    ;;
esac

# --- extraction -------------------------------------------------------------

# extract_run_block <step-anchor-regex>: print the run: block of the first
# step whose line matches the anchor, deindented to column 0.
extract_run_block() {
  awk -v anchor="$1" '
    !armed && $0 ~ anchor { armed = 1; next }
    armed && !inblk && /^[ ]*run:[ ]*\|[ ]*$/ {
      ind = index($0, "run:") - 1
      inblk = 1
      next
    }
    inblk {
      if ($0 ~ /^[ \t]*$/) { print ""; next }
      match($0, /[^ \t]/)
      if (RSTART - 1 <= ind) exit # dedent: the block ended
      if (cindent == 0) cindent = RSTART - 1
      print substr($0, cindent + 1)
    }
  ' "$RELEASE_YML"
}

# --- fake gh ----------------------------------------------------------------

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/out" "$WORK/fix" "$WORK/jq-bin"
# The steps call jq by name, and it may live outside the system directories.
ln -s "$JQ_BIN" "$WORK/jq-bin/jq"
SYSBIN="$WORK/jq-bin:/usr/bin:/bin"

# The files of a complete v0.3.0, as the publish job lists them.
PACKAGES="$(awk '/^      PACKAGES: \|$/ {on=1; next} on && /^        / {sub(/^        /, ""); print; next} {on=0}' "$RELEASE_YML" \
  | sed 's/\${{ needs\.release-please\.outputs\.version }}/0.3.0/')"
# Written out here as well: a wrong name in the workflow must not become the
# expectation. These are the names native-candidate.yml gives its artifacts.
EXPECTED_PACKAGES="SHA256SUMS
swe-seed-0.3.0-aarch64-apple-darwin.tar.gz
swe-seed-0.3.0-aarch64-unknown-linux-gnu.tar.gz
swe-seed-0.3.0-x86_64-apple-darwin.tar.gz
swe-seed-0.3.0-x86_64-pc-windows-msvc.zip
swe-seed-0.3.0-x86_64-unknown-linux-gnu.tar.gz
swe-seed_0.3.0_amd64.deb
swe-seed_0.3.0_arm64.deb"
[ "$PACKAGES" = "$EXPECTED_PACKAGES" ] || die "the publish job lists other packages than the build makes: $PACKAGES"
FIX="$WORK/fix"

cat >"$WORK/bin/gh" <<'FAKE'
#!/usr/bin/env bash
# Fixture-serving fake gh. Serves JSON fixtures keyed by REST endpoint and
# applies --jq with the real jq (like gh api). No exec of PATH commands.
set -euo pipefail
FIX="${FAKE_GH_FIX:?}"
JQ="${FAKE_GH_JQ:?}"
REPO="${GH_REPO:?}"

CALLS="$FIX/.call-count"
n=0
if [ -f "$CALLS" ]; then
  n="$(cat "$CALLS")"
fi
n=$((n + 1))
echo "$n" >"$CALLS"

die() {
  echo "fake gh: $*" >&2
  exit 1
}

# failing <class>: true when the test asked for this endpoint class to fail
# like an API error.
failing() { [ -e "$FIX/fail/$1" ]; }

api_failure() {
  echo "gh: upstream request timeout (HTTP 502) (https://api.github.com)" >&2
  exit 1
}

serve() { # <fixture-relative-path>
  local f="$FIX/$1"
  [ -f "$f" ] || die "no fixture for $1 (endpoint: $*)"
  cat "$f"
}

case "${1:-}" in
api) shift ;;
release)
  # gh release <upload|edit> <tag> ...: the call is recorded; nothing is written.
  printf '%s\n' "$*" >>"$FIX/release-calls"
  # Publishing is what creates the tag, at the target commit. FAKE_TAG_FLIPS_TO
  # makes it appear at another commit instead, as a writer acting in the
  # instant of publication would.
  # FAKE_PUBLISHED_ON_UPLOAD=1: someone publishes the release while its
  # packages are being attached.
  if [ "$2" = upload ] && [ -n "${FAKE_PUBLISHED_ON_UPLOAD:-}" ]; then
    # Not `sed -i`: BSD sed reads its next argument as a backup suffix.
    sed 's/"draft": true/"draft": false/' "$FIX/releases.json" >"$FIX/releases.json.tmp"
    mv "$FIX/releases.json.tmp" "$FIX/releases.json"
  fi
  if [ "$2" = upload ]; then # attached, replacing files of the same name
    for file in "${@:4}"; do
      [ "$file" != --clobber ] || continue
      "$JQ" --arg tag "$3" --arg name "${file##*/}" 'map(if .tag_name == $tag
        then .assets = ([.assets[] | select(.name != $name)] + [{name: $name, state: "uploaded"}]) else . end)' \
        "$FIX/releases.json" >"$FIX/releases.json.tmp"
      mv "$FIX/releases.json.tmp" "$FIX/releases.json"
    done
  fi
  # FAKE_DELETED_ON=<upload|edit>: someone deletes a package right after it.
  if [ "$2" = "${FAKE_DELETED_ON:-}" ]; then
    "$JQ" 'map(.assets |= map(select(.name != "SHA256SUMS")))' "$FIX/releases.json" >"$FIX/releases.json.tmp"
    mv "$FIX/releases.json.tmp" "$FIX/releases.json"
  fi
  # FAKE_UPLOAD_FAILS=1: every file arrives, but gh reports a failure.
  if [ "$2" = upload ] && [ -n "${FAKE_UPLOAD_FAILS:-}" ]; then
    api_failure
  fi
  if [ "$2" = edit ]; then # gh release <edit> <tag> ...
    if [[ " $* " == *" --draft=false "* ]]; then
      "$JQ" --arg tag "$3" 'map(if .tag_name == $tag then .draft = false else . end)' "$FIX/releases.json" >"$FIX/releases.json.tmp"
      mv "$FIX/releases.json.tmp" "$FIX/releases.json"
    fi
    tag="$3" at=""
    while [ "$#" -gt 1 ]; do
      [ "$1" != --target ] || at="$2"
      shift
    done
    printf '{"object": {"type": "commit", "sha": "%s"}}\n' "${FAKE_TAG_FLIPS_TO:-$at}" >"$FIX/ref-tags/$tag.json"
    # FAKE_PUBLISH_UNCONFIRMED=1: the release is public, but gh reports a failure.
    [ -z "${FAKE_PUBLISH_UNCONFIRMED:-}" ] || api_failure
  fi
  exit 0
;;
*) die "fake gh only supports: api, release (got: $*)" ;;
esac
if [ "${1:-}" = "--paginate" ]; then
  shift
fi
endpoint="${1:?}"
shift
expr=""
while [ $# -gt 0 ]; do
  case "$1" in
  --jq)
    expr="${2:?}"
    shift 2
    ;;
  *) shift ;;
  esac
done

body=""
filtered=""
case "$endpoint" in
"repos/$REPO")
  body="$(serve repo.json)"
  ;;
"repos/$REPO/compare/"*)
  body="$(serve "compare/${endpoint##*...}.json")"
  ;;
"repos/$REPO/git/ref/tags/"*)
  failing ref-tags && api_failure
  if [ ! -f "$FIX/ref-tags/${endpoint##*/}.json" ]; then
    # What the real gh prints for a ref that does not exist.
    echo "gh: Not Found (HTTP 404)" >&2
    exit 1
  fi
  body="$(serve "ref-tags/${endpoint##*/}.json")"
  # FAKE_GONE_AFTER_TAG=1: someone deletes the release while the tag is read.
  [ -z "${FAKE_GONE_AFTER_TAG:-}" ] || printf '[]\n' >"$FIX/releases.json"
  ;;
"repos/$REPO/git/tags/"*)
  body="$(serve "git-tags/${endpoint##*/}.json")"
  ;;
"repos/$REPO/releases"*)
  failing releases && api_failure
  body="$(serve releases.json)"
  ;;
"repos/$REPO/actions/runs"*)
  # The API answers only the runs whose head is the requested commit.
  failing runs && api_failure
  base="runs.json"
  if [ "$n" -ge 2 ] && [ -f "$FIX/runs-next.json" ]; then # poll flip
    base="runs-next.json"
  fi
  sha="${endpoint#*head_sha=}"
  sha="${sha%%&*}"
  body="$("$JQ" -c --arg sha "$sha" '.workflow_runs |= map(select(.head_sha == $sha))' <"$FIX/$base")"
  ;;
*)
  die "unexpected endpoint: $endpoint"
  ;;
esac

if [ -n "$expr" ]; then
  "$JQ" -r "$expr" <<<"$body"
else
  printf '%s\n' "$body"
fi
FAKE
chmod +x "$WORK/bin/gh"

# --- step scripts under test ------------------------------------------------

RESOLVE_SH="$WORK/resolve.sh"
CIGATE_SH="$WORK/cigate.sh"
GUARD_SH="$WORK/guard.sh"
PUBLISH_SH="$WORK/publish.sh"
extract_run_block '- id: resolve$' >"$RESOLVE_SH"
extract_run_block '- name: Wait for a green CI run' >"$CIGATE_SH"
extract_run_block '- name: The release is still the draft this run resolved' >"$GUARD_SH"
extract_run_block '- name: Attach the packages and publish the release' >"$PUBLISH_SH"
for script in "$RESOLVE_SH" "$CIGATE_SH" "$GUARD_SH" "$PUBLISH_SH"; do
  [ -s "$script" ] || die "could not extract a step's run: block (got an empty $script)"
done
# Fast ci-gate: only the deadline and the poll sleep are shortened.
sed -e 's/35 \* 60/2/' -e 's/sleep 30/sleep 0.5/' "$CIGATE_SH" >"$CIGATE_SH.fast"

AAAA=aaaa000000000000000000000000000000000001 # on main (ancestor)
BBBB=bbbb000000000000000000000000000000000002 # main head
CCCC=cccc000000000000000000000000000000000003 # diverged
EEEE=eeee000000000000000000000000000000000005 # ahead of main
DDDD=dddd000000000000000000000000000000000004 # unknown on the remote
TAGOBJ=tagobj111111111111111111111111111111111

reset_fixtures() { # compare fixtures: AAAA behind, BBBB identical, CCCC diverged, EEEE ahead
  rm -rf "$FIX/compare" "$FIX/ref-tags" "$FIX/git-tags" "$FIX/fail" \
    "$FIX/releases.json" "$FIX/runs.json" "$FIX/runs-next.json" \
    "$FIX/.call-count" "$FIX/repo.json" "$FIX/release-calls"
  mkdir -p "$FIX/compare" "$FIX/ref-tags" "$FIX/git-tags" "$FIX/fail"
  printf '{"default_branch": "main"}\n' >"$FIX/repo.json"
  printf '[]\n' >"$FIX/releases.json" # the listing succeeds: no release yet
  printf '{"status": "behind"}\n' >"$FIX/compare/$AAAA.json"
  printf '{"status": "identical"}\n' >"$FIX/compare/$BBBB.json"
  printf '{"status": "diverged"}\n' >"$FIX/compare/$CCCC.json"
  printf '{"status": "ahead"}\n' >"$FIX/compare/$EEEE.json"
}

fixture_ref_tag() { # <tag> <light|annotated> <sha>
  if [ "$2" = "light" ]; then
    printf '{"object": {"type": "commit", "sha": "%s"}}\n' "$3" >"$FIX/ref-tags/$1.json"
  else
    printf '{"object": {"type": "tag", "sha": "%s"}}\n' "$TAGOBJ" >"$FIX/ref-tags/$1.json"
    printf '{"object": {"sha": "%s"}}\n' "$3" >"$FIX/git-tags/$TAGOBJ.json"
  fi
}

release_calls() { # what the publish step asked gh to write, one call per line
  cat "$FIX/release-calls" 2>/dev/null || true
}

pass=0
failn=0
note() { # <ok|FAIL> <message>
  if [ "$1" = "ok" ]; then
    pass=$((pass + 1))
    echo "PASS $2"
  else
    failn=$((failn + 1))
    echo "FAIL $2"
  fi
}

run_step() { # <script> <name> [VAR=VAL]...  (the exit status lands in <name>.rc)
  local script="$1" name="$2"
  shift 2
  rm -f "$WORK/out/$name.rc"
  env -i PATH="$WORK/bin:$SYSBIN" GH_REPO="GodSpeedAI/swe_seed" \
    FAKE_GH_FIX="$FIX" FAKE_GH_JQ="$JQ_BIN" \
    GITHUB_OUTPUT="$WORK/out/$name.ghoutput" \
    "$@" bash "$script" >"$WORK/out/$name.log" 2>&1
  echo "$?" >"$WORK/out/$name.rc"
}

run_resolve() { # <name> [VAR=VAL]...
  local name="$1"
  shift
  run_step "$RESOLVE_SH" "$name" "$@"
}
run_cigate() { # <name> [VAR=VAL]...
  local name="$1"
  shift
  run_step "$CIGATE_SH.fast" "ci-$name" SHA="$AAAA" "$@"
}
run_guard() { # <name> [VAR=VAL]...
  local name="$1"
  shift
  run_step "$GUARD_SH" "guard-$name" TAG=v0.3.0 SHA="$AAAA" PACKAGES="$PACKAGES"$'\n' "$@"
}
run_publish() { # <name> [VAR=VAL]...  (the working directory holds the packages in dist/)
  local name="$1"
  shift
  mkdir -p "$WORK/pub/dist"
  while IFS= read -r file; do echo "package" >"$WORK/pub/dist/$file"; done <<<"$PACKAGES"
  (cd "$WORK/pub" && run_step "$PUBLISH_SH" "publish-$name" TAG=v0.3.0 SHA="$AAAA" PACKAGES="$PACKAGES"$'\n' "$@")
}
UPLOADED="release upload v0.3.0 $(LC_ALL=C sort <<<"$PACKAGES" | sed 's,^,dist/,' | tr '\n' ' ')--clobber"
PUBLISHED="$UPLOADED
release edit v0.3.0 --draft=false --target $AAAA"

expect_exit() { # <name> <ok|fail> <words the log must carry>
  local name="$1" want="$2" must="$3" rc
  rc="$(cat "$WORK/out/$name.rc" 2>/dev/null)"
  local log="$WORK/out/$name.log"
  if [ "$want" = ok ] && [ "$rc" = 0 ] && grep -qF -- "$must" "$log" 2>/dev/null; then
    note ok "exit $name"
  elif [ "$want" = fail ] && [ -n "$rc" ] && [ "$rc" != 0 ] \
    && grep -q "^ERROR: " "$log" 2>/dev/null && grep -qF -- "$must" "$log" 2>/dev/null; then
    note ok "exit $name (refused, exit $rc)"
  else
    note FAIL "exit $name (wanted $want, exit '$rc', expected in log: $must)"
    sed 's/^/    | /' "$log" 2>/dev/null
  fi
}

expect_output() { # <name> <key> <value|EMPTY>
  local name="$1" key="$2" want="$3" got=""
  got="$(grep "^$key=" "$WORK/out/$name.ghoutput" 2>/dev/null | head -1 | cut -d= -f2-)"
  if { [ "$want" = EMPTY ] && [ -z "$got" ]; } || [ "$got" = "$want" ]; then
    note ok "output $name.$key"
  else
    note FAIL "output $name.$key: got '$got', want '$want'"
  fi
}

expect_log() { # <name> <fixed-string>
  local name="$1" want="$2"
  if grep -qF -- "$want" "$WORK/out/$name.log" 2>/dev/null; then
    note ok "log $name: $want"
  else
    note FAIL "log $name missing: $want"
    sed 's/^/    | /' "$WORK/out/$name.log" 2>/dev/null
  fi
}

expect_calls() { # <name> <expected release calls, one per line, or EMPTY>
  local name="$1" want="$2" got
  got="$(release_calls)"
  if { [ "$want" = EMPTY ] && [ -z "$got" ]; } || [ "$got" = "$want" ]; then
    note ok "written $name"
  else
    note FAIL "written $name: gh was asked for [$got], want [$want]"
  fi
}

# --- resolve: fresh path ----------------------------------------------------

reset_fixtures
run_resolve fresh-happy CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-happy ok "release-please created draft release v0.3.1"
expect_output fresh-happy mode fresh
expect_output fresh-happy sha $AAAA
expect_output fresh-happy tag v0.3.1
expect_output fresh-happy version 0.3.1
expect_log fresh-happy "tag v0.3.1 does not exist yet (it is created when the draft is published)"

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.1", "target_commitish": "%s", "id": 7}]\n' "$AAAA" >"$FIX/releases.json"
run_resolve fresh-own-draft-listed CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-own-draft-listed ok "release-please created draft release v0.3.1"
expect_output fresh-own-draft-listed mode fresh

# A release whose own pipeline never finished is still a pending draft:
# publishing a newer one over it would leave it behind, to be published after.
reset_fixtures
cat >"$FIX/releases.json" <<EOF
[
 {"draft": true, "tag_name": "v0.4.1", "target_commitish": "$BBBB", "id": 9},
 {"draft": true, "tag_name": "v0.3.0", "target_commitish": "$AAAA", "id": 7}
]
EOF
run_resolve fresh-other-draft CREATED=true SHA_OUT=$BBBB TAG_OUT=v0.4.1 VERSION_OUT=0.4.1
expect_exit fresh-other-draft fail "another pending draft release exists besides v0.4.1"
expect_log fresh-other-draft "v0.3.0 -> $AAAA"
expect_output fresh-other-draft mode EMPTY

reset_fixtures
touch "$FIX/fail/releases"
run_resolve fresh-list-error CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-list-error fail "could not list the releases"

reset_fixtures
fixture_ref_tag v0.3.1 light $AAAA
run_resolve fresh-tag-light CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-tag-light ok "tag v0.3.1 already exists at the expected commit"

reset_fixtures
fixture_ref_tag v0.3.1 annotated $AAAA
run_resolve fresh-tag-annotated CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-tag-annotated ok "tag v0.3.1 already exists at the expected commit"

reset_fixtures
fixture_ref_tag v0.3.1 light $BBBB
run_resolve fresh-tag-mismatch CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-tag-mismatch fail "refusing to publish mismatched packages"

# A ref GitHub could not read is not a missing tag.
reset_fixtures
touch "$FIX/fail/ref-tags"
run_resolve fresh-tag-lookup-error CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-tag-lookup-error fail "could not look up tag v0.3.1"
expect_log fresh-tag-lookup-error "HTTP 502"
expect_output fresh-tag-lookup-error mode EMPTY

reset_fixtures
run_resolve fresh-bad-sha CREATED=true SHA_OUT=main TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-bad-sha fail "is not a full 40-hex commit SHA"

reset_fixtures
run_resolve fresh-diverged CREATED=true SHA_OUT=$CCCC TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-diverged fail "not reachable from main"

reset_fixtures
run_resolve fresh-unknown-sha CREATED=true SHA_OUT=$DDDD TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-unknown-sha fail "compare status: missing"

reset_fixtures
run_resolve fresh-ahead CREATED=true SHA_OUT=$EEEE TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_exit fresh-ahead fail "not reachable from main"

# --- resolve: resume path ---------------------------------------------------

reset_fixtures
cat >"$FIX/releases.json" <<EOF
[
 {"draft": true, "tag_name": "v0.3.0", "target_commitish": "$AAAA", "id": 7},
 {"draft": false, "tag_name": "v0.2.0", "target_commitish": "$BBBB", "id": 5}
]
EOF
run_resolve resume-happy CREATED=false
expect_exit resume-happy ok "resuming draft release v0.3.0 (id 7)"
expect_output resume-happy mode resume
expect_output resume-happy sha $AAAA
expect_output resume-happy tag v0.3.0
expect_output resume-happy version 0.3.0

reset_fixtures
printf '[{"draft": false, "tag_name": "v0.2.0", "target_commitish": "%s", "id": 5}]\n' "$BBBB" >"$FIX/releases.json"
run_resolve resume-none CREATED=false
expect_exit resume-none ok "no pending draft release"
expect_output resume-none mode none
expect_output resume-none sha EMPTY
expect_output resume-none tag EMPTY
expect_output resume-none version EMPTY

reset_fixtures
printf '[{"draft": true, "tag_name": "test-draft", "target_commitish": "%s", "id": 9}]\n' "$AAAA" >"$FIX/releases.json"
run_resolve resume-manual-draft CREATED=false
expect_exit resume-manual-draft ok "no pending draft release"
expect_output resume-manual-draft mode none

# The decision "exactly one" is made on the whole list or not at all: a
# listing that failed must not read as "no draft pending".
reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$AAAA" >"$FIX/releases.json"
touch "$FIX/fail/releases"
run_resolve resume-list-error CREATED=false
expect_exit resume-list-error fail "could not list the releases"
expect_output resume-list-error mode EMPTY

reset_fixtures
cat >"$FIX/releases.json" <<EOF
[
 {"draft": true, "tag_name": "v0.3.0", "target_commitish": "$AAAA", "id": 7},
 {"draft": true, "tag_name": "v0.4.0", "target_commitish": "$BBBB", "id": 8}
]
EOF
run_resolve resume-two-drafts CREATED=false
expect_exit resume-two-drafts fail "expected exactly one"
expect_log resume-two-drafts "v0.4.0"
# The way out is the gated one: a draft published by hand gets no packages.
expect_log resume-two-drafts "delete the stale drafts above (a draft published by hand gets neither packages nor the CI gate)"

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "", "id": 7}]\n' >"$FIX/releases.json"
run_resolve resume-empty-target CREATED=false
expect_exit resume-empty-target fail "is not a full 40-hex commit SHA"

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": null, "id": 7}]\n' >"$FIX/releases.json"
run_resolve resume-null-target CREATED=false
expect_exit resume-null-target fail "is not a full 40-hex commit SHA"

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$CCCC" >"$FIX/releases.json"
run_resolve resume-diverged-target CREATED=false
expect_exit resume-diverged-target fail "not reachable from main"

reset_fixtures
fixture_ref_tag v0.3.0 light $AAAA
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$AAAA" >"$FIX/releases.json"
run_resolve resume-tag-same CREATED=false
expect_exit resume-tag-same ok "tag v0.3.0 already exists at the expected commit"

reset_fixtures
fixture_ref_tag v0.3.0 light $BBBB
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$AAAA" >"$FIX/releases.json"
run_resolve resume-tag-differs CREATED=false
expect_exit resume-tag-differs fail "refusing to publish mismatched packages"

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$AAAA" >"$FIX/releases.json"
touch "$FIX/fail/ref-tags"
run_resolve resume-tag-lookup-error CREATED=false
expect_exit resume-tag-lookup-error fail "could not look up tag v0.3.0"

# workflow_dispatch: release-please step is skipped, so CREATED is empty.
reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$AAAA" >"$FIX/releases.json"
run_resolve dispatch-resume CREATED=
expect_exit dispatch-resume ok "resuming draft release v0.3.0"
expect_output dispatch-resume mode resume

reset_fixtures
run_resolve dispatch-no-draft CREATED=
expect_exit dispatch-no-draft ok "no pending draft release"
expect_output dispatch-no-draft mode none

# --- ci-gate ----------------------------------------------------------------

# Only a push run checks out the release commit itself. Runs of other events
# (a pull request checks out a synthetic merge), other commits and other
# workflows do not count, whatever their head SHA or result.
ci_runs() { # <fixture> <json-array of runs>
  printf '{"total_count": 1, "workflow_runs": %s}\n' "$2" >"$FIX/$1"
}

reset_fixtures
ci_runs runs.json '[
 {"path": ".github/workflows/ci.yml", "event": "push", "head_sha": "'$AAAA'", "status": "completed", "conclusion": "success", "html_url": "u/success"},
 {"path": ".github/workflows/ci.yml", "event": "push", "head_sha": "'$AAAA'", "status": "completed", "conclusion": "cancelled", "html_url": "u/cancelled"}
]'
run_cigate success
expect_exit ci-success ok "CI succeeded on the release commit"
expect_log ci-success "1/2 completed run(s)"

reset_fixtures
ci_runs runs.json '[
 {"path": ".github/workflows/ci.yml", "event": "push", "head_sha": "'$AAAA'", "status": "completed", "conclusion": "failure", "html_url": "u/push-failed"},
 {"path": ".github/workflows/ci.yml", "event": "pull_request", "head_sha": "'$AAAA'", "status": "completed", "conclusion": "success", "html_url": "u/pr-green"}
]'
run_cigate pr-run-is-not-evidence
expect_exit ci-pr-run-is-not-evidence fail "CI did not succeed on the release commit"
expect_log ci-pr-run-is-not-evidence "failure  u/push-failed"

reset_fixtures
ci_runs runs.json '[
 {"path": ".github/workflows/ci.yml", "event": "pull_request", "head_sha": "'$AAAA'", "status": "completed", "conclusion": "success", "html_url": "u/pr-green"},
 {"path": ".github/workflows/ci.yml", "event": "push", "head_sha": "'$BBBB'", "status": "completed", "conclusion": "success", "html_url": "u/other-commit"}
]'
run_cigate no-push-run-for-the-commit
expect_exit ci-no-push-run-for-the-commit fail "no green CI run"

reset_fixtures
ci_runs runs.json '[
 {"path": ".github/workflows/release.yml", "event": "push", "head_sha": "'$AAAA'", "status": "completed", "conclusion": "success", "html_url": "u/release-green"}
]'
run_cigate filtered
expect_exit ci-filtered fail "no green CI run"

reset_fixtures
ci_runs runs.json '[
 {"path": ".github/workflows/ci.yml", "event": "push", "head_sha": "'$AAAA'", "status": "completed", "conclusion": "failure", "html_url": "u/fail"}
]'
run_cigate failure
expect_exit ci-failure fail "CI did not succeed on the release commit"

reset_fixtures
ci_runs runs.json '[
 {"path": ".github/workflows/ci.yml", "event": "push", "head_sha": "'$AAAA'", "status": "in_progress", "conclusion": null, "html_url": "u/running"}
]'
ci_runs runs-next.json '[
 {"path": ".github/workflows/ci.yml", "event": "push", "head_sha": "'$AAAA'", "status": "completed", "conclusion": "success", "html_url": "u/done"}
]'
run_cigate poll
expect_exit ci-poll ok "CI succeeded on the release commit"
expect_log ci-poll "waiting for CI on"

reset_fixtures
printf '{"total_count": 0, "workflow_runs": []}\n' >"$FIX/runs.json"
run_cigate timeout
expect_exit ci-timeout fail "no green CI run"

reset_fixtures
ci_runs runs.json '[
 {"path": ".github/workflows/ci.yml", "event": "push", "head_sha": "'$AAAA'", "status": "completed", "conclusion": "success", "html_url": "u/success"}
]'
touch "$FIX/fail/runs"
run_cigate list-error
expect_exit ci-list-error fail "could not list the CI runs"

# --- publish: the guard -----------------------------------------------------

# One release named v0.3.0 (TAG), built from AAAA (SHA).
# A public one holds every package and a draft none, unless files are named.
one_release() { # <draft true|false> <target commit> [tag] [files, one per line]
  local files
  files="$([ "$1" = true ] || printf '%s' "$PACKAGES")"
  "$JQ_BIN" -n --argjson draft "$1" --arg tag "${3:-v0.3.0}" --arg target "$2" --arg files "${4-$files}" \
    '[{draft: $draft, tag_name: $tag, target_commitish: $target, id: 7,
       assets: [$files | split("\n")[] | select(. != "") | {name: ., state: "uploaded"}]}]' >"$FIX/releases.json"
}

reset_fixtures
one_release true "$AAAA"
run_guard draft
expect_exit guard-draft ok "the draft v0.3.0 is still pending for $AAAA"
expect_output guard-draft state draft

# Another run finished the release while this one waited (a rerun of failed
# jobs keeps the resolver's answers): nothing is written, and the run passes.
reset_fixtures
one_release false "$AAAA"
fixture_ref_tag v0.3.0 light "$AAAA"
run_guard published-here
expect_exit guard-published-here ok "another run finished it"
expect_output guard-published-here state published

reset_fixtures
one_release false "$AAAA"
fixture_ref_tag v0.3.0 annotated "$AAAA"
run_guard published-here-annotated
expect_exit guard-published-here-annotated ok "another run finished it"
expect_output guard-published-here-annotated state published

# Published by hand before the packages were attached: the tag is right, the
# release is not complete, and the run must not call that finished.
for case in none some unfinished extra; do
  reset_fixtures
  case "$case" in
    none) one_release false "$AAAA" v0.3.0 "" ;;
    some) one_release false "$AAAA" v0.3.0 "$(grep -v '_arm64.deb$' <<<"$PACKAGES")" ;;
    extra) one_release false "$AAAA" v0.3.0 "$PACKAGES"$'\nswe-seed-0.3.0-installer.sh' ;;
    unfinished)
      one_release false "$AAAA"
      sed '/_arm64.deb"/,/state/s/"uploaded"/"starter"/' "$FIX/releases.json" >"$FIX/releases.json.tmp"
      mv "$FIX/releases.json.tmp" "$FIX/releases.json"
      ;;
  esac
  fixture_ref_tag v0.3.0 light "$AAAA"
  run_guard "published-incomplete-$case"
  expect_exit "guard-published-incomplete-$case" fail "is already published, but does not hold exactly the verified packages"
  if [ "$case" = extra ]; then
    expect_log "guard-published-incomplete-$case" "not verified: swe-seed-0.3.0-installer.sh"
  else
    expect_log "guard-published-incomplete-$case" "missing: swe-seed_0.3.0_arm64.deb"
  fi
  expect_output "guard-published-incomplete-$case" state EMPTY
done

# Gone between the two listings: nothing was compared, so nothing is finished.
reset_fixtures
one_release false "$AAAA"
fixture_ref_tag v0.3.0 light "$AAAA"
run_guard published-then-gone FAKE_GONE_AFTER_TAG=1
expect_exit guard-published-then-gone fail "is already published, but does not hold exactly the verified packages ()"
expect_output guard-published-then-gone state EMPTY

reset_fixtures
one_release false "$AAAA"
fixture_ref_tag v0.3.0 light "$BBBB"
run_guard published-elsewhere
expect_exit guard-published-elsewhere fail "already published and its tag points at $BBBB, not at $AAAA"
expect_output guard-published-elsewhere state EMPTY

reset_fixtures
one_release false "$AAAA"
run_guard published-without-tag
expect_exit guard-published-without-tag fail "already published and its tag points at nothing"

reset_fixtures
one_release true "$BBBB"
run_guard draft-for-another-commit
expect_exit guard-draft-for-another-commit fail "the draft v0.3.0 is for commit $BBBB, but this run built $AAAA"
expect_output guard-draft-for-another-commit state EMPTY

reset_fixtures
one_release false "$BBBB" v0.2.0
run_guard no-such-release
expect_exit guard-no-such-release fail "expected exactly one release named v0.3.0 and found 0"

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}, {"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 8}]\n' "$AAAA" "$AAAA" >"$FIX/releases.json"
run_guard two-releases
expect_exit guard-two-releases fail "expected exactly one release named v0.3.0 and found 2"

reset_fixtures
one_release true "$AAAA"
touch "$FIX/fail/releases"
run_guard list-error
expect_exit guard-list-error fail "could not list the releases"

reset_fixtures
one_release false "$AAAA"
touch "$FIX/fail/ref-tags"
run_guard tag-lookup-error
expect_exit guard-tag-lookup-error fail "could not look up tag v0.3.0"

# --- publish: the step ------------------------------------------------------
# One step attaches the packages and publishes the release. It reads the
# release again first: the guard ran before the packages were downloaded and
# verified, and nothing but this workflow is serialized with this run.

reset_fixtures
one_release true "$AAAA"
run_publish creates-the-tag
expect_exit publish-creates-the-tag ok "published v0.3.0 at $AAAA with complete packages"
expect_calls publish-creates-the-tag "$PUBLISHED"

reset_fixtures
one_release true "$AAAA"
fixture_ref_tag v0.3.0 light "$AAAA"
run_publish tag-already-here
expect_exit publish-tag-already-here ok "published v0.3.0 at $AAAA with complete packages"
expect_calls publish-tag-already-here "$PUBLISHED"

reset_fixtures
one_release true "$AAAA"
fixture_ref_tag v0.3.0 annotated "$AAAA"
run_publish tag-already-here-annotated
expect_exit publish-tag-already-here-annotated ok "published v0.3.0 at $AAAA with complete packages"
expect_calls publish-tag-already-here-annotated "$PUBLISHED"

# A draft that held a file of the same name: it is replaced. One that held a
# file nobody verified stays a draft.
reset_fixtures
one_release true "$AAAA" v0.3.0 "SHA256SUMS"
run_publish replaces-an-old-package
expect_exit publish-replaces-an-old-package ok "published v0.3.0 at $AAAA with complete packages"
expect_calls publish-replaces-an-old-package "$PUBLISHED"

reset_fixtures
one_release true "$AAAA" v0.3.0 "swe-seed-0.3.0-installer.sh"
run_publish holds-an-unverified-file
expect_exit publish-holds-an-unverified-file fail "not verified: swe-seed-0.3.0-installer.sh (uploaded)"
expect_calls publish-holds-an-unverified-file "$UPLOADED"

# A failed upload publishes nothing, whatever the draft holds afterwards.
reset_fixtures
one_release true "$AAAA"
run_publish upload-fails FAKE_UPLOAD_FAILS=1
expect_exit publish-upload-fails fail "nothing was published"
expect_calls publish-upload-fails "$UPLOADED"

# Published, but GitHub's answer was lost: the run must not say either way.
reset_fixtures
one_release true "$AAAA"
run_publish unconfirmed FAKE_PUBLISH_UNCONFIRMED=1
expect_exit publish-unconfirmed fail "it may be public already, see R6"
expect_calls publish-unconfirmed "$PUBLISHED"

# A package deleted by someone else, before and in the instant of publication.
reset_fixtures
one_release true "$AAAA"
run_publish package-deleted-before FAKE_DELETED_ON=upload
expect_exit publish-package-deleted-before fail "missing: SHA256SUMS (uploaded)); it stays a draft"
expect_calls publish-package-deleted-before "$UPLOADED"

reset_fixtures
one_release true "$AAAA"
run_publish package-deleted-at-publication FAKE_DELETED_ON=edit
expect_exit publish-package-deleted-at-publication fail "was published, but it does not hold exactly the verified packages"
expect_calls publish-package-deleted-at-publication "$PUBLISHED"

# GitHub does not move a tag that exists: publishing under one that points
# elsewhere would name a commit the packages were not built from.
reset_fixtures
one_release true "$AAAA"
fixture_ref_tag v0.3.0 light "$BBBB"
run_publish tag-elsewhere
expect_exit publish-tag-elsewhere fail "tag v0.3.0 points at $BBBB, not at $AAAA; refusing to write packages built from $AAAA under it"
expect_calls publish-tag-elsewhere EMPTY

reset_fixtures
one_release true "$AAAA"
touch "$FIX/fail/ref-tags"
run_publish tag-lookup-error
expect_exit publish-tag-lookup-error fail "could not look up tag v0.3.0"
expect_calls publish-tag-lookup-error EMPTY

# Published by someone else between the guard and this step.
reset_fixtures
one_release false "$AAAA"
fixture_ref_tag v0.3.0 light "$AAAA"
run_publish published-in-the-meantime
expect_exit publish-published-in-the-meantime fail "is no longer a draft; refusing to replace the packages of a published release"
expect_calls publish-published-in-the-meantime EMPTY

# Recreated under the same tag for another commit in the same interval.
reset_fixtures
one_release true "$BBBB"
run_publish replaced-for-another-commit
expect_exit publish-replaced-for-another-commit fail "the draft v0.3.0 is for commit $BBBB, but this run built $AAAA; refusing to attach to it"
expect_calls publish-replaced-for-another-commit EMPTY

reset_fixtures
one_release false "$BBBB" v0.2.0
run_publish gone
expect_exit publish-gone fail "expected exactly one release named v0.3.0 and found 0"
expect_calls publish-gone EMPTY

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}, {"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 8}]\n' "$AAAA" "$AAAA" >"$FIX/releases.json"
run_publish two-releases
expect_exit publish-two-releases fail "expected exactly one release named v0.3.0 and found 2"
expect_calls publish-two-releases EMPTY

reset_fixtures
one_release true "$AAAA"
touch "$FIX/fail/releases"
run_publish list-error
expect_exit publish-list-error fail "could not list the releases"
expect_calls publish-list-error EMPTY

# Published by someone else while this run was attaching the packages.
reset_fixtures
one_release true "$AAAA"
run_publish published-during-the-upload FAKE_PUBLISHED_ON_UPLOAD=1
expect_exit publish-published-during-the-upload fail "is no longer a draft; refusing to replace the packages of a published release"
expect_calls publish-published-during-the-upload "$UPLOADED"

# A tag created at another commit in the instant of publication: GitHub keeps
# it, so the publication names another commit than the packages. The run must
# not call that a success.
reset_fixtures
one_release true "$AAAA"
run_publish tag-moved-at-publication FAKE_TAG_FLIPS_TO="$BBBB"
expect_exit publish-tag-moved-at-publication fail "was published, but its tag points at $BBBB, not at $AAAA"
expect_calls publish-tag-moved-at-publication "$PUBLISHED"

reset_fixtures
one_release true "$AAAA"
run_publish tag-created-at-publication FAKE_TAG_FLIPS_TO="$AAAA"
expect_exit publish-tag-created-at-publication ok "published v0.3.0 at $AAAA with complete packages"

# --- output pairing (step -> YAML -> downstream jobs) -----------------------

yaml_reads() { # <dotted-prefix>, e.g. steps.resolve.outputs: print the bare key names
  local esc="${1//./\\.}"
  grep -o "${esc}\.[a-z_]*" "$RELEASE_YML" |
    while IFS= read -r m; do printf '%s\n' "${m#"${1}".}"; done |
    sort -u
}

written="$(for f in "$WORK"/out/*.ghoutput; do
  case "$(basename "$f")" in guard-* | publish-*) continue ;; esac
  grep '^[a-z_]*=' "$f" 2>/dev/null
done | cut -d= -f1 | sort -u)"
yaml_from_step="$(yaml_reads 'steps.resolve.outputs')"
yaml_from_jobs="$(yaml_reads 'needs.release-please.outputs')"
expected="$(printf 'mode\nsha\ntag\nversion\n' | sort -u)"

if [ "$yaml_from_step" = "$expected" ]; then
  note ok "pairing: resolve writes exactly the keys the YAML reads"
else
  note FAIL "pairing: YAML reads [$yaml_from_step] but expected [$expected]"
fi
if [ "$yaml_from_jobs" = "$expected" ]; then
  note ok "pairing: downstream jobs read exactly the resolve keys"
else
  note FAIL "pairing: jobs read [$yaml_from_jobs] but expected [$expected]"
fi
if [ "$written" = "$expected" ]; then
  note ok "pairing: observed GITHUB_OUTPUT keys match the YAML contract"
else
  note FAIL "pairing: observed keys [$written] vs expected [$expected]"
fi

# The guard's answer is what the writing steps wait on. Every step of the job is
# listed with its condition, so a step added without one is noticed.
conditions="$(awk '
  function flush() {if (step != "") print step ": " (cond == "" ? "always" : cond); step = ""; cond = ""}
  /^  [a-z]/ {flush(); job = $1}
  job != "publish:" {next}
  /^      - / {flush(); step = $0; sub(/^      - /, "", step); sub(/^(name|uses|run|id): /, "", step)}
  /^        if: / {cond = $0; sub(/^        if: /, "", cond)}
  END {flush()}
' "$RELEASE_YML")"
draft="steps.release.outputs.state == 'draft'"
expected="The release is still the draft this run resolved: always
actions/download-artifact@v4: $draft
Verify completeness and identity of every package: $draft
Attach the packages and publish the release (this creates the tag): $draft"
if [ "$conditions" = "$expected" ]; then
  note ok "pairing: every writing step runs only on the guard's draft answer"
else
  note FAIL "pairing: the conditions of the publish steps are [$conditions], expected [$expected]"
fi

# --- summary ----------------------------------------------------------------

echo
echo "release-workflow cases: pass=$pass fail=$failn"
[ "$failn" -eq 0 ]
