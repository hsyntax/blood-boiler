# Test the Blood and Cargo clients

Run these checks from the repository root with the [local build tools](../packaging/README.md#requirements). Set `BLOOD_REAL` if your original compiler is outside `~/.blood/bin`. The loopback tests build the clients and worker locally and use real rsync over a [simulated Tailscale connection](loopback/main.blood). They need no AWS credentials or deployed worker.

## Hosted SSH loopback

Run [`./wrapper/test-hosted.sh`](test-hosted.sh) on Linux with OpenSSH client and server, Python 3, jq and a stable Rust toolchain. It starts an unprivileged SSH server on localhost, generates temporary user and host certificates, and exercises the worker's forced command with real rsync traffic. A fixture supplies the gateway response and redirects the simulated worker IP to localhost. The test checks Blood and Cargo artifacts, one connection per build, refusal of mismatched host principals and CAs, and rejection of unauthorized commands and network modes.

## Cargo loopback test

Run [`./wrapper/test-cargo.sh`](test-cargo.sh) with a numbered stable Rust toolchain and Clippy installed via rustup, `flock` and a readable `/proc/locks`. The dependency-free workspace exercises Cargo commands, artifact downloads and incremental rebuilds with backdated edits. The test also checks rustup locking during a failed installation, [checkpoint ordering](../docs/verification.md#the-checkpoint-race) and propagation of remote exit code 75 without local replay.

## Rust cache benchmark

After [packaging](../packaging/README.md#build-and-deploy), run [`./wrapper/benchmark-cargo.sh`](benchmark-cargo.sh) with rustup, Python 3, curl, AWS CLI v2, `moto_server` (from `moto[server]`) and sccache 0.23.0 on PATH. It uses a temporary local S3 emulator with dummy credentials and downloads a public dependency from crates.io.

Compare the cold release build, an unchanged rebuild on the same worker and a build on a fresh worker after snapshot restoration. The benchmark requires restored crate archives, a working binary and a Rust compiler cache hit after restoration. Build times include sync and artifact transfer. Snapshot save and restore times are separate. EC2 startup and S3 network latency are excluded.

## Offline integration test

Run [`./wrapper/test-blood.sh`](test-blood.sh) to exercise Lambda acquisition through the loopback fixture, source selection, compilation, download and local execution. Both the Blood and Cargo tests check compiler job counts under `BOILER_CPUS`. The [systemd check](#linux-concurrency-and-cancellation-check) verifies the kernel quota.

For the optional self-hosting test, run `./wrapper/test-blood.sh /absolute/path/to/blood`. The script archives the committed revision from that local Git checkout, builds the compiler through loopback and compares the remote seed with the local compiler. Allow time for a full compiler build.

## Locked Blood dependencies

Run [`./wrapper/test-packages.sh`](test-packages.sh) to test cold and warm offline fetches, lockfile preservation and malformed lockfile rejection with a temporary local Git dependency. No network access is required.

Run `(cd worker && "${BLOOD_REAL:-$HOME/.blood/bin/blood}" test src/packages_tests.blood)` for the [fetch model](../worker/src/packages_tests.blood). It covers client and worker offline settings, lockfile presence and fetch outcomes. Cancellation here sets a marker before fetch exits. The systemd check covers stopping a running job.

## Linux concurrency and cancellation check

Run [`./worker/test-slots.sh`](../worker/test-slots.sh) with Python 3, a working systemd user manager, cgroup v2 and a built `dist/worker`. Set `BLOOD_WORKER` to test another worker binary by absolute path. Use a test account with no configured `boiler.slice` or active builds. The script temporarily installs a runtime slice and reloads the user manager.

The test checks rejection of an unlimited parent slice, the default 15-vCPU budget, per-job limits and compiler job counts. With all four slots occupied, surviving children must keep their slots after launcher or compiler death, even with inherited descriptors closed. Cancellation must admit the queued job and release must stop the surviving Cargo child.
