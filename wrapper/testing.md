# Test the Blood, Cargo and Go clients

Run from the repository root with the [build tools](../packaging/README.md#requirements). Set `BLOOD_REAL` if your compiler is outside `~/.blood/bin`.

Loopback tests build the clients and worker locally, run rsync over [simulated Tailscale](loopback/main.blood) and check compiler job counts under `BOILER_CPUS`. No AWS account required.

Before the first loopback test and whenever the root lockfile changes, fetch the workspace dependencies. Do this while online if the package cache is empty.

```sh
"${BLOOD_REAL:-$HOME/.blood/bin/blood}" pkg fetch
```

## Go loopback test

[`./wrapper/test-go.sh`](test-go.sh) requires Linux x86-64, a stable Go 1.22 or newer with CGO enabled, a C compiler, Python 3, jq, flock and taskset. Set `GO_REAL` to the absolute path of the Go executable if a shim comes first on `PATH`.

The test links the installed SDK into a temporary worker and uses modules with no external dependencies. It checks toolchain mismatch before upload, CPU limits, race detection, tests, vet, builds, executable downloads after edits, private settings, workspace boundaries, ignored vendor trees, concurrent clients and cancellation. A transport trace checks that unchanged tests use two SSH channels, one for reservation with fingerprint verification and one for execution with release. Looking for [saved files](README.md#test-artifacts) adds a third unless `BOILER_ARTIFACTS=never`, or `on-failure` when the tests pass. The test also checks same-size edits with preserved mtimes, repairs a deliberately altered mirror and retries a busy combined reservation without replaying the build. It also checks private socket cleanup on cancellation. On hosts with a private `/run/user/<uid>`, the test drops reservation and run replies to verify that only preflight can retry. A local Lambda fixture checks routing under CPU pressure. A mock download tests release checksums, installer locking, publication and a missing C compiler without contacting go.dev.

## OpenSSH cancellation test

[`./wrapper/test-ssh.sh`](test-ssh.sh) runs two Go shims against an unprivileged OpenSSH server connected over standard input and output. It verifies that both clients use one connection and that interrupting the first reservation leaves the second submitted job running. The test generates disposable keys, starts no network listener and removes its test files on exit.

Use Linux with `setsid`, OpenSSH client tools, `/usr/sbin/sshd` and a private `/run/user/<uid>` directory (mode `0700`). Set `GO_REAL` as for the Go loopback test.

## Go cache benchmark

Run `./wrapper/test-go.sh --benchmark` with GNU tar and zstd. It builds release binaries and compares the real Go tool with the shim over loopback. Each side uses an empty cache for the first run, repeats the same tests, then runs two checkouts together with `-count=1` to bypass test result caching. Each job gets a two-CPU Go concurrency limit.

The final timings cover packing the worker's Go build cache, restoring it from a local archive and rerunning the tests. Compare those times plus the expected archive transfer time with a cold build before deciding to persist that cache. These measurements exclude network latency, worker startup and SDK installation.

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

Discard the first build and collect at least three warm runs on the same worker. Record the medians of `Controller`, `Worker ready` and wall time separately. Readiness includes the controller call and source sync. With older clients, add the separate source sync time for a comparable total.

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
