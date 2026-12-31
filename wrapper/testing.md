# Test the Blood and Cargo clients

Run from the repository root with the [build tools](../packaging/README.md#requirements). Set `BLOOD_REAL` if your compiler is outside `~/.blood/bin`.

Loopback tests build the clients and worker locally, run rsync over [simulated Tailscale](loopback/main.blood) and check compiler job counts under `BOILER_CPUS`. No AWS account required.

Before the first loopback test and whenever either lockfile changes, fetch the locked dependencies for both builds. Do this while online if the package cache is empty.

```sh
(cd worker && "${BLOOD_REAL:-$HOME/.blood/bin/blood}" pkg fetch) &&
  (cd wrapper && "${BLOOD_REAL:-$HOME/.blood/bin/blood}" pkg fetch)
```

## Cargo loopback test

[`./wrapper/test-cargo.sh`](test-cargo.sh) requires a numbered stable Rust toolchain (1.95 or newer) and Clippy via rustup, `flock`, readable `/proc/locks`, GNU `readelf` and GDB with permission to debug a child process.

The locked CPU fixture compares AVX2 with local Cargo across changes to the target CPU. The suite checks automatic symbol retrieval for packed, unpacked and inherited profiles, both explicit overrides, embedded symbols and builds without debug information. The offline debugging test hides the worker directory and checks a breakpoint, backtrace, stepping and a local variable before and after an edit. It also simulates a failed download and a stale symbol bundle.

The test covers binary downloads to default and custom target directories, CLI and environment precedence, local cleanup, source exclusions, preflight fallback, rebuilds after backdated edits, rustup locking on failed installs, [checkpoint ordering](../docs/verification.md#the-checkpoint-race) and remote exit code 75 without local replay.

## Rust cache benchmark

After [packaging](../packaging/README.md#build-and-deploy), run [`./wrapper/benchmark-cargo.sh`](benchmark-cargo.sh) with rustup, Python 3, curl, `moto_server` (from `moto[server]`) and sccache 0.23.0 on `PATH`. It emulates S3 with dummy credentials and downloads a public crate from crates.io.

Compare cold and unchanged release builds, then rebuild after removing the worker’s `target/` directory. The benchmark requires local cache hits with no new S3 compiler cache reads. It then starts a fresh worker and checks for restored crate archives, a compiler cache hit and a working binary.

For a separate isolation test, run [`./worker/test-sccache.sh`](../worker/test-sccache.sh) on Ubuntu 24.04 with a systemd user manager, rustup and sccache 0.23.0. It blocks a real rustc process, checks its job scope, compiles a second crate and cancels the first job. The second crate embeds 12 MiB of random data so a cache hit verifies that large entries survive the socket transfer. The test also checks uncached compilation after the daemon dies.

Build times include sync and artifact transfer. The benchmark times snapshots separately and excludes EC2 startup and S3 latency.

## Offline integration test

[`./wrapper/test-blood.sh`](test-blood.sh) requires Python 3 and `taskset`. It checks signed Lambda requests against a loopback server with synthetic credentials, exercises ready and absent workers, pins the client to one CPU to force acquisition and tests fallback on a function error. It observes a reservation shrinking for an idle compiler, kills the wrapper while the compiler is still alive, checks that a second client sees the reservation, and verifies release on compiler exit. It forces a shared memory cooldown, starts four clients together on at most five CPUs, checks that at least two of the four two-CPU requests spill over, and exercises direct-host source selection, compilation, download and local execution. [CPU tests](src/capacity_tests.blood) use synthetic Linux counters to check the two-core threshold independently of host load.

For a full compiler build, run `./wrapper/test-blood.sh /absolute/path/to/blood`. It builds the checkout’s committed `HEAD` over loopback and compares the remote seed with the local compiler.

## Warm worker benchmark

Run this from the [blood-aws checkout](https://github.com/hsyntax/blood-aws/tree/1365f988eebf5552b10f984aac2e914139ac5bb6) with the release shim on `PATH`, a configured controller and `BLOOD_BOILER_HOST` unset. This uses real AWS resources and replaces `target/mock`.

```sh
time env BOILER_REMOTE=always BLOOD_BOILER_TIMING=1 blood build mockdemo.main -o target/mock
```

Discard the first build and collect at least three warm runs on the same worker. Record the medians of `Controller`, `Worker ready` and wall time separately. Readiness includes the controller call.

On the Linux x86-64 client from [#13](https://github.com/hsyntax/blood-boiler/issues/13), using Blood 0.0.23 and a worker in `us-west-2`, the release shim produced these medians.

| Credential source | Warm runs | Controller | Worker ready | End to end |
| --- | ---: | ---: | ---: | ---: |
| Default SSO profile | 6 | 973 ms | 1,455 ms | 3,395 ms |
| Temporary environment credentials | 3 | 142 ms | 623 ms | 2,437 ms |

The SSO runs used two groups of three builds. Each shim process exchanges the cached SSO login for role credentials. The control resolved temporary credentials once before timing. Only the control met the one-second readiness goal. The previous CLI path took 2,750 ms to reach readiness.

## Locked Blood dependencies

[`./wrapper/test-packages.sh`](test-packages.sh) uses a local Git dependency to check cold and warm offline fetches, lockfile preservation and malformed lockfile rejection.

`(cd worker && blood test src/packages_tests.blood)` covers [offline settings](../worker/src/packages_tests.blood) on both ends, lockfile presence, fetch failures and cancellation before fetch exits.

## Linux concurrency and cancellation check

[`./worker/test-slots.sh`](../worker/test-slots.sh) requires Python 3, a systemd user manager, cgroup v2 and `dist/worker` (or an absolute path in `BLOOD_WORKER`).

**Use a test account without active builds or a configured `boiler.slice`.** The script installs a temporary slice and reloads the user manager.

- The worker rejects unlimited parent slices and enforces the default 15-vCPU budget, per-job limits and compiler job counts.
- With all four slots occupied, children retain their slots after `SIGKILL` terminates the launcher or compiler, even with inherited descriptors closed.
- Cancellation admits the queued job. Release stops the surviving Cargo child.
