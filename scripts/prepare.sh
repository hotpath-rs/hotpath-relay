#!/usr/bin/env bash
# Stamps the downloaded report with the pull request found by find-pr.sh and
# writes the body to upload as $WORK_DIR/upload.json. The artifact was written
# by pull request code: it is read as data only, never executed.
set -euo pipefail

# Keep in sync with upload.sh. The raw file may be pretty-printed and shrink
# when compacted, so it gets headroom; this bound only stops a huge artifact
# from being fed to jq.
max_raw_bytes=$((4 * 5242880))

artifact_dir=$(cd -P "$WORK_DIR/artifact" && pwd -P)
report_path="$artifact_dir/$REPORT_FILE"
if [ -L "$report_path" ] || [ ! -f "$report_path" ]; then
  echo "::error::the artifact has no regular file '$REPORT_FILE'; check the report_file input and the path the benchmark job uploaded"
  exit 1
fi
# A directory inside the artifact must not lead outside of it.
report_dir=$(cd -P "$(dirname "$report_path")" && pwd -P)
case "$report_dir/" in
  "$artifact_dir"/*) ;;
  *)
    echo "::error::'$REPORT_FILE' resolves outside the artifact"
    exit 1
    ;;
esac

size=$(wc -c < "$report_path" | tr -d ' ')
if [ "$size" -gt "$max_raw_bytes" ]; then
  echo "::error::the report file is $size bytes, far over the 5 MiB (5242880 bytes) limit of hotpath.rs; measure fewer functions or split the benchmark"
  exit 1
fi

# A `source_root` that is a path relative to the repository root.
relative_root='def relative_root:
  type == "string" and utf8bytelength <= 1024
  and (test("^/|^[A-Za-z]:|\\\\") | not)
  and (explode | all(. >= 32 and . != 127))
  and (split("/") | all(. != ".."));'
if [ -n "$SOURCE_ROOT" ] && ! jq -en --arg root "$SOURCE_ROOT" "$relative_root"' $root | relative_root' > /dev/null; then
  echo "::error::the source_root input must be '.' or a path relative to the repository root of at most 1024 bytes, without '..' segments, backslashes, control characters or a drive letter"
  exit 1
fi

# The event is stamped, not trusted: the relay's token is a `workflow_run`
# one, which the server accepts only for a `pull_request` report. The pull
# request fields come from the lookup. Every other key of `meta` is kept,
# `policy` included. Compact, the form the benchmark job's size check measured.
# Without the `source_root` input the report's own value, resolved by the
# client, is kept when valid and removed otherwise; `.` is the repository root.
if ! jq -c --arg source_root "$SOURCE_ROOT" --slurpfile pr "$WORK_DIR/pr.json" "$relative_root"'
  if type != "object" then error("the report is not a JSON object") else . end
  | if $source_root == "" then
      if .meta.source_root | relative_root then . else del(.meta.source_root) end
    elif $source_root == "." then .meta.source_root = ""
    else .meta.source_root = $source_root end
  | .meta.ci.event = "pull_request"
  | .meta.git.base_sha = $pr[0].base.sha
  | .meta.ci.pull_request += {
      number: $pr[0].number,
      base_ref: $pr[0].base.ref,
      head_ref: $pr[0].head.ref,
      head_sha: $pr[0].head.sha
    }' "$report_path" > "$WORK_DIR/upload.json" 2> "$WORK_DIR/jq.err"; then
  # Flattened, so the message cannot start a workflow command on its own line.
  echo "::error::'$REPORT_FILE' is not a hotpath JSON report: $(head -c 500 "$WORK_DIR/jq.err" | tr '\r\n' '  ')"
  exit 1
fi
