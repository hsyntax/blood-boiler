# blood-boiler

Run `blood` or [`cargo`](wrapper/README.md#rust-and-cargo) as usual. An ephemeral EC2 worker builds on NVMe and sends the result back to your machine.
By default, after **10 minutes idle**, the worker saves Blood caches and crates.io downloads to S3 and Lambda terminates it. The next worker restores the caches.

## Hosted Boiler

[Sign up over SSH](gateway/README.md) with an Ed25519 key and an email code. [Configure the shims](wrapper/README.md#hosted-boiler) for direct SSH builds on a dedicated worker. Customers can choose public SSH or enroll the worker in their own tailnet. [Operators can install the hosted service](hosted/README.md) in a separate environment.

## Self-hosted Boiler

![The blood shim asks Lambda for a worker. Changed files and results travel over Tailscale SSH. The worker saves and restores caches through S3. Local commands bypass AWS.](docs/architecture.png)

### Requirements

| Bring your own | What you need |
| --- | --- |
| [AWS account](infra/README.md#prerequisites) | IAM outbound identity federation and a regional quota of at least 16 Standard On-Demand vCPUs for the default worker |
| [Tailscale tailnet](infra/README.md#tailnet-policy) | Worker tag `tag:blood-boiler` and Tailscale SSH access as `builder` |
| [Build client](wrapper/README.md#operation) | Matching Blood compiler or Rust via rustup on Linux x86-64, Git working tree, rsync 3.1+, AWS CLI v2 with permission to invoke Lambda, and a signed-in Tailscale client |

> **Use only with trusted people and code.** Builds share a Unix account, caches and an AWS role. The worker can return executables that run on your machine.

## Get started

1. **Deploy once.** [Package the binaries](packaging/README.md) and [deploy with Terraform](infra/README.md). The first remote command starts the worker.
2. **On each machine**, [review what gets uploaded](wrapper/README.md#input-boundary), then [install the shim](wrapper/README.md#install-or-update) alongside your compiler.
3. **In your project**, run your usual commands. Check stderr for `Worker ready` or `Local execution`.

```sh
blood test
blood build --dev myapp.main -o /tmp/myapp

# In a Rust workspace with the Cargo shim installed
cargo check --workspace
cargo run --bin server -- --port 8080
```

The shim syncs changes, including uncommitted edits and non-ignored untracked files.

## Where commands run

| `BOILER_REMOTE` | [Supported commands](wrapper/README.md#operation) |
| --- | --- |
| `auto` (default) | Prefer the worker. Allow local fallback before submission, except for remote `cargo clean`. |
| `always` | Require a worker or fail. |
| `never` | Use the local compiler. |

Unsupported commands, source edits, Blood builds without `-o` and Blood commands with [client-specific settings](wrapper/README.md#operation) stay local in every mode. The shim never replays a submitted job locally.

## Guides

- [Build Blood from source](wrapper/README.md#build-blood-from-source) · [Uninstall the shim](wrapper/README.md#uninstall)
- [Test locally without AWS](packaging/README.md#try-it-locally) · [Model verification](docs/verification.md) · [Verify a deployment](packaging/README.md#verify-a-deployment)
- [Worker lifecycle](docs/worker.md) · [Concurrent builds](docs/worker.md#concurrency-and-storage) · [Rust compilation cache](docs/worker.md#rust-compilation-cache) · [S3 snapshots](docs/worker.md#s3-snapshots)
- [Terraform state](infra/README.md#terraform-state) · [Troubleshooting and cleanup](infra/README.md#operation-and-cleanup)

AWS can still charge for storage, logs and controller activity while the worker is off.
