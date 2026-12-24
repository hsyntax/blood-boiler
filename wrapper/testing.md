# Test the Blood client

Use the [local build tools](../packaging/README.md#requirements) and run these checks from the repository root.
The fixtures override the worker executable with `BLOOD_WORKER` and the storage root with `BLOOD_BOILER_ROOT`.

## Cargo loopback test

Run `./wrapper/test-cargo.sh` from the repository root on Linux x86-64 with a stable, numbered Rust toolchain and Clippy installed via rustup. The script needs `flock` and a readable `/proc/locks`. It builds both ends and tests a temporary dependency-free workspace using the local rustup proxies. It covers workspace and package selection, features, filtered tests, Clippy, remote clean, custom profiles, multiple executables, local program arguments, and incremental rebuilds with old timestamps. It also checks the rustup lock during a failed installation, blocks a build behind a checkpoint lock, and verifies that a remote exit code of 75 reaches the caller. No AWS credentials or deployed worker are required.

## Rust cache benchmark

After [packaging](../packaging/README.md#build-and-deploy), run `./wrapper/benchmark-cargo.sh` on Linux with the build tools, rustup, Python 3, curl, AWS CLI v2, `moto_server` (from `moto[server]`) and sccache 0.23.0 on PATH. The script starts a temporary loopback S3 emulator, uses dummy credentials, and downloads a public regex dependency from crates.io. It creates no cloud resources.

The script times a cold release build, a no-change build on the same worker and a build after deleting the worker and restoring its snapshot. It checks for restored crate archives, executes the binary and requires a Rust compiler cache hit after restoration. The times include client sync and artifact transfer. The cache helper reports save and restore times separately. These measurements exclude EC2 startup and real S3 network latency.

## Offline integration test

Start in the repository root. The loopback fixture acts as both the AWS CLI and
the Tailscale SSH transport for this test only. It runs the real worker, rsync
and Blood compiler locally. No credentials or cloud resources are required.

Run [`./wrapper/test-blood.sh`](test-blood.sh). Set `BLOOD_REAL` if your original compiler is outside `~/.blood/bin`.

For the optional self-hosting test, run `./wrapper/test-blood.sh /absolute/path/to/blood`. The script archives the committed revision from that local Git checkout, builds the compiler through loopback and compares the remote seed with the local compiler. Allow time for a full compiler build.

## Locked Blood dependencies

Run `./wrapper/test-packages.sh` from the repository root. It creates a temporary Git dependency,
locks it locally and invokes the real worker from a workspace member. It checks a cold offline
failure, a successful build, a warm offline check with the dependency repository removed,
unchanged lockfiles, and rejection of a malformed lockfile. It needs no AWS or network access.

Run `(cd worker && "$HOME/.blood/bin/blood" test src/packages_tests.blood)` for the
[fetch model](../worker/src/packages_tests.blood). It compares the actual worker command
against 24 combinations of lockfile presence, client and worker offline settings, and
fetch success, failure or cancellation. The cancellation case sets the marker before the
fetch exits. The systemd check below covers stopping a running job.

## Linux concurrency and cancellation check

Run [`./worker/test-slots.sh`](../worker/test-slots.sh) from the repository root with a working systemd user manager and a built `dist/worker`. Set `BLOOD_WORKER` to test another worker binary by absolute path.

The script fills four slots with stand-ins for Blood and Cargo and checks the slice, per-job limits and compiler job counts. The Cargo stand-in dies with a child still running. The script queues a fifth job and kills the first Blood launcher. Both surviving scopes must keep their slots locked until cleanup. Cancelling the first job must admit the queued job, and releasing the failed Cargo job must stop its surviving child. The script uses temporary files and local systemd scopes.
