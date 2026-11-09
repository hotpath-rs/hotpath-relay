# Hotpath Relay

A GitHub Action that uploads [hotpath-rs](https://hotpath.rs) Rust performance reports from pull requests, including pull requests from forks, to [hotpath-cloud](https://hotpath.rs/cloud).

Fork pull requests get no OIDC token, so the benchmark job stores its report as an artifact. This action runs in a separate `workflow_run` workflow, finds the pull request through the GitHub API, and uploads the report without checking out or running any pull request code.

## Usage

`.github/workflows/hotpath-relay.yml`:

```yaml
name: hotpath relay

on:
  workflow_run:
    workflows: ["Benchmark"] # the `name:` of your benchmark workflow
    types: [completed]

permissions: {}

jobs:
  relay:
    runs-on: ubuntu-latest
    permissions:
      actions: read # download the report artifact
      id-token: write # authenticate the upload
      pull-requests: read # find the pull request
    steps:
      - uses: hotpath-rs/hotpath-relay@v1.0.0
        with:
          benchmark: my_benchmark
```

The benchmark workflow, inputs and troubleshooting: [setup and usage docs](https://hotpath.rs/ci_integration).

## Same-runner baselines

GitHub-hosted runners differ in CPU model from job to job, so a pull request measured in its own job and compared against the base branch's report from another job mixes hardware into wall-clock numbers. With `baseline_artifact_prefix` set, the benchmark job measures the pull request's base commit and its head one after the other, on one runner, and the relay uploads both as one same-runner pair. hotpath-cloud then compares the head against that baseline instead of the historical one.

The benchmark job, in this order:

1. Check out `github.event.pull_request.base.sha` and benchmark it, with no cache restored.
2. Upload its report as the artifact `<prefix>-${{ github.run_attempt }}-${{ github.event.pull_request.base.sha }}`.
3. Only then run the step named by `head_step` (default `Check out the head revision`), which checks out `github.event.pull_request.head.sha`, then benchmark it and upload the usual `hotpath-report` artifact.

hotpath's own [`cloud-paired-benchmark.yml`](https://github.com/hotpath-rs/hotpath/blob/main/.github/workflows/cloud-paired-benchmark.yml) is a complete example. The relay job also needs `contents: read`.

```yaml
      - uses: hotpath-rs/hotpath-relay@v1.0.0
        with:
          benchmark: my_benchmark
          baseline_artifact_prefix: hotpath-baseline
```

### What the relay verifies, and why

A `pull_request` run executes the workflow file of the pull request itself, so a fork can change the benchmark job to upload any baseline it likes, and anything inside a report (a commit sha, a CPU name, an event) is the word of whoever wrote it. The relay therefore trusts a baseline only on GitHub's own records of the run, read through the API, never the artifact's contents:

| A fork pull request that... | is caught because |
| --- | --- |
| edits the benchmark workflow, a reusable workflow or an action it runs | the pull request changes a trusted path: the workflow file that ran, and `trusted_paths` (default `.github/workflows/` and `.github/actions/`) |
| adds its own workflow with the benchmark's `name:` | that file is the one that ran, and the pull request adds it |
| renames a trusted file away and puts its own in place | renamed files are matched on their old path too |
| changes 300 files or more, so the comparison cannot list them all | an incomplete file list is never trusted |
| replaces the baseline artifact from pull request code | the artifact must be finalized no later than `head_step` started, by GitHub's timestamps; pull request code only runs after that |
| uploads a second baseline artifact | exactly one baseline artifact per run attempt is accepted |
| names a commit of its own choosing in the artifact | the commit must be the pull request's base or one of its ancestors |
| puts a report of another commit or another run in the artifact | each report must name the commit and the run verified for it |
| writes a symlink or several JSON values into the artifact | the file must be one regular JSON file inside the artifact |

When any check fails, the relay prints a warning naming it, relays the head report alone and hotpath-cloud compares it against the historical baseline, exactly as without pairing: an unverified baseline never decides a check. The same happens when hotpath.rs refuses a verified pair as inconsistent (HTTP 400, 404 or 422), for instance a base commit built with a hotpath release the server no longer reads. The relay job still never checks out or runs pull request code, and hotpath-cloud accepts a pair only from a `workflow_run` token, so a pull request job cannot send one directly. Before `head_step`, the benchmark job must run nothing a pull request controls: no cache restore (a cache saved by an earlier pull request run could poison the base build), no file of the pull request's checkout. The guarantee assumes GitHub-hosted runners, which are fresh per job; a self-hosted runner reused between jobs can carry state from earlier pull request code.
