#!/usr/bin/env bash
# Tests for the run: step scripts in .github/workflows/release.yml.
#
# The `resolve` step and the ci-gate step are extracted VERBATIM from the
# workflow file and executed against a fixture-serving fake `gh` in a temp
# dir that is prepended to PATH for the child process only. The fake applies
# `--jq` expressions with the real jq binary, exactly like `gh api` does, and
# never execs anything found on PATH (the only external program it runs is
# the absolute-path jq handed to it via FAKE_GH_JQ).
#
# Covered behavior:
#   resolve  fresh path   release_created=true -> verify + emit job outputs
#   resolve  resume path  exactly one pending vX.Y.Z draft -> verify + outputs
#   resolve  fail-closed  bad sha, unreachable commit, tag/commit mismatch,
#                         0 or >1 pending drafts, dispatch handling
#   ci-gate               green CI run required for exactly the release commit,
#                         unrelated workflows filtered out, polling, timeout
#   output pairing        keys written to $GITHUB_OUTPUT by resolve == keys
#                         the workflow YAML reads from the step and passes
#                         to downstream jobs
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

# --- extraction -------------------------------------------------------------

# extract_run_block <step-anchor-egrep>: print the run: block of the first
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
mkdir -p "$WORK/bin" "$WORK/out" "$WORK/fix/compare" "$WORK/fix/ref-tags" "$WORK/fix/git-tags"
SYSBIN="/usr/bin:/bin"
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

serve() { # <fixture-relative-path>: 404 (exit 1) when absent
  local f="$FIX/$1"
  [ -f "$f" ] || die "no fixture for $1 (endpoint: $*)"
  cat "$f"
}

[ "${1:-}" = "api" ] || die "fake gh only supports: api (got: $*)"
shift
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
case "$endpoint" in
"repos/$REPO")
  body="$(serve repo.json)"
  ;;
"repos/$REPO/compare/"*)
  body="$(serve "compare/${endpoint##*...}.json")"
  ;;
"repos/$REPO/git/ref/tags/"*)
  body="$(serve "ref-tags/${endpoint##*/}.json")"
  ;;
"repos/$REPO/git/tags/"*)
  body="$(serve "git-tags/${endpoint##*/}.json")"
  ;;
"repos/$REPO/releases"*)
  body="$(serve releases.json)"
  ;;
"repos/$REPO/actions/runs"*)
  # Poll flip: from the second call on, serve runs-next.json when present.
  base="runs.json"
  if [ "$n" -ge 2 ] && [ -f "$FIX/runs-next.json" ]; then
    base="runs-next.json"
  fi
  body="$(serve "$base")"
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
extract_run_block '- id: resolve$' >"$RESOLVE_SH"
extract_run_block '- name: Wait for a green CI run' >"$CIGATE_SH"
[ -s "$RESOLVE_SH" ] || die "could not extract the resolve run: block"
[ -s "$CIGATE_SH" ] || die "could not extract the ci-gate run: block"
# Fast ci-gate: only the deadline and the poll sleep are shortened.
sed -e 's/35 \* 60/2/' -e 's/sleep 30/sleep 0.5/' "$CIGATE_SH" >"$CIGATE_SH.fast"

AAAA=aaaa000000000000000000000000000000000001 # on main (ancestor)
BBBB=bbbb000000000000000000000000000000000002 # main head
CCCC=cccc000000000000000000000000000000000003 # diverged
EEEE=eeee000000000000000000000000000000000005 # ahead of main
DDDD=dddd000000000000000000000000000000000004 # unknown on the remote
TAGOBJ=tagobj111111111111111111111111111111111

reset_fixtures() { # compare fixtures: AAAA behind, BBBB identical, CCCC diverged, EEEE ahead
  rm -rf "$FIX/compare" "$FIX/ref-tags" "$FIX/git-tags" "$FIX/releases.json" \
    "$FIX/runs.json" "$FIX/runs-next.json" "$FIX/.call-count" "$FIX/repo.json"
  mkdir -p "$FIX/compare" "$FIX/ref-tags" "$FIX/git-tags"
  printf '{"default_branch": "main"}\n' >"$FIX/repo.json"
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

run_resolve() { # <name> [VAR=VAL]...
  local name="$1"
  shift
  rm -f "$WORK/out/$name.ghoutput"
  env -i PATH="$WORK/bin:$SYSBIN" GH_REPO="GodSpeedAI/swe_seed" \
    FAKE_GH_FIX="$FIX" FAKE_GH_JQ="$JQ_BIN" \
    GITHUB_OUTPUT="$WORK/out/$name.ghoutput" \
    "$@" bash "$RESOLVE_SH" >"$WORK/out/$name.log" 2>&1
}

expect_rc() { # <name> <ok|fail>
  local name="$1" want="$2"
  local log="$WORK/out/$name.log"
  if [ "$want" = ok ] && [ ! -e "$log.fail" ] && grep -q "^mode=" "$WORK/out/$name.ghoutput" 2>/dev/null; then
    note ok "rc $name"
  elif [ "$want" = fail ] && [ -s "$log" ] && grep -q "^ERROR:" "$log"; then
    note ok "rc $name (refused)"
  else
    note FAIL "rc $name (wanted $want)"
    sed 's/^/    | /' "$log"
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
    sed 's/^/    | /' "$WORK/out/$name.log"
  fi
}

# --- resolve: fresh path ----------------------------------------------------

reset_fixtures
run_resolve fresh-happy CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_rc fresh-happy ok
expect_output fresh-happy mode fresh
expect_output fresh-happy sha $AAAA
expect_output fresh-happy tag v0.3.1
expect_output fresh-happy version 0.3.1
expect_log fresh-happy "tag v0.3.1 does not exist yet (it is created when the draft is published)"

reset_fixtures
fixture_ref_tag v0.3.1 light $AAAA
run_resolve fresh-tag-light CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_rc fresh-tag-light ok
expect_log fresh-tag-light "tag v0.3.1 already exists at the expected commit"

reset_fixtures
fixture_ref_tag v0.3.1 annotated $AAAA
run_resolve fresh-tag-annotated CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_rc fresh-tag-annotated ok

reset_fixtures
fixture_ref_tag v0.3.1 light $BBBB
run_resolve fresh-tag-mismatch CREATED=true SHA_OUT=$AAAA TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_rc fresh-tag-mismatch fail
expect_log fresh-tag-mismatch "refusing to publish mismatched packages"

reset_fixtures
run_resolve fresh-bad-sha CREATED=true SHA_OUT=main TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_rc fresh-bad-sha fail
expect_log fresh-bad-sha "is not a full 40-hex commit SHA"

reset_fixtures
run_resolve fresh-diverged CREATED=true SHA_OUT=$CCCC TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_rc fresh-diverged fail
expect_log fresh-diverged "not reachable from main"

reset_fixtures
run_resolve fresh-unknown-sha CREATED=true SHA_OUT=$DDDD TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_rc fresh-unknown-sha fail
expect_log fresh-unknown-sha "compare status: missing"

reset_fixtures
run_resolve fresh-ahead CREATED=true SHA_OUT=$EEEE TAG_OUT=v0.3.1 VERSION_OUT=0.3.1
expect_rc fresh-ahead fail

# --- resolve: resume path ---------------------------------------------------

reset_fixtures
cat >"$FIX/releases.json" <<EOF
[
 {"draft": true, "tag_name": "v0.3.0", "target_commitish": "$AAAA", "id": 7},
 {"draft": false, "tag_name": "v0.2.0", "target_commitish": "$BBBB", "id": 5}
]
EOF
run_resolve resume-happy CREATED=false
expect_rc resume-happy ok
expect_output resume-happy mode resume
expect_output resume-happy sha $AAAA
expect_output resume-happy tag v0.3.0
expect_output resume-happy version 0.3.0
expect_log resume-happy "resuming draft release v0.3.0 (id 7)"

reset_fixtures
printf '[{"draft": false, "tag_name": "v0.2.0", "target_commitish": "%s", "id": 5}]\n' "$BBBB" >"$FIX/releases.json"
run_resolve resume-none CREATED=false
expect_rc resume-none ok
expect_output resume-none mode none
expect_output resume-none sha EMPTY
expect_output resume-none tag EMPTY
expect_output resume-none version EMPTY

reset_fixtures
printf '[{"draft": true, "tag_name": "test-draft", "target_commitish": "%s", "id": 9}]\n' "$AAAA" >"$FIX/releases.json"
run_resolve resume-manual-draft CREATED=false
expect_rc resume-manual-draft ok
expect_output resume-manual-draft mode none

reset_fixtures
cat >"$FIX/releases.json" <<EOF
[
 {"draft": true, "tag_name": "v0.3.0", "target_commitish": "$AAAA", "id": 7},
 {"draft": true, "tag_name": "v0.4.0", "target_commitish": "$BBBB", "id": 8}
]
EOF
run_resolve resume-two-drafts CREATED=false
expect_rc resume-two-drafts fail
expect_log resume-two-drafts "expected exactly one"
expect_log resume-two-drafts "v0.4.0"

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "", "id": 7}]\n' >"$FIX/releases.json"
run_resolve resume-empty-target CREATED=false
expect_rc resume-empty-target fail
expect_log resume-empty-target "is not a full 40-hex commit SHA"

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": null, "id": 7}]\n' >"$FIX/releases.json"
run_resolve resume-null-target CREATED=false
expect_rc resume-null-target fail

reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$CCCC" >"$FIX/releases.json"
run_resolve resume-diverged-target CREATED=false
expect_rc resume-diverged-target fail

reset_fixtures
fixture_ref_tag v0.3.0 light $AAAA
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$AAAA" >"$FIX/releases.json"
run_resolve resume-tag-same CREATED=false
expect_rc resume-tag-same ok

reset_fixtures
fixture_ref_tag v0.3.0 light $BBBB
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$AAAA" >"$FIX/releases.json"
run_resolve resume-tag-differs CREATED=false
expect_rc resume-tag-differs fail

# workflow_dispatch: release-please step is skipped, so CREATED is empty.
reset_fixtures
printf '[{"draft": true, "tag_name": "v0.3.0", "target_commitish": "%s", "id": 7}]\n' "$AAAA" >"$FIX/releases.json"
run_resolve dispatch-resume CREATED=
expect_rc dispatch-resume ok
expect_output dispatch-resume mode resume

reset_fixtures
printf '[]\n' >"$FIX/releases.json"
run_resolve dispatch-no-draft CREATED=
expect_rc dispatch-no-draft ok
expect_output dispatch-no-draft mode none

# --- ci-gate ----------------------------------------------------------------

run_cigate() { # <name> [VAR=VAL]...
  local name="$1"
  shift
  env -i PATH="$WORK/bin:$SYSBIN" GH_REPO="GodSpeedAI/swe_seed" \
    FAKE_GH_FIX="$FIX" FAKE_GH_JQ="$JQ_BIN" \
    SHA=$AAAA bash "$CIGATE_SH.fast" >"$WORK/out/ci-$name.log" 2>&1
}

expect_cigate_rc() { # <name> <ok|fail>
  local name="$1" want="$2"
  local log="$WORK/out/ci-$name.log"
  if [ "$want" = ok ]; then
    if [ -s "$log" ] && ! grep -q "^ERROR:" "$log" && grep -q "CI succeeded on the release commit" "$log"; then
      note ok "rc ci-$name"
      return
    fi
  else
    if grep -q "^ERROR:" "$log"; then
      note ok "rc ci-$name (refused)"
      return
    fi
  fi
  note FAIL "rc ci-$name (wanted $want)"
  sed 's/^/    | /' "$log"
}

reset_fixtures
cat >"$FIX/runs.json" <<'EOF'
{"total_count": 2, "workflow_runs": [
 {"path": ".github/workflows/ci.yml", "status": "completed", "conclusion": "success", "html_url": "u/success"},
 {"path": ".github/workflows/ci.yml", "status": "completed", "conclusion": "cancelled", "html_url": "u/cancelled"}
]}
EOF
run_cigate success
expect_cigate_rc success ok
expect_log ci-success "1/2 completed run(s)"

reset_fixtures
cat >"$FIX/runs.json" <<'EOF'
{"total_count": 1, "workflow_runs": [
 {"path": ".github/workflows/release.yml", "status": "in_progress", "conclusion": null}
]}
EOF
run_cigate filtered
expect_cigate_rc filtered fail
expect_log ci-filtered "no green CI run"

reset_fixtures
cat >"$FIX/runs.json" <<'EOF'
{"total_count": 1, "workflow_runs": [
 {"path": ".github/workflows/ci.yml", "status": "completed", "conclusion": "failure", "html_url": "u/fail"}
]}
EOF
run_cigate failure
expect_cigate_rc failure fail
expect_log ci-failure "CI did not succeed on the release commit"

reset_fixtures
cat >"$FIX/runs.json" <<'EOF'
{"total_count": 1, "workflow_runs": [
 {"path": ".github/workflows/ci.yml", "status": "in_progress", "conclusion": null, "html_url": "u/running"}
]}
EOF
cat >"$FIX/runs-next.json" <<'EOF'
{"total_count": 1, "workflow_runs": [
 {"path": ".github/workflows/ci.yml", "status": "completed", "conclusion": "success", "html_url": "u/done"}
]}
EOF
run_cigate poll
expect_cigate_rc poll ok
expect_log ci-poll "waiting for CI on"

reset_fixtures
printf '{"total_count": 0, "workflow_runs": []}\n' >"$FIX/runs.json"
run_cigate timeout
expect_cigate_rc timeout fail
expect_log ci-timeout "no green CI run"

# --- output pairing (step -> YAML -> downstream jobs) -----------------------

yaml_reads() { # <dotted-prefix>, e.g. steps.resolve.outputs: print the bare key names
  local esc="${1//./\\.}"
  grep -o "${esc}\.[a-z_]*" "$RELEASE_YML" |
    while IFS= read -r m; do printf '%s\n' "${m#"${1}".}"; done |
    sort -u
}

written="$(cat "$WORK"/out/*.ghoutput 2>/dev/null | grep '^[a-z_]*=' | cut -d= -f1 | sort -u)"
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

# --- summary ----------------------------------------------------------------

echo
echo "release-workflow cases: pass=$pass fail=$failn"
[ "$failn" -eq 0 ]
