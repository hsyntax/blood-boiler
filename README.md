# Boiler — A build accelerator for Rust, Blood and Go

*Don’t let compute slow down your agents.*

Run [`cargo`](wrapper/README.md#rust-and-cargo), [`go`](wrapper/README.md#go) and `blood` as usual. Boiler transparently offloads CPU-intensive work to powerful, on-demand EC2 workers, keeping your machine responsive while multiple agents build in parallel.

After **5 idle minutes** (default), the worker saves Blood caches and crates.io downloads to S3. Lambda terminates the worker. Its replacement restores the caches.

![In auto mode, Boiler asks Lambda for a ready EC2 worker. If none is ready, it builds on the local machine or VM when the estimate fits, at least two CPUs are free and memory pressure is low. Otherwise it requests a worker. Remote builds exchange changes and results over Tailscale SSH.](docs/architecture.png)

## Requirements

| Component | Requirements |
| --- | --- |
| [AWS](infra/README.md#prerequisites) | IAM outbound identity federation and a regional quota of 16+ Standard On-Demand vCPUs for the default worker |
| [Tailscale](infra/README.md#tailnet-policy) | Worker tag `tag:blood-boiler` and SSH access as `builder` |
| [Client](wrapper/README.md#operation) | Linux x86-64, matching Blood compiler, Rust via rustup or a stable Go release, Git working tree, rsync 3.1+, libcurl with SigV4 support, [AWS credentials](wrapper/README.md#controller-access) with Lambda invoke permission, Tailscale signed in |

> **Use only with trusted people and code.** Builds share a Unix account, caches and an AWS role. Docker access gives builds root-level control of the worker. Returned binaries can run on your machine.

## Get started

1. [Package the binaries](packaging/README.md) and [deploy with Terraform](infra/README.md) once.
2. On each client, [review uploads](wrapper/README.md#input-boundary) before [installing the shim](wrapper/README.md#install-or-update). The shim syncs uncommitted edits and non-ignored untracked files.
3. Run a supported command and check stderr for `Worker ready` or `Local execution`. Use `BOILER_REMOTE=always blood check` to verify a new deployment.

```sh
blood test
blood build --dev myapp.main -o /tmp/myapp

# In a Rust workspace with the Cargo shim installed
cargo check --workspace
cargo run --bin server -- --port 8080

# In a Go module with the Go shim installed
go test -race ./...
go build -buildvcs=false -o app ./cmd/app
```

The default EC2 worker includes [Docker Engine for Testcontainers](docs/worker.md#docker-and-testcontainers). Use `BOILER_REMOTE=always go test -count=1 ./...` or `BOILER_REMOTE=always cargo test` to run integration tests there. Tests that run locally still need a local container runtime.

## Where commands run

| `BOILER_REMOTE` | [Supported commands](wrapper/README.md#operation) |
| --- | --- |
| `auto` (default) | Reuse a ready worker. Otherwise run locally if the [estimated CPU demand](wrapper/README.md#local-cpu-reservations) fits and at least two logical CPUs are free. Request a worker if CPU is short or memory pressure is high. |
| `always` | Require a worker or fail. |
| `never` | Run locally. |

With a controller in `auto`, Go tests and vet try local capacity first, except that multi-package race tests reuse a ready worker when available. See [Go routing](wrapper/README.md#go). The client can fall back locally before submission. [Remote `cargo clean`](wrapper/README.md#cargo-outputs-and-cleanup) requires a ready worker and never falls back to local deletion. The shim never replays submitted jobs locally.

Unsupported commands, source edits, Blood builds without `-o` and Blood commands with [client-specific settings](wrapper/README.md#operation) always run locally.

### How Boiler learns CPU demand

Boiler keeps separate estimates for each workspace path, command and build profile. For example, `cargo check` starts at **2 CPUs**. After five qualifying local builds, Boiler uses the [90th percentile of recent CPU peaks](wrapper/README.md#local-cpu-reservations). In this example, 2.8 CPUs rounds up to **3 CPUs**.

![Example for cargo check in one workspace. Five builds peak at 1.6, 2.4, 1.9, 2.8 and 2.2 CPUs. The 90th percentile is 2.8, so the next estimate is 3 CPUs.](docs/cpu-learning.png)

Concurrent builds share the local CPU budget across worktrees. Each worktree learns its own estimates.

## Costs

Ten hours of builds cost **about $10.05 a month** on the default `c8id.4xlarge` in Oregon (`us-west-2`) when split into ten one-hour sessions. Count overlapping builds once. Four jobs running together for an hour count as one active build hour.

These monthly estimates assume each session starts a new worker and adds two minutes for startup and shutdown plus the default five idle minutes. Back-to-back builds share that overhead. Frequent short sessions cost more.

| Active build hours | Billed worker hours | Compute + disk | S3 | Networking | Other AWS | Monthly total |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1.12 | $0.99 | $0.02 | $0.01 | $0.05 | **$1.07** |
| 5 | 5.58 | $4.96 | $0.03 | $0.03 | $0.05 | **$5.06** |
| 10 | 11.17 | $9.92 | $0.03 | $0.06 | $0.05 | **$10.05** |
| 100 | 111.67 | $99.15 | $0.12 | $0.56 | $0.05 | **$99.88** |

<details>
<summary>Pricing assumptions and how to adjust the estimate</summary>

For a different schedule, multiply billed worker hours by $0.89376 and add $0.073 per month. Each extra five-minute idle period costs about $0.07. Estimates use December 2026 prices in USD for a 30-day month, before credits, discounts and taxes.

- **Compute + disk** includes [Linux On-Demand EC2](https://aws.amazon.com/ec2/pricing/on-demand/) at $0.88704/hour and an 8 GiB [gp3 root disk](https://aws.amazon.com/ebs/pricing/) at $0.08/GB-month, prorated while the worker exists.
- **[S3 Standard](https://aws.amazon.com/s3/pricing/)** assumes 1 GB of average storage at $0.023/GB-month, plus 150 PUT/LIST and 200 GET requests per billed worker hour at $0.005 and $0.0004 per 1,000 respectively. Cache objects expire after seven days. A larger cache or heavy sccache use increases this cost.
- **Networking** includes one [public IPv4 address](https://aws.amazon.com/vpc/pricing/) at $0.005/hour. Same-region S3 transfers are free. The estimate assumes returned artifacts fit within the account's shared [100 GB monthly internet transfer allowance](https://aws.amazon.com/ec2/pricing/on-demand/).
- **Other AWS** includes a $0.05 monthly allowance for [ECR](https://aws.amazon.com/ecr/pricing/) and [DynamoDB](https://aws.amazon.com/dynamodb/pricing/on-demand/). The estimate assumes [Lambda](https://aws.amazon.com/lambda/pricing/), [Scheduler](https://aws.amazon.com/eventbridge/pricing/) and [CloudWatch](https://aws.amazon.com/cloudwatch/pricing/) fit within available free allowances. Storage and controller activity continue between sessions.

</details>

## Guides

- [Build Blood from source](wrapper/README.md#build-blood-from-source) · [Add a toolchain](docs/toolchains.md) · [Uninstall the shim](wrapper/README.md#uninstall)
- [Test suites](packaging/README.md#run-the-tests) · [Loopback tests without AWS](wrapper/testing.md) · [Model verification](docs/verification.md) · [Verify a deployment](packaging/README.md#verify-a-deployment)
- [Worker lifecycle](docs/worker.md) · [Concurrent builds](docs/worker.md#concurrency-and-storage) · [Rust compiler cache](docs/worker.md#rust-compilation-cache) · [S3 snapshots](docs/worker.md#s3-snapshots)
- [Terraform state](infra/README.md#terraform-state) · [Troubleshooting and cleanup](infra/README.md#operation-and-cleanup)
