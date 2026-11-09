#!/usr/bin/env bash
# Stamps the downloaded report with the pull request found by find-pr.sh and
# writes the body to upload as $WORK_DIR/upload.json, and where it goes as
# $WORK_DIR/endpoint. With a verified baseline (verify-pair.sh) the body is a
# same-runner pair for `reports/paired`; when the pair's contents do not
# match what was verified, the reason goes to $WORK_DIR/unpaired and the head
# report is prepared alone for `reports`, as without pairing. The artifacts
# were written by pull request code: they are read as data only, never
# executed.
set -euo pipefail

# Keep in sync with upload.sh. The raw file may be pretty-printed and shrink
# when compacted, so it gets headroom; this bound only stops a huge artifact
# from being fed to jq.
max_raw_bytes=$((4 * 5242880))

# Prints the regular file `$2` inside the artifact directory `$1`, never a
# path that leads outside of it; or why not, and fails.
artifact_file() {
  local artifact_dir report_path report_dir size
  artifact_dir=$(cd -P "$1" && pwd -P)
  report_path="$artifact_dir/$2"
  if [ -L "$report_path" ] || [ ! -f "$report_path" ]; then
    echo "the artifact has no regular file '$2'; check the report_file input and the path the benchmark job uploaded"
    return 1
  fi
  # A directory inside the artifact must not lead outside of it.
  report_dir=$(cd -P "$(dirname "$report_path")" && pwd -P)
  case "$report_dir/" in
    "$artifact_dir"/*) ;;
    *)
      echo "'$2' resolves outside the artifact"
      return 1
      ;;
  esac
  size=$(wc -c < "$report_path" | tr -d ' ')
  if [ "$size" -gt "$max_raw_bytes" ]; then
    echo "the report file is $size bytes, far over the 5 MiB (5242880 bytes) limit of hotpath.rs; measure fewer functions or split the benchmark"
    return 1
  fi
  printf '%s' "$report_path"
}

if ! report_path=$(artifact_file "$WORK_DIR/artifact" "$REPORT_FILE"); then
  echo "::error::$report_path"
  exit 1
fi

# The pull request fields of a report, from the lookup. The event is
# stamped, not trusted: the relay's token is a `workflow_run` one, which the
# server accepts only for a `pull_request` report. Every other key of `meta`
# is kept, `policy` included.
# shellcheck disable=SC2016 # jq program, its $names are jq's
stamp='
  def stamp($base_sha):
    if type != "object" then error("the report is not a JSON object") else . end
    | .meta.source_root = $source_root
    | .meta.ci.event = "pull_request"
    | .meta.git.base_sha = $base_sha
    | .meta.ci.pull_request += {
        number: $pr[0].number,
        base_ref: $pr[0].base.ref,
        head_ref: $pr[0].head.ref,
        head_sha: $pr[0].head.sha
      };'

unpaired() {
  printf '%s' "$1" | tr '\r\n' '  ' > "$WORK_DIR/unpaired"
  echo "::warning::hotpath-relay: same-runner pair refused ($(cat "$WORK_DIR/unpaired")); relaying the head report alone, compared against the historical baseline"
}

# Both sides stamped alike, the base commit taken from verify-pair.sh (the
# artifact name GitHub recorded) rather than from either report, which is
# only checked against it. Each report must name the commit verified for it
# and this run, so a report swapped between artifacts or runs is not paired.
if [ -n "${BASELINE_SHA:-}" ] && [ ! -s "$WORK_DIR/unpaired" ]; then
  if ! baseline_path=$(artifact_file "$WORK_DIR/baseline" "$BASELINE_FILE"); then
    unpaired "$baseline_path"
  elif jq -c --arg source_root "$SOURCE_ROOT" --slurpfile pr "$WORK_DIR/pr.json" \
    --slurpfile baseline "$baseline_path" --arg base_sha "$BASELINE_SHA" \
    --arg run_id "$RUN_ID" --arg head_sha "$HEAD_SHA" "$stamp"'
    def run_of($side): (.meta.ci.run_id // "" | tostring) as $id
      | if $id == $run_id then . else error("the \($side) report names run \($id), not \($run_id)") end;
    def measured($side; $sha): if .meta.git.sha == $sha then .
      else error("the \($side) report measured \(.meta.git.sha), not \($sha)") end;
    ($baseline | if length == 1 then .[0] else error("the baseline artifact holds \(length) JSON values") end) as $b
    | {
        comparison_mode: "same_runner",
        baseline: ($b | stamp($base_sha) | measured("baseline"; $base_sha) | run_of("baseline")),
        head: (stamp($base_sha) | measured("head"; $head_sha) | run_of("head"))
      }' "$report_path" > "$WORK_DIR/upload.json" 2> "$WORK_DIR/jq.err"; then
    echo "reports/paired" > "$WORK_DIR/endpoint"
    # The head alone, for upload.sh to fall back on if hotpath.rs refuses
    # the pair itself (a base commit built with an older hotpath, say).
    jq -c '.head' "$WORK_DIR/upload.json" > "$WORK_DIR/upload-single.json"
    exit 0
  else
    unpaired "$(head -c 500 "$WORK_DIR/jq.err")"
  fi
fi

# The head report alone, against the base commit of the lookup. Compact, the
# form the benchmark job's size check measured.
if ! jq -c --arg source_root "$SOURCE_ROOT" --slurpfile pr "$WORK_DIR/pr.json" "$stamp"'
  stamp($pr[0].base.sha)' "$report_path" > "$WORK_DIR/upload.json" 2> "$WORK_DIR/jq.err"; then
  # Flattened, so the message cannot start a workflow command on its own line.
  echo "::error::'$REPORT_FILE' is not a hotpath JSON report: $(head -c 500 "$WORK_DIR/jq.err" | tr '\r\n' '  ')"
  exit 1
fi
echo "reports" > "$WORK_DIR/endpoint"
