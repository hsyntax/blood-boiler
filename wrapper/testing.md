# Test the Blood and Cargo clients

Run from the repository root with the [build tools](../packaging/README.md#requirements). Set `BLOOD_REAL` if your compiler is outside `~/.blood/bin`.

Loopback tests build the clients and worker locally, run rsync over [simulated Tailscale](loopback/main.blood) and check compiler job counts under `BOILER_CPUS`. No AWS account required.

## Hosted SSH loopback

Run [`./wrapper/test-hosted.sh`](test-hosted.sh) on Linux with OpenSSH client and server, Python 3, jq and a stable Rust toolchain. It starts an unprivileged SSH server on localhost, generates temporary user and host certificates, and exercises the worker's forced command with real rsync traffic. A fixture supplies the gateway response and redirects the simulated worker IP to localhost. The test checks Blood and Cargo artifacts, one connection per build, refusal of mismatched host principals and CAs, and rejection of unauthorized commands and network modes.

## Cargo loopback test

[`./wrapper/test-cargo.sh`](test-cargo.sh) requires a numbered stable Rust toolchain and Clippy via rustup, `flock` and readable `/proc/locks`.

The test covers artifact downloads, rebuilds after backdated edits, rustup locking on failed installs, [checkpoint ordering](../docs/verification.md#the-checkpoint-race) and remote exit code 75 without local replay.

## Rust cache benchmark

After [packaging](../packaging/README.md#build-and-deploy), run [`./wrapper/benchmark-cargo.sh`](benchmark-cargo.sh) with rustup, Python 3, curl, AWS CLI v2, `moto_server` (from `moto[server]`) and sccache 0.23.0 on `PATH`. It emulates S3 with dummy credentials and downloads a public crate from crates.io.

Compare cold, unchanged and restored release builds. On a fresh worker, the benchmark requires restored crate archives, a compiler cache hit and a working binary.

Build times include sync and artifact transfer. The benchmark times snapshots separately and excludes EC2 startup and S3 latency.

## Offline integration test

[`./wrapper/test-blood.sh`](test-blood.sh) tests simulated Lambda acquisition, source selection, compilation, download and local execution.

For a full compiler build, run `./wrapper/test-blood.sh /absolute/path/to/blood`. It builds the checkout’s committed `HEAD` over loopback and compares the remote seed with the local compiler.

## Locked Blood dependencies

[`./wrapper/test-packages.sh`](test-packages.sh) uses a local Git dependency to check cold and warm offline fetches, lockfile preservation and malformed lockfile rejection.

`(cd worker && blood test src/packages_tests.blood)` covers [offline settings](../worker/src/packages_tests.blood) on both ends, lockfile presence, fetch failures and cancellation before fetch exits.

## Linux concurrency and cancellation check

[`./worker/test-slots.sh`](../worker/test-slots.sh) requires Python 3, a systemd user manager, cgroup v2 and `dist/worker` (or an absolute path in `BLOOD_WORKER`).

**Use a test account without active builds or a configured `boiler.slice`.** The script installs a temporary slice and reloads the user manager.

- The worker rejects unlimited parent slices and enforces the default 15-vCPU budget, per-job limits and compiler job counts.
- With all four slots occupied, children retain their slots after `SIGKILL` terminates the launcher or compiler, even with inherited descriptors closed.
- Cancellation admits the queued job. Release stops the surviving Cargo child.
