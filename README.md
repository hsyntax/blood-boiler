# blood-boiler

Run `blood` as usual. **blood-boiler** starts an ephemeral EC2 worker on demand in your AWS account. It builds on local NVMe, returns the results, and saves reusable build caches to S3. After ten idle minutes by default, Lambda terminates the worker. The next worker restores the caches from S3.

![The blood-boiler shim requests an EC2 worker from Lambda. Changed files and results travel directly over Tailscale. The worker builds on NVMe and saves caches to S3. Local-only commands use the installed compiler.](docs/architecture.png)

## Requirements

- **Bring your own AWS account.** You pay for the resources in your account. The deployer needs permission to provision the [infrastructure](infra/README.md#prerequisites), enable outbound identity federation and launch a supported NVMe instance. The default worker needs 32 on-demand Standard vCPUs in your chosen region.
- **Bring your own Tailscale tailnet.** An administrator sets up the `tag:blood-boiler` policy and credentials for Terraform to manage the worker identity. Each client must be signed in and allowed to use Tailscale SSH as `builder`. Workers join with an ephemeral identity and leave when terminated.
- **For deployment**, use Linux x86-64, Terraform 1.10+, AWS CLI v2, jq, Docker with Buildx and the [build tools](#try-it-locally) below. See the [deployment guide](infra/README.md) for permissions and setup.
- **For everyday builds**, install the [shim](wrapper/README.md#install-or-update) alongside the matching Blood compiler, Git, rsync 3.1+, and AWS CLI v2. Your AWS profile needs permission to invoke the controller. Keep your source in a Git working tree.

**Trust boundary.** This is for one person or a team whose members can run code on one another's machines. Tailscale SSH users share a Unix account, writable compiler caches and the worker IAM role. A remote build can return code that runs locally. Only connect trusted clients and build trusted code. Do not use this for public CI or unreviewed pull requests.

## Try it locally

Use Linux x86-64, Blood 0.0.19 with the sealed standard library, Clang 16+, GNU tar, zstd, GNU coreutils, Git, and rsync 3.1+. Building the controller also requires libcurl headers and libraries (`libcurl4-openssl-dev` on Ubuntu 24.04). Keep the original Blood compiler installed. The [offline integration test](wrapper/README.md#offline-integration-test) exercises transfer, compilation, download and local execution with a loopback transport. It does not require a cloud account.

Each component is a standalone Blood workspace. From the checkout root, run the tests with the real compiler. The controller uses Blood's `verify` package as a test-only dependency. Its [lease model](controller/src/model_tests.blood) explores the production transition function across a finite set of clock values, delayed events, failed launches and interrupted termination. The model assumes serialized decisions. Real AWS and Tailscale calls still need a deployment test.

```sh
export BLOOD_REMOTE=never
(cd controller && blood pkg fetch)
for component in controller worker cache wrapper; do
  (cd "$component" && blood test src/ && blood check src/ && blood lint src/) || exit 1
done
```

## Build and deploy

Build on Linux x86-64 with glibc 2.39 or earlier, such as Ubuntu 24.04. The packaging command uses the installed compiler and its adjacent `std-store`. If your installation separates these, set `BLOOD_REAL` to the original compiler executable and `BLOOD_STD_STORE` to the corresponding sealed store directory. Use the same compiler on clients and workers.

```sh
export BLOOD_REAL="$HOME/.blood/bin/blood"
(cd controller && "$BLOOD_REAL" pkg fetch)
(cd packaging && BLOOD_REMOTE=never "$BLOOD_REAL" run packaging.main)
```

This produces `dist/blood` (the client), `dist/worker`, `dist/cache`, `dist/toolchain.tar.zst` and `controller/bootstrap`. Build the client separately on other supported client platforms as described in the [wrapper guide](wrapper/README.md).

The default worker compiler is pinned at deployment. Terraform uploads the compiler and sealed store bundle under its SHA-256 key. Each worker checks the archive digest before extracting it under `/opt/blood`. To update that compiler, rerun packaging and apply Terraform between worker generations. A different toolchain digest selects a separate S3 cache. [Building Blood itself](wrapper/README.md#build-blood-from-source) uses the client's current Linux x86-64 seed and the checkout's standard library.

Follow the [Terraform deployment instructions](infra/README.md) to configure IAM outbound federation and the tailnet, push the controller image and deploy the stack. Terraform creates the launch template. The controller launches the EC2 worker only on demand. A [separate versioned S3 bucket](infra/README.md#terraform-state) holds Terraform state and its lock so another authorized machine can manage the same deployment. Keep the controller image digest and any custom variables for updates.

Once the client role can invoke the Lambda function and your Tailscale device can SSH to the worker as `builder`, try a single shell session. The first remote command incurs AWS charges.

```sh
export BLOOD_CONTROLLER="$(terraform -chdir=infra output -raw controller_name)"
export AWS_REGION=us-west-2  # Set this to your deployment region.
export PATH="$PWD/dist:$PATH"
export BLOOD_REMOTE=always
cd /path/to/your/blood/project
blood check
blood test
blood build --dev myapp.main -o /tmp/myapp
```

Use `BLOOD_REMOTE=auto` for local fallback on acquisition failure. Set `BLOOD_REMOTE=never` for local-only work. Unrecognized commands and flags, source edits, and builds without explicit output stay local in all modes. The [client guide](wrapper/README.md) details supported invocations and file selection. The wrapper never automatically replays a submitted job on the client.

## Lifecycle

1. **Acquire.** The client invokes Lambda with an acquire request. The [controller](controller/src/lifecycle.blood) serializes transitions and records the selected subnet and EC2 client token in DynamoDB before launching. A definite capacity rejection lets the same invocation immediately try the next availability zone. A lost response triggers lookup by client token. Concurrent callers poll for the same worker.
2. **Boot.** [Cloud-init](infra/cloud-init.tftpl) mounts the single instance-store NVMe disk at `/srv/blood`, installs the checksum-pinned deployment artifacts, joins Tailscale with the EC2 role, and starts the [worker](worker/src/service.blood). The worker attempts cache restoration before reporting its Tailscale IPv4 address. There is no inbound public SSH rule.
3. **Sync.** Git selects tracked and non-ignored untracked files, including local edits. The client turns that list into rsync include rules and sends changes directly from the checkout over Tailscale SSH. Rsync deletes stale remote files. Review the inputs for secrets. Exclusions do not provide secret detection. Source and compiler output bypass Lambda.
4. **Execute.** A lease spans upload, execution and fetch. Different worktrees can use different slots concurrently. The worker streams the compiler's output, and the client downloads successful executable builds. Qualified `blood run` entries on Linux x86-64 build remotely and run on the client.
5. **Drain.** The worker reports every 30 seconds. After a failed heartbeat, the first retry waits 500–999 ms. Subsequent delays double with random jitter up to 30 seconds. After 10 idle minutes, it closes admission, saves dirty caches and reports completion. Lambda terminates the instance, deleting its root volume. The shutdown service logs out of Tailscale. Ephemeral registration also handles an abrupt loss of the host.

The controller calls DynamoDB and EC2 directly over HTTPS. Its [libcurl binding](controller/transport.c) signs requests with the Lambda role's temporary credentials and reuses connections. The runtime also uses libcurl for Lambda events and replies. The client and worker still use AWS CLI v2 for Lambda invocation and the worker uses it for S3 transfers.

The [scheduled watchdog](infra/controller.tf) runs every minute. Defaults allow 15 minutes to bootstrap. After 90 seconds without a heartbeat, the controller withholds the worker from clients. Five minutes of silence triggers termination, with a 75-second grace period on recovery from a controller outage. The watchdog checks for orphaned workers with the project, role and launch template tags. It allows three minutes for new instances and enforces the hard age limit even if it cannot read the lease. Watchdog failures trigger a CloudWatch alarm. The alarm has no notification destination by default.

Ten minutes before the maximum lifetime, the worker stops admitting jobs and waits for active jobs to finish before checkpointing. A stalled drain gets up to ten minutes. **The six-hour hard lifetime can interrupt running builds or a snapshot.** Cloud-init arms a separate systemd poweroff timer at boot for `max_seconds + 120`. Guest shutdown terminates the instance. Monitor costs and verify termination after deployment.

## Concurrency and storage

| Path on the NVMe mount | Lifetime and ownership |
| --- | --- |
| `workspaces/<id>/src` | Incremental mirror for one client, user and project path |
| `workspaces/<id>/store` | Private Blood database for that mirror |
| `jobs/<id>/` | Request, temporary files and requested output, cleaned on release |
| `cache/objects` | Shared Blood objects and compiler receipts |
| `cache/packages` | Shared sealed packages and provenance |

Deploy the worker and wrapper together. The wrapper renews its reservation every 20 seconds directly over Tailscale. After 90 seconds without renewal the worker can stop the named systemd scope and reclaim the workspace on the next heartbeat or reservation. Interrupting a job requests cancellation immediately. One worktree runs one command at a time. The default `c8id.8xlarge` has four concurrent slots. The larger `c8id.16xlarge` has eight. Each uses seven Blood workers with a systemd scope limited to seven CPUs worth of time, 14 GiB of memory and six hours. Competing jobs wait for a free slot.

The [cache helper](cache/src/main.blood) uploads a compressed archive and publishes its SHA-256 digest in a manifest only after the transfer completes. A systemd timer checks every ten minutes for dirty caches during a quiet interval. The final drain retries pending work. The worker verifies the archive digest, validates member types and names, and extracts into a private staging directory before renaming it into place. It tries the previous generation on a damaged snapshot, then starts cold if necessary. The hash checks detect corruption. Only trusted writers should be able to publish cache data.

The S3 prefix includes the platform, AMI, installed packages, clang and linker, toolchain bundle and cache helper fingerprint. A snapshot selects up to 4 GiB and 65,536 files, keeping complete packages and excluding entries older than 30 days. A failed restore cannot displace an existing snapshot. Up to two published generations per prefix are referenced. Lifecycle rules expire caches after 30 days and abort incomplete uploads after one day. Project mirrors, workspace databases, bare Git mirrors, private keys, job logs and final executables are outside the cache selection. Cached packages contain dependency source, and compiled objects can embed application data. Treat the bucket as sensitive.

**Operating limits.** The worker and client share a live SSH session. A disconnection can leave a build running and there is no automatic artifact recovery. Remote absolute paths may appear in diagnostics. There is no persistence for local NVMe data after termination beyond the caches described above. S3, ECR, logs and controller activity can incur charges even with no running EC2 worker. See [operations and cleanup](infra/README.md#operation-and-cleanup) before destroying the stack.
