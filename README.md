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

## Source links

The `source_root` input sets the build workspace path, relative to the repository root, that prefixes the source links of the uploaded report:

| `source_root` | Uploaded `meta.source_root` |
|---|---|
| omitted or `""` (default) | the value hotpath resolved into the report, when it is a relative path; otherwise none, and hotpath.rs links no source |
| `.` | `""`: the repository root |
| a relative directory, e.g. `bench` | that directory |

Leave it unset unless the report's own value is wrong.

Compatibility: in `v1.0.0` an empty `source_root` forced repository-root links; it now means automatic resolution. Workflows that pass `source_root: ""` to force the repository root pass `source_root: .` instead.

The benchmark workflow, inputs and troubleshooting: [setup and usage docs](https://hotpath.rs/ci_integration).
