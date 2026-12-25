# Don’t let compute hold you back

Working on native code and dealing with slow builds or cpu contention? 
Trying to start multiple sub-agents working on the same project? 

Use `blood-boiler` and offload all CPU-intensive tasks to the boiler. Run compilations, tests, lints and release builds on a beefy EC2 worker, transparently. 

Run `blood` or [`cargo`](wrapper/README.md#rust-and-cargo) as usual. The worker sends the results back.

After **10 idle minutes** (default), the worker saves Blood caches and crates.io downloads to S3. Lambda terminates the worker. Its replacement restores the caches.

## Hosted Boiler

[Sign up over SSH](gateway/README.md) with an Ed25519 key and an email code. [Configure the shims](wrapper/README.md#hosted-boiler) for direct SSH builds on a dedicated worker. Customers can choose public SSH or enroll the worker in their own tailnet. [Operators can install the hosted service](hosted/README.md) in a separate environment.

## Self-hosted Boiler

![The shim requests a worker from Lambda, syncs files and results over Tailscale SSH, and bypasses AWS for local commands.](docs/architecture.png)

### Requirements

| Component | Requirements |
| --- | --- |
| [AWS](infra/README.md#prerequisites) | IAM outbound identity federation and a regional quota of 16+ Standard On-Demand vCPUs for the default worker |
| [Tailscale](infra/README.md#tailnet-policy) | Worker tag `tag:blood-boiler` and SSH access as `builder` |
| [Client](wrapper/README.md#operation) | Linux x86-64, matching Blood compiler or Rust via rustup, Git working tree, rsync 3.1+, AWS CLI v2 with Lambda invoke permission, Tailscale signed in |

> **Use only with trusted people and code.** Builds share a Unix account, caches and an AWS role. Returned binaries can run on your machine.

### Get started

1. [Package the binaries](packaging/README.md) and [deploy with Terraform](infra/README.md) once.
2. On each client, [review uploads](wrapper/README.md#input-boundary) before [installing the shim](wrapper/README.md#install-or-update). The shim syncs uncommitted edits and non-ignored untracked files.
3. The first remote command starts the worker. Check stderr for `Worker ready` or `Local execution`.

```sh
blood test
blood build --dev myapp.main -o /tmp/myapp

# In a Rust workspace with the Cargo shim installed
cargo check --workspace
cargo run --bin server -- --port 8080
```

## Where commands run

| `BOILER_REMOTE` | [Supported commands](wrapper/README.md#operation) |
| --- | --- |
| `auto` (default) | Prefer the worker. Fall back locally only before submission, never for remote `cargo clean`. |
| `always` | Require a worker or fail. |
| `never` | Run locally. |

Unsupported commands, source edits, Blood builds without `-o` and Blood commands with [client-specific settings](wrapper/README.md#operation) always run locally. The shim never replays submitted jobs locally.

AWS may charge for storage, logs and controller activity while the worker is off.

## Guides

- [Build Blood from source](wrapper/README.md#build-blood-from-source) · [Uninstall the shim](wrapper/README.md#uninstall)
- [Test suites](packaging/README.md#run-the-tests) · [Loopback tests without AWS](wrapper/testing.md) · [Model verification](docs/verification.md) · [Verify a deployment](packaging/README.md#verify-a-deployment)
- [Worker lifecycle](docs/worker.md) · [Concurrent builds](docs/worker.md#concurrency-and-storage) · [Rust compiler cache](docs/worker.md#rust-compilation-cache) · [S3 snapshots](docs/worker.md#s3-snapshots)
- [Terraform state](infra/README.md#terraform-state) · [Troubleshooting and cleanup](infra/README.md#operation-and-cleanup)
