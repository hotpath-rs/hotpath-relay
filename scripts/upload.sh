#!/usr/bin/env bash
# Uploads $WORK_DIR/upload.json to hotpath.rs at the API path in
# $WORK_DIR/endpoint (prepare.sh), authenticated by a GitHub OIDC
# token for the `hotpath.rs` audience. The server's answer is shown whatever
# the status: in the step summary, and on one line in an `::error::`
# annotation when the upload was rejected. On success a `comment.error` means
# the server could not post or update the pull request comment.
set -euo pipefail

upload="$WORK_DIR/upload.json"
response="$WORK_DIR/response.json"
endpoint=$(cat "$WORK_DIR/endpoint")

# The rewrite added fields after the benchmark job checked the size: check
# the body actually sent. Never truncated.
# Keep in sync with hotpath::json::cloud_api::MAX_REPORT_BYTES, and for a
# pair with hotpath-backend's MAX_PAIR_BODY_BYTES (two reports and 4 KiB).
max_bytes=5242880
case "$endpoint" in
  reports) ;;
  reports/paired) max_bytes=$((2 * max_bytes + 4096)) ;;
  *)
    echo "::error::hotpath-relay: unknown endpoint '$endpoint'"
    exit 1
    ;;
esac
size=$(wc -c < "$upload" | tr -d ' ')
if [ "$size" -gt "$max_bytes" ]; then
  echo "::error::the upload is $size bytes, over the $max_bytes bytes limit of hotpath.rs; measure fewer functions or split the benchmark"
  exit 1
fi

# `ACTIONS_ID_TOKEN_REQUEST_URL` always carries an `api-version` query, so the
# audience is appended with `&`.
if ! token=$(curl -sS --fail \
  -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=hotpath.rs" | jq -er .value); then
  echo "::error::could not mint the GitHub OIDC token; the relay job needs 'id-token: write'"
  exit 1
fi
echo "::add-mask::$token"

# POSTs the file $2 to /api/v1/$1, gzipped like the hotpath client's uploads
# (two reports at the limit are over nginx's wire limit uncompressed; the
# server caps the decompressed size), and adds the answer to the step
# summary. Sets `status` and `body`.
post() {
  local path=$1 file=$2 out request_id
  gzip -9 -c "$file" > "$file.gz"
  if ! out=$(curl -sS -X POST "https://hotpath.rs/api/v1/$path" \
    --url-query "benchmark=$BENCHMARK" \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    -H "Content-Encoding: gzip" \
    --data-binary "@$file.gz" \
    -o "$response" -w '%{http_code} %header{x-request-id}'); then
    echo "::error::hotpath.rs unreachable"
    exit 1
  fi
  read -r status request_id <<< "$out"
  touch "$response"
  # A body that is not JSON is flattened by hand, so neither form can start a
  # workflow command on a line of its own.
  body=$(jq -c . "$response" 2>/dev/null || head -c 2000 "$response" | tr '\r\n' '  ')
  {
    echo "## hotpath.rs $BENCHMARK benchmark"
    if [ "$path" = reports/paired ]; then
      echo "Same-runner pair: the base commit was measured in the benchmark job before the pull request's code."
    elif [ -s "$WORK_DIR/unpaired" ]; then
      echo "Same-runner comparison unavailable ($(cat "$WORK_DIR/unpaired")): the head report was compared against the historical baseline."
    fi
    echo "HTTP $status, request ${request_id:--}"
    echo '```'; jq . "$response" 2>/dev/null || cat "$response"; echo '```'
  } >> "$GITHUB_STEP_SUMMARY"
}

post "$endpoint" "$upload"
# A pair hotpath.rs refuses as a pair (its two reports inconsistent, a base
# commit built with a hotpath it no longer reads, a server without the
# route) still leaves the head to judge: it is relayed alone, against the
# historical baseline. Other refusals (auth, quota) would refuse it too.
if [ "$endpoint" = reports/paired ] && [[ "$status" =~ ^(400|404|422)$ ]]; then
  printf 'hotpath.rs refused the pair (HTTP %s): %s' "$status" "$body" | head -c 1000 | tr '\r\n' '  ' > "$WORK_DIR/unpaired"
  echo "::warning::hotpath-relay: $(cat "$WORK_DIR/unpaired"); relaying the head report alone, compared against the historical baseline"
  post reports "$WORK_DIR/upload-single.json"
fi
if [ "$status" != 201 ] && [ "$status" != 200 ]; then
  echo "::error::hotpath.rs rejected the report (HTTP $status): $body"
  exit 1
fi
comment_error=$(jq -r '.comment.error // empty' "$response" 2>/dev/null | tr '\r\n' '  ' || true)
if [ -n "$comment_error" ]; then
  echo "::warning::hotpath.rs comment failed: $comment_error"
fi
