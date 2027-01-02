# Worker lifecycle

1. **Acquire.** The [controller](../controller/src/lifecycle.blood) serializes Lambda requests. A `reuse` request refreshes a ready worker's idle timer or returns `unavailable` without changing the lease. Only `acquire` can launch a worker. The controller records the subnet and EC2 client token in DynamoDB before launch. A definite capacity rejection allows an immediate retry in another availability zone. A lost response triggers lookup by token. Concurrent clients poll for the same worker.
2. **Boot.** [Cloud-init](../infra/cloud-init.tftpl) mounts the single instance-store NVMe disk at `/srv/boiler`, creates the worker directory and bind-mounts the cache directories. It upgrades Ubuntu packages and installs the checksum-pinned toolchain. If Ubuntu requests a restart, cloud-init reboots once before joining Tailscale with the EC2 role. The [worker](../worker/src/service.blood) attempts cache restoration before reporting its Tailscale IPv4 address. There is no inbound public SSH rule.
3. **Sync.** The client uses Git to select files and rsync over Tailscale SSH to update the mirror and delete stale files. [Review the inputs](../wrapper/README.md#input-boundary) for secrets. Source and compiler output bypass Lambda.
4. **Execute.** For Blood projects with `package.lock` at the synced root, the selected compiler [fetches locked dependencies](../worker/src/packages.blood) into `cache/packages` within the build scope. The command runs from the mirrored working directory. The client streams output and downloads successful executable builds. Supported [`run` commands](../wrapper/README.md#operation) execute the downloaded program locally.
5. **Drain.** The worker reports every 30 seconds. On failure, retries start at 500–999 ms with exponential backoff and jitter up to 30 seconds. After five idle minutes by default, the worker closes admission, saves dirty caches and reports completion. Lambda terminates the instance, deleting its root volume. The shutdown service logs out of Tailscale. Ephemeral registration covers abrupt host loss.

The client and worker invoke Lambda through [blood-aws](https://github.com/hsyntax/blood-aws/tree/v0.4.0) and libcurl. The [worker service](../worker/src/service.blood) shares one client across heartbeats and drain reports. It gets temporary instance role credentials through IMDSv2 and refreshes them in memory. Each invocation has a 25-second timeout. The worker tries up to 12 times to confirm the final drain.

Before reporting an idle worker, the service creates `idle-pending` under the admission lock. A lost reply may mean the controller already committed a drain. The service releases the lock during backoff, but new reservations return status 75 even across a service restart. Only a ready reply for this worker clears the temporary marker. Retirement and drain markers still block admission.

The controller uses [libcurl](../controller/transport.c) for Lambda events and replies and reuses HTTPS connections for DynamoDB and EC2 requests signed with the Lambda role's temporary credentials. Worker bootstrap still uses AWS CLI v2 to fetch deployment artifacts from S3.

## Shutdown and recovery

The [watchdog](../infra/controller.tf) runs every minute. The controller allows 15 minutes for bootstrap, withholds the worker from clients after 90 seconds without a heartbeat and terminates it after five minutes of silence. Recovery from a controller outage allows 75 seconds of grace. The watchdog also checks for orphaned workers by project, role and launch template. It allows three minutes for new instances and enforces the hard age limit even if it cannot read the lease.

Ten minutes before the maximum lifetime, the worker closes admission and waits for active jobs to finish before checkpointing. A stalled drain gets up to ten minutes. **The hard lifetime limit (three hours by default, including provisioning and any reboot) can interrupt builds or a snapshot.** [Check the independent poweroff timer and CloudWatch alarm](../infra/README.md#operation-and-cleanup) and verify termination after deployment.

## Concurrency and storage

The encrypted 8 GiB root disk holds Ubuntu and installed tools, including the AWS CLI, Blood toolchain, worker, cache helper and sccache. The builder's home cache (`~/.cache`), root's cache, `/var/cache` and APT lists use separate directories on NVMe. Provisioning removes its private NVMe download directory on exit. Root-owned caches and installer files live outside the builder's writable workspace.

Builds get their own `TMPDIR`. Tools that hard-code `/tmp` or `/var/tmp` also write to NVMe. The Tailscale SSH service and its child processes share these two sticky directories across jobs. The host keeps its original temporary directories so running services can still reach their files and sockets. Other home directories such as `~/Downloads` still use the small root volume.

The worker uses `/srv/boiler/worker` directly on the NVMe filesystem. The directory is private to `builder`. The builder's `~/.cargo` and `~/.rustup` point into this workspace. Only the [selected snapshot contents](#s3-snapshots) and S3-backed sccache entries survive termination.

| Path under `/srv/boiler/worker` | Lifetime and ownership |
| --- | --- |
| `workspaces/<id>/src` | Incremental mirror for one client, user and project path |
| `workspaces/<id>/store` | Private Blood database for that mirror |
| `workspaces/<id>/target` | Cargo artifacts and incremental state, isolated from source deletion |
| `tmp/<workspace-hash>` | Fresh private Go scratch directory for each lease. The path stays stable so tests that read `TMPDIR` can reuse cached results. Release, cancellation and stale lease recovery remove it after the job stops. |
| `cargo/` and `rustup/` | Shared Cargo home, proxies and Rust toolchains |
| `go/toolchains/<version>/` | Verified Go SDK shared across jobs |
| `cache/go-build/` and `cache/go-mod/` | Go build and module caches on NVMe |
| `jobs/<id>/` | Request, temporary files, requested output and [test artifacts](../wrapper/README.md#test-artifacts), cleaned on release |
| `tmp/` | Worker service and checkpoint temporary files |
| `cache/registry` | Cargo registry, linked from `cargo/registry` |
| `cache/objects` | Shared Blood objects and compiler receipts |
| `cache/packages` | Shared sealed packages and provenance |

Each toolchain has separate workspace IDs even at the same path. The worker serializes first-use toolchain and Clippy installation. For Cargo, rsync stamps changed files on arrival so restored or backdated edits invalidate build fingerprints.

Deploy the worker and wrapper together. Each workspace permits one lease covering upload, execution and fetch. The wrapper renews it every 20 seconds over Tailscale. After 90 seconds without renewal the worker can stop the job's systemd scope and reclaim the workspace on a heartbeat or reservation. Interrupting a job requests cancellation immediately.

Different workspaces can build concurrently when slots are free. A slot stays occupied until its entire scope exits, even if the launcher dies and a surviving child closes all inherited descriptors.

## Build limits

Each command runs in a systemd scope for at most the remaining worker lifetime. A separate six-hour scope limit still applies on deployments with longer lifetimes. Blood, Cargo and Go default to seven parallel jobs and a seven-vCPU cap. [Per-run limits](../wrapper/README.md#per-run-cpu-and-job-limits) can lower either setting. The worker caps compiler parallelism at the requested CPU limit. All scopes share the `boiler.slice` CPU quota with equal weights. The Blood jobserver uses the shared CPU budget as its slot count.

| Instance type | Concurrent slots | Shared vCPU limit | Memory limit per slot |
| --- | ---: | ---: | ---: |
| `c8id.4xlarge` (default) | 4 | 15 | (Linux `MemTotal` − 2.5 GiB) ÷ 4, rounded down to MiB |
| `c8id.8xlarge` | 4 | 28 | 14 GiB |
| `c8id.16xlarge` | 8 | 56 | 14 GiB |

The default worker reserves 1.5 GiB for the host and 1 GiB for sccache. The worker rejects builds if the profile in `/srv/boiler/worker/use-systemd` is missing or inconsistent with the host's online CPUs, memory or `boiler.slice` quota. Replace older workers whose profile contains only the slot count.

On the default worker, two CPU-bound builds can each use seven vCPUs. Four equally busy builds can each use about 3.75 vCPUs. When a build blocks or finishes, the others can use spare CPU time up to their individual limits. Each slot keeps its own hard memory limit.

## Docker and Testcontainers

The default worker installs Ubuntu's `docker.io` package and runs `docker version` as `builder` before reporting ready. Remote tests can use the standard Unix socket at `/var/run/docker.sock`. The client does not forward its Docker socket or registry credentials. Docker and containerd store images, layers and volumes on NVMe under `/var/lib/docker` and `/var/lib/containerd`. They survive between jobs on the same worker and disappear at termination.

All jobs share one daemon. Let Testcontainers pick host ports and container names, and keep its cleanup enabled. For bind mounts, use paths in the synced workspace or the job's `TMPDIR`. Run containers that write there as the `builder` user, for example with `--user "$(id -u):$(id -g)"`. Boiler can't delete directories that another user owns. The failed cleanup keeps the workspace locked and can shut the worker down. The daemon sees the host's `/tmp` and `/var/tmp`, which differ from the SSH session's directories.

Docker starts containers outside the job's systemd scope. Set limits on resource-intensive containers separately. Cancellation stops the test process, so use a cleanup mechanism such as [Ryuk](https://golang.testcontainers.org/features/garbage_collector/) to remove abandoned containers. Avoid daemon-wide cleanup commands because other jobs may still be using Docker.

## Go toolchains and caches

During preflight the worker locks the requested version and checks for an installed Linux amd64 release. On first use it fetches the release index and archive from go.dev, verifies the archive against the published SHA-256 and installs by rename. It checks the exact Go version and, when CGO is enabled, the availability of a C compiler. The job runs with `GOTOOLCHAIN=local` and `GOENV=off`. The worker sets `GOWORK` to the mirrored workspace manifest or `off` for single-module builds.

All Go jobs share the worker's native build and module caches. Go artifacts, SDKs and caches disappear when the worker terminates. Go jobs do not mark the S3 snapshot dirty. The [benchmark](../wrapper/testing.md#go-cache-benchmark) measures the cost of packing and restoring a local build cache separately from running tests.

## Rust compilation cache

Cargo build, check and test share [one sccache server](../worker/sccache.sh) per worker. The server checks a 20 GiB cache on local NVMe before S3. A hit in S3 fills the local cache. The server writes new entries to disk and uploads them to S3 in the background. A shutdown can interrupt pending uploads, so the next worker may need to rebuild those crates. This helps when a workspace has a cold or cleaned `target/` directory. Cargo can skip compilation entirely if its own outputs are current.

The optional `blood-sccache.service` runs as `builder` with a one-vCPU quota and a 1 GiB memory limit. Clients connect over a private Unix socket with a 64 MiB message limit. Larger compressed entries can go uncached without a warning.

[Client-side mode](https://github.com/mozilla/sccache/blob/v0.23.0/docs/Architecture.md#client-side-mode-sccache_client_side) keeps rustc in each job's systemd scope, so cancelling a job leaves the service and other jobs running. With Cargo’s pipe-based jobserver, each sccache client can start its own pool of compiler threads. The job’s CPU and memory limits still apply, but large release builds may see more contention.

If the download fails or the socket is missing at launch, Cargo runs without sccache. A daemon crash during the initial connection handshake can fail a compile. Retry the build after systemd restarts the daemon. Clippy and clean bypass sccache. `BOILER_CACHE_STATS=1` reports totals since the service started, including concurrent jobs.

Eligible non-incremental compilations persist under `cache/sccache/<scope>/` in the deployment bucket using the instance role. The scope fingerprints installed packages, clang, the linker and sccache. These objects stay outside the snapshot budget and incur S3 request and storage charges. Incremental state and linked executables stay on NVMe.

## S3 snapshots

The [S3 client](../cache/src/bucket.blood) uses blood-aws for manifest reads and writes, snapshot transfers and deletion. It uploads large snapshots in parts and downloads byte ranges pinned to the same object. Only a `NoSuchKey` response means the manifest is absent. Other read errors stop publication so a temporary outage cannot erase the previous generation.

The [cache helper](../cache/src/main.blood) saves three independent snapshots. A dependency format version changes only when its on-disk layout becomes incompatible. Ubuntu upgrades and toolchain deployments can invalidate compiled objects while preserving both dependency snapshots.

| S3 prefix | Contents | Uncompressed limit | Local marker under `cache/` |
| --- | --- | ---: | --- |
| `cache/blood-packages/v1/` | Sealed Blood packages and provenance receipts | 1 GiB | `.restored-packages` |
| `cache/cargo-registry/v1/` | Public crates.io downloads and sparse index metadata | 1 GiB | `.restored-registry` |
| `cache/objects/<scope>/` | Blood objects and compiler receipts | 2 GiB | `.restored-objects` |

The object scope fingerprints the platform, AMI, installed packages, clang, linker, sccache (when installed), toolchain bundle and cache helper. Each snapshot selects up to 65,536 files, keeping packages whole and skipping entries older than seven days. S3 expires objects under `cache/` after seven days and aborts incomplete uploads after one day. The first deployment starts with empty prefixes. Old combined snapshots expire automatically.

A systemd timer checks for dirty caches every ten minutes while the worker is idle. The final drain retries pending work. Each prefix has its own `latest.json` manifest pointing to up to two generations of SHA-256-addressed, zstd-compressed tar archives. Before the first heartbeat, the helper verifies each digest and checks that every archive member is a regular file with an allowed path in that snapshot's directory. It falls back to the previous generation on failure. After attempting all three restores it installs the successful ones together. Logs report compressed bytes and elapsed time per snapshot.

Each marker identifies the last verified generation for its prefix. For an empty prefix the helper records the first confirmed upload before publishing the manifest. If the reply is lost, the next save can match that digest against the remote manifest. For later saves the helper keeps the old marker until publication succeeds, then replaces it atomically. A failed restore prevents overwriting that prefix's existing manifest. Other prefixes can still restore and publish independently.

Snapshots exclude extracted crates, Cargo credentials, private registries, Git mirrors, toolchains, project mirrors, workspace databases and targets, job logs and final executables. Locked Blood dependencies can reuse sealed sources and receipts across workers. Cargo may still contact crates.io for index updates or missing entries.

**Treat the bucket as sensitive.** Cached packages contain dependency source and compiled objects can embed application data. Digest checks detect corruption but cannot authenticate writers. Restrict publication to trusted writers.

## Operating limits

A lost SSH connection can leave a build running without automatic artifact recovery. Remote absolute paths may appear in diagnostics. Termination erases the NVMe disk. Only data saved to S3 survives. S3, ECR, logs and controller activity can incur charges even with no running EC2 worker. See [operations and cleanup](../infra/README.md#operation-and-cleanup) before destroying the stack.
