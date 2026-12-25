# Build blood-boiler

Run these commands from the repository root.

## Requirements

Use Linux x86-64, Blood 0.0.21 with the sealed standard library, Clang 16+, GNU tar, zstd, GNU coreutils, Git and rsync 3.1+. The controller and worker require libcurl headers and libraries (`libcurl4-openssl-dev` on Ubuntu 24.04).

## Try it locally

Run the four suites locally, including the [protocol models](../docs/verification.md). The [loopback tests](../wrapper/testing.md) also exercise file transfer and execution without a cloud account.

```sh
(
  export BOILER_REMOTE=never
  for component in controller worker cache wrapper; do
    (cd "$component" && blood pkg fetch && blood test src/ && blood check src/ && blood lint src/) || exit 1
  done
)
```

## Build and deploy

Build deployment artifacts with glibc 2.39 or earlier. Point `BLOOD_REAL` at the original compiler so packaging cannot bundle the shim. If the sealed `std-store` is outside the compiler directory, set `BLOOD_STD_STORE` to its path. Use the same compiler on clients and workers.

```sh
export BLOOD_REAL="${BLOOD_REAL:-$HOME/.blood/bin/blood}"
for component in controller worker cache wrapper; do
  (cd "$component" && "$BLOOD_REAL" pkg fetch) || exit 1
done
(cd packaging && "$BLOOD_REAL" run packaging.main)
```

[Deploy with Terraform](../infra/README.md#prerequisites) using `dist/worker`, `dist/cache`, `dist/toolchain.tar.zst` and the controller image built from `controller/bootstrap` with Docker Buildx. Install the [clients](../wrapper/README.md) from `dist/blood` and `dist/cargo`.

To update the pinned compiler, rerun packaging and apply Terraform between worker generations. A different toolchain digest selects a separate S3 cache. [Building Blood itself](../wrapper/README.md#build-blood-from-source) uses the client's seed and the checkout's standard library.

## Verify a deployment

Use a client with Lambda invoke permission and Tailscale SSH access as `builder`. The first remote command incurs AWS charges.

```sh
export BLOOD_CONTROLLER="$(terraform -chdir=infra output -raw controller_name)"
export AWS_REGION=us-west-2  # Set this to your deployment region.
unset BLOOD_BOILER_HOST
export PATH="$PWD/dist:$PATH"
cd /path/to/your/blood/project
BOILER_REMOTE=always blood check
BOILER_REMOTE=always blood test
BOILER_REMOTE=always blood build --dev myapp.main -o /tmp/myapp
```

Confirm that stderr shows `Worker ready`. [Client-specific settings](../wrapper/README.md#operation) can keep Blood commands local even in `always` mode.

For [Cargo](../wrapper/README.md#rust-and-cargo), run `BOILER_REMOTE=always cargo check --locked` and `BOILER_REMOTE=always BOILER_CACHE_STATS=1 cargo build --release --locked` in a trusted workspace with a lockfile.
