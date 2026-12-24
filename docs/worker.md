# Worker lifecycle

1. **Acquire.** The client invokes Lambda with an acquire request. The [controller](../controller/src/lifecycle.blood) serializes transitions and records the selected subnet and EC2 client token in DynamoDB before launching. A definite capacity rejection lets the same invocation immediately try the next availability zone. A lost response triggers lookup by client token. Concurrent callers poll for the same worker.
2. **Boot.** [Cloud-init](../infra/cloud-init.tftpl) mounts the single instance-store NVMe disk at `/srv/blood`, installs the checksum-pinned deployment artifacts, joins Tailscale with the EC2 role, and starts the [worker](../worker/src/service.blood). The worker attempts cache restoration before reporting its Tailscale IPv4 address. There is no inbound public SSH rule.
3. **Sync.** Git selects tracked and non-ignored untracked files, including local edits. The client turns that list into rsync include rules and sends changes directly from the checkout over Tailscale SSH. Rsync deletes stale remote files. Review the inputs for secrets. Exclusions do not provide secret detection. Source and compiler output bypass Lambda.
4. **Execute.** A lease spans upload, execution and fetch. Different worktrees can use different slots concurrently. For Blood jobs with `package.lock` at the synced root, the worker [fetches locked dependencies](../worker/src/packages.blood) into `cache/packages` using the selected compiler inside the same job scope. After a successful fetch, the requested command runs from the original working directory. The worker streams the compiler's output, and the client downloads successful executable builds. Qualified `blood run` entries on Linux x86-64 build remotely and run on the client.
5. **Drain.** The worker reports every 30 seconds. After a failed heartbeat, the first retry waits 500–999 ms. Subsequent delays double with random jitter up to 30 seconds. After 10 idle minutes, it closes admission, saves dirty caches and reports completion. Lambda terminates the instance, deleting its root volume. The shutdown service logs out of Tailscale. Ephemeral registration also handles an abrupt loss of the host.

The controller calls DynamoDB and EC2 directly over HTTPS. Its [libcurl binding](../controller/transport.c) signs requests with the Lambda role's temporary credentials and reuses connections. The runtime also uses libcurl for Lambda events and replies. The client and worker still use AWS CLI v2 for Lambda invocation and the worker uses it for S3 transfers.

## Shutdown and recovery

The [scheduled watchdog](../infra/controller.tf) runs every minute. Defaults allow 15 minutes to bootstrap. After 90 seconds without a heartbeat, the controller withholds the worker from clients. Five minutes of silence triggers termination, with a 75-second grace period on recovery from a controller outage. The watchdog checks for orphaned workers with the project, role and launch template tags. It allows three minutes for new instances and enforces the hard age limit even if it cannot read the lease. Watchdog failures trigger a CloudWatch alarm. The alarm has no notification destination by default.

Ten minutes before the maximum lifetime, the worker stops admitting jobs and waits for active jobs to finish before checkpointing. A stalled drain gets up to ten minutes. **The six-hour hard lifetime can interrupt running builds or a snapshot.** Cloud-init arms a separate systemd poweroff timer at boot for `max_seconds + 120`. Guest shutdown terminates the instance. Monitor costs and verify termination after deployment.

## Concurrency and storage

| Path on the NVMe mount | Lifetime and ownership |
| --- | --- |
| `workspaces/<id>/src` | Incremental mirror for one client, user and project path |
| `workspaces/<id>/store` | Private Blood database for that mirror |
| `workspaces/<id>/target` | Cargo artifacts and incremental state, isolated from source deletion |
| `cargo/` and `rustup/` | Shared Cargo home, proxies and Rust toolchains on NVMe |
| `jobs/<id>/` | Request, temporary files and requested output, cleaned on release |
| `cache/registry` | Cargo registry, linked from `cargo/registry` |
| `cache/objects` | Shared Blood objects and compiler receipts |
| `cache/packages` | Shared sealed packages and provenance |

Cargo and Blood have separate workspace IDs even at the same path. The worker serializes first-use toolchain and Clippy installation under a lock. For Cargo, rsync stamps changed files on arrival so restored or backdated edits invalidate local build fingerprints.

Deploy the worker and wrapper together. The wrapper renews its reservation every 20 seconds directly over Tailscale. After 90 seconds without renewal the worker can stop the named systemd scope and reclaim the workspace on the next heartbeat or reservation. Interrupting a job requests cancellation immediately. One worktree runs one command at a time. Competing jobs wait for a free slot. The worker records the owning scope under the slot lock before launch. The scoped command inherits that lock through startup. Before reusing a slot, the worker checks the previous scope with systemd. Even a surviving child that closed all inherited descriptors keeps the slot occupied until its scope exits.

## Build limits

Each command runs in its own systemd scope for up to six hours. Blood and Cargo default to seven parallel jobs. Each scope can use up to seven vCPUs of CPU time. [Per-run limits](../wrapper/README.md#per-run-cpu-and-job-limits) let you lower the CPU cap with `BOILER_CPUS` or reduce compiler parallelism with `BLOOD_JOBS`, `CARGO_BUILD_JOBS` or Cargo's `-j`. The worker caps compiler parallelism at the requested CPU limit. All scopes share the `boiler.slice` CPU quota with equal weights. The Blood jobserver also uses the shared CPU budget as its slot count.

| Instance type | Concurrent slots | Shared vCPU limit | Memory limit per slot |
| --- | ---: | ---: | ---: |
| `c8id.4xlarge` (default) | 4 | 15 | (Linux `MemTotal` − 1.5 GiB) ÷ 4, rounded down to MiB |
| `c8id.8xlarge` | 4 | 28 | 14 GiB |
| `c8id.16xlarge` | 8 | 56 | 14 GiB |

At startup, cloud-init writes the slot count, shared vCPU limit and memory limit in MiB to `/srv/blood/use-systemd`. The worker checks these values against the host’s online CPU count and memory, then checks the configured `boiler.slice` quota before scheduling. A missing or mismatched profile, including a legacy slot count alone, prevents builds. Replace older workers with a fresh cloud-init instance when deploying the new wrapper and worker.

On the default worker, two CPU-bound builds can each use seven vCPUs. Four equally busy builds can each use about 3.75 vCPUs. When a build blocks or finishes, the others can use the available CPU time up to their individual limits. Each slot keeps its own hard memory limit throughout the build.

## Rust compilation cache

Each Cargo build, check or test starts a [private sccache server](../worker/sccache.sh) inside its job scope. It listens on a job-specific Unix socket and stops when Cargo exits. Concurrent builds share S3 objects while each job retains its own cancellation and CPU and memory limits. The launcher uses the instance role and the deployment bucket. If the server fails to start, the worker runs Cargo without the wrapper.

Eligible non-incremental compilations use `cache/sccache/<scope>/`. The scope fingerprints the host packages, linker, compiler tools and sccache binary. The existing 30-day lifecycle covers this prefix. These objects are written directly, outside the snapshot budget. Cache reads, writes and storage incur S3 charges. Incremental state and linked executables remain per-workspace on NVMe. Clippy and clean run without sccache.

## S3 snapshots

The [cache helper](../cache/src/main.blood) uploads a compressed archive and publishes its SHA-256 digest in a manifest only after the transfer completes. A systemd timer checks every ten minutes for dirty caches during a quiet interval. The final drain retries pending work. The worker verifies the archive digest, validates member types and names, and extracts into a private staging directory before renaming it into place. It tries the previous generation on a damaged snapshot, then starts cold if necessary. The hash checks detect corruption. Only trusted writers should be able to publish cache data.

The snapshot includes public crates.io `.crate` downloads and sparse index metadata alongside Blood caches. It excludes extracted crate trees, Cargo credentials, private registries, Git mirrors, toolchains, and workspace targets. Git dependencies can be reused during the worker lifetime. Cargo can still contact crates.io to refresh the index or fetch missing entries.

The S3 prefix includes the platform, AMI, installed packages, clang and linker, toolchain bundle and cache helper fingerprint. A snapshot selects up to 4 GiB and 65,536 files, keeping complete packages and excluding entries older than 30 days. A failed restore cannot displace an existing snapshot. Up to two published generations per prefix are referenced. Lifecycle rules expire caches after 30 days and abort incomplete uploads after one day. Project mirrors, workspace databases, bare Git mirrors, private keys, job logs and final executables are outside the cache selection. Cached packages contain dependency source, and compiled objects can embed application data. Treat the bucket as sensitive.

## Operating limits

The worker and client share a live SSH session. A disconnection can leave a build running and there is no automatic artifact recovery. Remote absolute paths may appear in diagnostics. There is no persistence for local NVMe data after termination beyond the caches described above. S3, ECR, logs and controller activity can incur charges even with no running EC2 worker. See [operations and cleanup](../infra/README.md#operation-and-cleanup) before destroying the stack.
