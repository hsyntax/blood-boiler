# Build blood-boiler

Run these commands from the repository root. To deploy, you also need Terraform 1.10+, AWS CLI v2, jq and Docker with Buildx.

## Requirements

Use Linux x86-64, Blood 0.0.21 with the sealed standard library, Clang 16+, GNU tar, zstd, GNU coreutils, Git, and rsync 3.1+. Building the controller also requires libcurl headers and libraries (`libcurl4-openssl-dev` on Ubuntu 24.04). Keep the original Blood compiler installed.

## Try it locally

The [offline integration test](../wrapper/testing.md#offline-integration-test) exercises transfer, compilation, download and local execution with a loopback transport. It does not require a cloud account.

Each component is a standalone Blood workspace. From the checkout root, run the tests with the real compiler. The controller uses Blood's `verify` package as a test-only dependency. Its [lease model](../controller/src/model_tests.blood) explores the production transition function across a finite set of clock values, delayed events, failed launches and interrupted termination. The model assumes serialized decisions. Real AWS and Tailscale calls still need a deployment test.

```sh
(
  export BLOOD_REMOTE=never
  (cd controller && blood pkg fetch) || exit 1
  for component in controller worker cache wrapper; do
    (cd "$component" && blood test src/ && blood check src/ && blood lint src/) || exit 1
  done
)
```

## Build and deploy

Build on Linux x86-64 with glibc 2.39 or earlier, such as Ubuntu 24.04. The packaging command uses the installed compiler and its adjacent `std-store`. If your installation separates these, set `BLOOD_REAL` to the original compiler executable and `BLOOD_STD_STORE` to the corresponding sealed store directory. Use the same compiler on clients and workers.

```sh
export BLOOD_REAL="$HOME/.blood/bin/blood"
(cd controller && "$BLOOD_REAL" pkg fetch)
(cd packaging && BLOOD_REMOTE=never "$BLOOD_REAL" run packaging.main)
```

This produces `dist/blood` and `dist/cargo` (the clients), `dist/worker`, `dist/cache`, `dist/toolchain.tar.zst` and `controller/bootstrap`. Build the Blood client separately on other supported client platforms as described in the [wrapper guide](../wrapper/README.md).

The default worker compiler is pinned at deployment. Terraform uploads the compiler and sealed store bundle under its SHA-256 key. Each worker checks the archive digest before extracting it under `/opt/blood`. To update that compiler, rerun packaging and apply Terraform between worker generations. A different toolchain digest selects a separate S3 cache. [Building Blood itself](../wrapper/README.md#build-blood-from-source) uses the client's current Linux x86-64 seed and the checkout's standard library.

Follow the [Terraform deployment instructions](../infra/README.md) to configure IAM outbound federation and the tailnet, push the controller image and deploy the stack. Terraform creates the launch template. The controller launches the EC2 worker only on demand. A [separate versioned S3 bucket](../infra/README.md#terraform-state) holds Terraform state and its lock so another authorized machine can manage the same deployment. Keep the controller image digest and any custom variables for updates.

## Verify a deployment

Once the client role can invoke the Lambda function and your Tailscale device can SSH to the worker as `builder`, try a single shell session. The first remote command incurs AWS charges.

```sh
export BLOOD_CONTROLLER="$(terraform -chdir=infra output -raw controller_name)"
export AWS_REGION=us-west-2  # Set this to your deployment region.
export PATH="$PWD/dist:$PATH"
cd /path/to/your/blood/project
BLOOD_REMOTE=always blood check
BLOOD_REMOTE=always blood test
BLOOD_REMOTE=always blood build --dev myapp.main -o /tmp/myapp
```

The examples require a worker so a local fallback cannot mask a deployment failure. Omit the prefix for the default `auto` mode. Set `BLOOD_REMOTE=never` for local-only work. Unrecognized commands and flags, source edits, and Blood builds without explicit output stay local in all modes. The [client guide](../wrapper/README.md) details supported invocations and file selection. The wrapper never automatically replays a submitted job on the client.

For Rust, install the [Cargo client](../wrapper/README.md#rust-and-cargo) and use a fresh worker after applying the launch template. In a trusted Cargo workspace with a lockfile, run `BOILER_REMOTE=always cargo check --locked` and `BOILER_REMOTE=always cargo build --release --locked`. The worker downloads checksum-pinned rustup and sccache at boot, then installs Rust toolchains and Clippy on demand. Use `BOILER_CACHE_STATS=1` to check the compiler cache.
