#!/usr/bin/env bash
# Tests of the same-runner verification (verify-pair.sh) and of preparing a
# pair (prepare.sh) against a fake `gh` that answers from JSON this script
# writes: one scenario per way a fork pull request could try to pass a
# forged baseline off as the trusted one. Needs bash, jq and gzip; no
# network. Run: bash tests/run.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

REPO=hotpath-rs/hotpath
RUN=555
BASE=1111111111111111111111111111111111111111
TIP=3333333333333333333333333333333333333333
HEAD=2222222222222222222222222222222222222222
WORKFLOW=.github/workflows/cloud-drain-benchmark.yml

# The fake `gh api [-X GET] [--paginate] <path> [--jq <expr>]`: answers
# with $FIXTURES/<path with / and ? as _>.json, filtered like gh's `--jq`
# (strings raw, everything else compact JSON, one value per line).
mkdir -p "$scratch/bin"
cat > "$scratch/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = api ] || { echo "fake gh: only 'api'" >&2; exit 2; }
shift
path="" expr=""
while [ $# -gt 0 ]; do
  case "$1" in
    --paginate) shift ;;
    -X) shift 2 ;;
    -f) shift 2 ;;
    --jq) expr=$2; shift 2 ;;
    *) path=$1; shift ;;
  esac
done
file="$FIXTURES/$(printf '%s' "${path%%\?*}" | tr '/?' '__').json"
[ -f "$file" ] || { echo "fake gh: no fixture for $path" >&2; exit 1; }
if [ -n "$expr" ]; then jq -rc "$expr" "$file"; else cat "$file"; fi
GH
chmod +x "$scratch/bin/gh"
export PATH="$scratch/bin:$PATH"

passed=0
failed=0
fail() {
  echo "FAIL $name: $1"
  failed=$((failed + 1))
}

fixture() { printf '%s' "$2" > "$FIXTURES/$(printf '%s' "$1" | tr '/?' '__').json"; }

# A run whose every record checks out: one baseline artifact of attempt 1
# finalized before the head checkout started, its commit an ancestor of the
# pull request's base, and a pull request that touches no trusted path.
setup() {
  name=$1
  case_dir="$scratch/$name"
  export FIXTURES="$case_dir/gh" WORK_DIR="$case_dir/work"
  mkdir -p "$FIXTURES" "$WORK_DIR/artifact" "$WORK_DIR/baseline"
  export GITHUB_REPOSITORY=$REPO GITHUB_OUTPUT="$case_dir/output"
  export GITHUB_EVENT_PATH="$case_dir/event.json"
  : > "$GITHUB_OUTPUT"
  export HEAD_SHA=$HEAD BASELINE_ARTIFACT_PREFIX=hotpath-baseline
  export HEAD_STEP="Check out the head revision"
  export TRUSTED_PATHS=$'.github/workflows/\n.github/actions/\n.github/scripts/paired-benchmark.sh'
  export REPORT_FILE=report.json BASELINE_FILE=report.json SOURCE_ROOT="" RUN_ID=$RUN
  unset BASELINE_SHA
  event 1 "$WORKFLOW"
  printf '%s' "{\"number\": 7, \"base\": {\"ref\": \"main\", \"sha\": \"$TIP\"},
    \"head\": {\"ref\": \"feature\", \"sha\": \"$HEAD\"}}" > "$WORK_DIR/pr.json"
  artifacts "[$(artifact "hotpath-baseline-1-$BASE" 2026-11-09T10:00:05Z), $(artifact hotpath-report 2026-11-09T10:05:00Z)]"
  jobs "Check out the head revision" 2026-11-09T10:00:05Z
  fixture "repos/$REPO/compare/$BASE...$TIP" '{"status": "ahead"}'
  changed '[{"filename": "crates/hotpath-drain/src/lib.rs"}]'
  report "$WORK_DIR/baseline/report.json" "$BASE"
  report "$WORK_DIR/artifact/report.json" "$HEAD"
}

event() {
  printf '%s' "{\"workflow_run\": {\"id\": $RUN, \"run_attempt\": $1, \"path\": \"$2\",
    \"head_sha\": \"$HEAD\", \"repository\": {\"full_name\": \"$REPO\"}}}" > "$GITHUB_EVENT_PATH"
}
artifact() {
  printf '{"name": "%s", "expired": false, "created_at": "%s", "updated_at": "%s",
    "workflow_run": {"id": %s, "head_sha": "%s"}}' "$1" "$2" "$2" "$RUN" "$HEAD"
}
artifacts() { fixture "repos/$REPO/actions/runs/$RUN/artifacts" "{\"artifacts\": $1}"; }
jobs() {
  local attempt=${3:-1}
  fixture "repos/$REPO/actions/runs/$RUN/attempts/$attempt/jobs" "{\"jobs\": [{\"steps\": [
    {\"name\": \"Benchmark the base revision\", \"started_at\": \"2026-11-09T09:58:00Z\"},
    {\"name\": \"$1\", \"started_at\": \"$2\"}]}]}"
}
changed() { fixture "repos/$REPO/compare/$BASE...$HEAD" "{\"files\": $1}"; }
report() {
  printf '%s' "{\"type\": \"hotpath_report\", \"version\": \"0.28.0\",
    \"meta\": {\"git\": {\"sha\": \"$2\"}, \"ci\": {\"event\": \"pull_request\", \"run_id\": \"${3:-$RUN}\"},
    \"policy\": {\"source\": \"x\", \"path\": \"hotpath/policy.toml\"}}}" > "$1"
}

verify() { bash "$root/scripts/verify-pair.sh" > "$case_dir/verify.log" 2>&1; }
prepare() {
  BASELINE_SHA=$(sed -n 's/^baseline_sha=//p' "$GITHUB_OUTPUT")
  export BASELINE_SHA
  bash "$root/scripts/prepare.sh" > "$case_dir/prepare.log" 2>&1
}

# The relay must fall back: no verified baseline, the reason recorded.
expect_unpaired() {
  if ! verify; then
    fail "verify-pair.sh failed: $(cat "$case_dir/verify.log")"
    return
  fi
  if grep -q '^baseline_sha=' "$GITHUB_OUTPUT"; then
    fail "a forged baseline was verified"
  elif ! grep -qF "$1" "$WORK_DIR/unpaired" 2> /dev/null; then
    fail "expected the reason to name '$1', got '$(cat "$WORK_DIR/unpaired" 2> /dev/null)'"
  else
    passed=$((passed + 1))
  fi
}

# verify passes, prepare must still refuse the pair and relay the head alone.
expect_single() {
  verify || { fail "verify-pair.sh failed: $(cat "$case_dir/verify.log")"; return; }
  if ! prepare; then
    fail "prepare.sh failed: $(cat "$case_dir/prepare.log")"
  elif [ "$(cat "$WORK_DIR/endpoint")" != reports ]; then
    fail "a forged pair was prepared for $(cat "$WORK_DIR/endpoint")"
  elif ! grep -qF "$1" "$WORK_DIR/unpaired"; then
    fail "expected the reason to name '$1', got '$(cat "$WORK_DIR/unpaired")'"
  elif [ "$(jq -r '.meta.git.base_sha' "$WORK_DIR/upload.json")" != "$TIP" ]; then
    fail "the single upload is not stamped with the pull request's base"
  else
    passed=$((passed + 1))
  fi
}

# --- the trusted path --------------------------------------------------------

setup verified_pair
if verify && prepare; then
  body="$WORK_DIR/upload.json"
  if [ "$(cat "$WORK_DIR/endpoint")" != reports/paired ]; then
    fail "expected a pair, got $(cat "$WORK_DIR/endpoint"): $(cat "$WORK_DIR/unpaired" 2> /dev/null)"
  elif ! jq -e --arg base "$BASE" --arg head "$HEAD" '
      .comparison_mode == "same_runner"
      and .baseline.meta.git.sha == $base and .head.meta.git.sha == $head
      and .baseline.meta.git.base_sha == $base and .head.meta.git.base_sha == $base
      and .baseline.meta.ci.event == "pull_request" and .head.meta.ci.event == "pull_request"
      and .baseline.meta.ci.pull_request.number == 7 and .head.meta.ci.pull_request.head_sha == $head' \
    "$body" > /dev/null; then
    fail "the pair is not stamped as expected: $(cat "$body")"
  else
    passed=$((passed + 1))
  fi
else
  fail "$(cat "$case_dir/verify.log" "$case_dir/prepare.log" 2> /dev/null)"
fi

# --- forged job definitions --------------------------------------------------

# The fork edits the benchmark workflow to upload a baseline of its own.
setup modified_workflow
changed "[{\"filename\": \"$WORKFLOW\"}]"
expect_unpaired "changes trusted files $WORKFLOW"

# The fork adds a workflow of the same name, which is the one that ran.
setup added_workflow
event 1 .github/workflows/evil.yml
changed '[{"filename": ".github/workflows/evil.yml", "status": "added"}]'
expect_unpaired "changes trusted files .github/workflows/evil.yml"

# The fork edits the script the job runs before the head checkout.
setup modified_script
changed '[{"filename": ".github/scripts/paired-benchmark.sh"}]'
expect_unpaired ".github/scripts/paired-benchmark.sh"

# The fork moves a trusted file away and puts its own in place.
setup renamed_workflow
changed "[{\"filename\": \"docs/old.yml\", \"previous_filename\": \"$WORKFLOW\"}]"
expect_unpaired "$WORKFLOW"

# Too many changed files to see them all.
setup huge_change
changed "$(jq -cn '[range(300) | {filename: "src/f\(.).rs"}]')"
expect_unpaired "300 or more"

# --- forged artifacts --------------------------------------------------------

# Pull request code replaces the baseline artifact after the head checkout.
setup reuploaded_baseline
artifacts "[$(artifact "hotpath-baseline-1-$BASE" 2026-11-09T10:03:00Z)]"
expect_unpaired "uploaded after 'Check out the head revision' started"

# Pull request code uploads a second baseline next to the real one.
setup second_baseline
artifacts "[$(artifact "hotpath-baseline-1-$BASE" 2026-11-09T10:00:00Z), $(artifact "hotpath-baseline-1-$TIP" 2026-11-09T10:04:00Z)]"
expect_unpaired "the run has 2"

# A baseline of a commit the fork chose, not one of the base branch.
setup foreign_commit
artifacts "[$(artifact "hotpath-baseline-1-$BASE" 2026-11-09T10:00:00Z)]"
fixture "repos/$REPO/compare/$BASE...$TIP" '{"status": "diverged"}'
expect_unpaired "is not on the base branch"

# A name that does not end in a commit.
setup bad_name
artifacts "[$(artifact "hotpath-baseline-1-main" 2026-11-09T10:00:00Z)]"
expect_unpaired "does not end in a commit sha"

# A re-run: only the earlier attempt's baseline exists.
setup earlier_attempt
event 2 "$WORKFLOW"
jobs "Check out the head revision" 2026-11-09T11:00:05Z 2
expect_unpaired "the run has 0"

# The job never reached the head checkout, or has two of them.
setup no_head_step
jobs "Some other step" 2026-11-09T10:00:05Z
expect_unpaired "found 0"

# An artifact recorded for another run.
setup other_run
artifacts "[$(artifact "hotpath-baseline-1-$BASE" 2026-11-09T10:00:00Z | jq -c '.workflow_run.id = 1')]"
expect_unpaired "does not belong to run $RUN"

# --- forged report contents (the verified artifact holds something else) ----

setup baseline_of_other_commit
report "$WORK_DIR/baseline/report.json" "$TIP"
expect_single "the baseline report measured $TIP, not $BASE"

setup head_of_other_commit
report "$WORK_DIR/artifact/report.json" "$TIP"
expect_single "the head report measured $TIP, not $HEAD"

setup baseline_of_other_run
report "$WORK_DIR/baseline/report.json" "$BASE" 1
expect_single "the baseline report names run 1, not $RUN"

setup baseline_symlink
rm "$WORK_DIR/baseline/report.json"
ln -s "$WORK_DIR/artifact/report.json" "$WORK_DIR/baseline/report.json"
expect_single "no regular file"

setup two_baselines_in_one_file
report "$case_dir/one.json" "$BASE"
cat "$case_dir/one.json" "$case_dir/one.json" > "$WORK_DIR/baseline/report.json"
expect_single "holds 2 JSON values"

# --- relaying without pairing is unchanged ----------------------------------

setup head_only
: > "$GITHUB_OUTPUT"
if prepare && [ "$(cat "$WORK_DIR/endpoint")" = reports ] && [ ! -e "$WORK_DIR/unpaired" ] &&
  jq -e --arg tip "$TIP" '.meta.git.base_sha == $tip and .meta.ci.pull_request.number == 7' \
    "$WORK_DIR/upload.json" > /dev/null; then
  passed=$((passed + 1))
else
  fail "$(cat "$case_dir/prepare.log")"
fi

# --- upload.sh: a pair hotpath.rs refuses still relays the head ------------

# The fake `curl`: mints a token, and answers an upload of /api/v1/<path>
# with HTTP $FAKE_<path> (`reports/paired` as FAKE_reports_paired), logging
# each upload's path.
cat > "$scratch/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
out="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -w | -H | --url-query | --data-binary | -X) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
case "$url" in
  *audience=*) echo '{"value": "token"}'; exit 0 ;;
esac
path=${url#https://hotpath.rs/api/v1/}
echo "$path" >> "$CURL_LOG"
var="FAKE_$(printf '%s' "$path" | tr '/' '_')"
status=${!var}
echo '{"error": "fake", "code": "bad_request"}' > "$out"
printf '%s req1' "$status"
CURL
chmod +x "$scratch/bin/curl"

upload_case() {
  setup "$1"
  verify && prepare
  export CURL_LOG="$case_dir/curl.log" GITHUB_STEP_SUMMARY="$case_dir/summary.md" BENCHMARK=drain
  export ACTIONS_ID_TOKEN_REQUEST_URL="https://token?api-version=2" ACTIONS_ID_TOKEN_REQUEST_TOKEN=t
  export FAKE_reports_paired=$2 FAKE_reports=$3
  : > "$CURL_LOG"
  upload_exit=0
  bash "$root/scripts/upload.sh" > "$case_dir/upload.log" 2>&1 || upload_exit=$?
}

upload_case paired_accepted 201 500
if [ "$upload_exit" = 0 ] && [ "$(cat "$CURL_LOG")" = reports/paired ]; then
  passed=$((passed + 1))
else
  fail "exit $upload_exit, uploads: $(cat "$CURL_LOG")"
fi

upload_case paired_refused 400 201
if [ "$upload_exit" = 0 ] && [ "$(tr '\n' ' ' < "$CURL_LOG")" = "reports/paired reports " ] &&
  jq -e --arg head "$HEAD" '.meta.git.sha == $head and (has("baseline") | not)' "$WORK_DIR/upload-single.json" > /dev/null &&
  grep -q "refused the pair (HTTP 400)" "$WORK_DIR/unpaired"; then
  passed=$((passed + 1))
else
  fail "exit $upload_exit, uploads: $(cat "$CURL_LOG"), $(cat "$case_dir/upload.log")"
fi

# A server without the route yet.
upload_case paired_route_missing 404 201
if [ "$upload_exit" = 0 ] && [ "$(tr '\n' ' ' < "$CURL_LOG")" = "reports/paired reports " ]; then
  passed=$((passed + 1))
else
  fail "exit $upload_exit, uploads: $(cat "$CURL_LOG")"
fi

# Refusals the head alone would get too are not retried.
upload_case paired_unauthorized 401 201
if [ "$upload_exit" = 1 ] && [ "$(cat "$CURL_LOG")" = reports/paired ]; then
  passed=$((passed + 1))
else
  fail "exit $upload_exit, uploads: $(cat "$CURL_LOG")"
fi

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
