# Build blood-boiler

Run from the repository root.

## Requirements

- Linux x86-64, Blood 0.0.30 with the sealed standard library, Clang 16+
- GNU tar, zstd, GNU coreutils, Git, rsync 3.1+
- libcurl headers and libraries with AWS SigV4 support for the controller, worker, cache helper and clients (`libcurl4-openssl-dev` on Ubuntu 24.04)
- curl, xz-utils, build-essential, pkg-config and libssl-dev to build the pinned worker copy of libcurl

[build-curl.sh](build-curl.sh) verifies and builds libcurl 8.21.0 once during packaging. Worker builds link that archive and use the host OpenSSL libraries and trust store. Repackage and redeploy to update libcurl. The toolchain digest also partitions the build cache.

## Run the tests

Without a remote target, `auto` runs locally.

```sh
(
  for component in controller worker cache wrapper protocol; do
    (cd "$component" && blood pkg fetch && blood test src/ && blood check src/ && blood lint src/) || exit 1
  done
)
```

[Protocol models](../docs/verification.md) · [Loopback tests without AWS](../wrapper/testing.md)

## Build and deploy

Use glibc 2.39 or earlier and matching client and worker compilers. Point `BLOOD_REAL` at the original compiler to avoid packaging the shim. If `std-store` sits outside the compiler directory, set `BLOOD_STD_STORE` to its path.

```sh
export BLOOD_REAL="${BLOOD_REAL:-$HOME/.blood/bin/blood}"
for component in controller worker cache wrapper; do
  (cd "$component" && "$BLOOD_REAL" pkg fetch) || exit 1
done
(cd packaging && "$BLOOD_REAL" run packaging.main)
```

- [Deploy with Terraform](../infra/README.md#prerequisites) using `dist/worker`, `dist/cache`, `dist/toolchain.tar.zst` and the [controller image](../infra/README.md#provision) built from `controller/bootstrap` with Docker Buildx.
- [Install the clients](../wrapper/README.md) from `dist/blood`, `dist/cargo` and `dist/go`.

For compiler upgrades, repackage and apply Terraform between worker generations. Each toolchain digest gets a separate S3 cache. [Building Blood](../wrapper/README.md#build-blood-from-source) uses the client’s seed and the checkout’s standard library.

## Verify a deployment

Use a client with Lambda invoke permission and Tailscale SSH access as `builder`. Remote commands incur AWS charges.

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

Look for `Worker ready` on stderr. [Client-specific settings](../wrapper/README.md#operation) can keep Blood commands local even in `always` mode.

Run [Cargo](../wrapper/README.md#rust-and-cargo) in a trusted workspace with a lockfile.

```sh
BOILER_REMOTE=always cargo check --locked
BOILER_REMOTE=always BOILER_CACHE_STATS=1 cargo build --release --locked
```
