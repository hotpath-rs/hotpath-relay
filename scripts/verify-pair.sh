#!/usr/bin/env bash
# Decides whether the benchmark run's baseline artifact can be trusted as a
# same-runner baseline, from GitHub's own records of the run and never from
# anything the run wrote. Writes `baseline_artifact` and `baseline_sha` to
# $GITHUB_OUTPUT when it can; otherwise writes the reason to
# $WORK_DIR/unpaired and exits 0, so the head report is relayed alone and
# compared against the historical baseline, as without pairing.
#
# A `pull_request` run executes the workflow file of the pull request, so a
# fork can rewrite the benchmark job and upload any baseline it likes. The
# baseline is trusted only when all of these hold:
#
#   1. The pull request changes none of the trusted paths: the workflow file
#      that ran and `TRUSTED_PATHS` (reusable workflows, actions). The job
#      definition was then the base branch's, which runs the base revision
#      and uploads its report before it checks out any pull request code.
#   2. Exactly one artifact of this run attempt is named
#      `<prefix>-<attempt>-<sha>`, where `<sha>` is a commit of the base
#      branch.
#   3. That artifact was finalized no later than the job's step named
#      `HEAD_STEP` started, by GitHub's timestamps: an artifact replaced by
#      pull request code (which runs only after that step) is newer.
#
# The relay downloads and reads the artifact as data only (`prepare.sh`).
set -euo pipefail

unpaired() {
  # Flattened, so the reason cannot start a workflow command on its own line.
  reason=$(printf '%s' "$1" | tr '\r\n' '  ')
  printf '%s' "$reason" > "$WORK_DIR/unpaired"
  echo "::warning::hotpath-relay: same-runner verification unavailable ($reason); relaying the head report alone, compared against the historical baseline"
  exit 0
}

if ! [[ "$BASELINE_ARTIFACT_PREFIX" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; then
  echo "::error::the baseline_artifact_prefix input must be 1-64 characters from [A-Za-z0-9._-]"
  exit 1
fi
if [ -z "$HEAD_STEP" ]; then
  echo "::error::the head_step input must not be empty"
  exit 1
fi

event() { jq -er "$1" "$GITHUB_EVENT_PATH"; }
run_id=$(event '.workflow_run.id | tostring')
attempt=$(event '.workflow_run.run_attempt | tostring')
workflow_path=$(event '.workflow_run.path')
run_repo=$(event '.workflow_run.repository.full_name')
if [ "$run_repo" != "$GITHUB_REPOSITORY" ]; then
  unpaired "the benchmark run belongs to $run_repo, not $GITHUB_REPOSITORY"
fi
pr_base_sha=$(jq -er '.base.sha' "$WORK_DIR/pr.json")

# 2. The one baseline artifact of this attempt, and the commit it names.
prefix="$BASELINE_ARTIFACT_PREFIX-$attempt-"
gh api --paginate "repos/$GITHUB_REPOSITORY/actions/runs/$run_id/artifacts?per_page=100" \
  --jq '.artifacts[]' | jq -s --arg prefix "$prefix" \
  'map(select(.name | startswith($prefix)))' > "$WORK_DIR/baseline-artifacts.json"
count=$(jq length "$WORK_DIR/baseline-artifacts.json")
if [ "$count" != 1 ]; then
  unpaired "expected one artifact named $prefix<base sha>, the run has $count"
fi
artifact=$(jq -c '.[0]' "$WORK_DIR/baseline-artifacts.json")
name=$(jq -r '.name' <<< "$artifact")
sha=${name#"$prefix"}
if ! [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
  unpaired "the baseline artifact name $name does not end in a commit sha"
fi
if [ "$(jq -r '.expired' <<< "$artifact")" != false ]; then
  unpaired "the baseline artifact has expired"
fi
if [ "$(jq -r '.workflow_run.id | tostring' <<< "$artifact")" != "$run_id" ] ||
  [ "$(jq -r '.workflow_run.head_sha' <<< "$artifact")" != "$HEAD_SHA" ]; then
  unpaired "the baseline artifact does not belong to run $run_id at $HEAD_SHA"
fi
# The later of its creation and last update: whichever GitHub bumps when the
# upload is finalized.
finalized=$(jq -er '[.created_at, .updated_at] | map(fromdateiso8601) | max' <<< "$artifact") ||
  unpaired "the baseline artifact has no upload time"

# 3. It existed before any pull request code was checked out.
gh api --paginate "repos/$GITHUB_REPOSITORY/actions/runs/$run_id/attempts/$attempt/jobs?per_page=100" \
  --jq '.jobs[]' | jq -s --arg step "$HEAD_STEP" \
  '[.[] | .steps[]? | select(.name == $step)]' > "$WORK_DIR/head-steps.json"
steps=$(jq length "$WORK_DIR/head-steps.json")
if [ "$steps" != 1 ]; then
  unpaired "expected one step named '$HEAD_STEP' in the run, found $steps"
fi
started=$(jq -er '.[0].started_at | select(type == "string") | fromdateiso8601' "$WORK_DIR/head-steps.json") ||
  unpaired "the step '$HEAD_STEP' never started"
if [ "$finalized" -gt "$started" ]; then
  unpaired "the baseline artifact was uploaded after '$HEAD_STEP' started, so pull request code may have written it"
fi

# The baseline commit is on the base branch: the pull request's base commit
# as GitHub records it, or one of its ancestors.
status=$(gh api "repos/$GITHUB_REPOSITORY/compare/$sha...$pr_base_sha" --jq .status) ||
  unpaired "could not compare $sha with the base commit $pr_base_sha"
case "$status" in
  identical | ahead) ;;
  *) unpaired "the baseline commit $sha is not on the base branch (compared with $pr_base_sha: $status)" ;;
esac

# 1. The pull request changes no trusted path. The comparison lists at most
# 300 files: a larger change cannot be checked, so it is not trusted.
gh api "repos/$GITHUB_REPOSITORY/compare/$sha...$HEAD_SHA" > "$WORK_DIR/compare.json" ||
  unpaired "could not list the files the pull request changes"
files=$(jq '.files | if type == "array" then length else -1 end' "$WORK_DIR/compare.json")
if [ "$files" -lt 0 ] || [ "$files" -ge 300 ]; then
  unpaired "the comparison with $sha lists no files or 300 or more, too many to check the trusted paths"
fi
jq '[.files[] | .filename, (.previous_filename // empty)]' "$WORK_DIR/compare.json" > "$WORK_DIR/changed.json"
trusted=$(printf '%s\n%s\n' "$workflow_path" "$TRUSTED_PATHS" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed '/^$/d')
changed=$(jq -c --arg trusted "$trusted" '
  ($trusted | split("\n")) as $paths
  | [.[] | select(. as $file | $paths | any(. as $path
      | if $path | endswith("/") then $file | startswith($path) else $file == $path end))]
  | unique' "$WORK_DIR/changed.json")
if [ "$changed" != "[]" ]; then
  unpaired "the pull request changes trusted files $(jq -r 'join(", ")' <<< "$changed")"
fi

{
  echo "baseline_artifact=$name"
  echo "baseline_sha=$sha"
} >> "$GITHUB_OUTPUT"
echo "::notice::hotpath-relay: baseline $sha verified as measured before pull request code in run $run_id"
