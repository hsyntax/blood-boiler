#!/bin/sh
# End-to-end test using the real compiler, rustup and rsync, without AWS.
set -eu
cd "$(dirname "$0")/.."
sandbox=$(mktemp -d /tmp/boiler-cargo.XXXXXXXX)
trap 'rm -rf -- "$sandbox"' EXIT
export BLOOD_REAL="${BLOOD_REAL:-$HOME/.blood/bin/blood}"
export CARGO_REAL="${CARGO_REAL:-$HOME/.cargo/bin/cargo}"
export BLOOD_WORKER="$sandbox/worker" BLOOD_BOILER_ROOT="$sandbox/server"
export BOILER_REMOTE=always BLOOD_BOILER_HOST=loopback
mkdir -p "$sandbox/bin" "$sandbox/server/cargo/bin" "$sandbox/client/app/src/bin"
(cd worker && "$BLOOD_REAL" build --dev worker.main -o "$BLOOD_WORKER")
(cd wrapper && "$BLOOD_REAL" build --dev wrapper.main -o "$sandbox/bin/cargo")
(cd wrapper/loopback && "$BLOOD_REAL" build --dev loopback.main -o "$sandbox/bin/tailscale")
for proxy in cargo rustup rustc rustdoc cargo-clippy clippy-driver; do
    ln -s "$(dirname "$CARGO_REAL")/$proxy" "$sandbox/server/cargo/bin/$proxy"
done
export PATH="$sandbox/bin:$PATH"
cd "$sandbox/client"
git init -q
printf '[workspace]\nmembers = ["app"]\nresolver = "2"\n[profile.quick]\ninherits = "dev"\n' > Cargo.toml
cat > app/Cargo.toml <<'EOF'
[package]
name = "probe"
version = "0.1.0"
edition = "2021"
default-run = "probe"

[features]
extra = []
EOF
cat > app/src/main.rs <<'EOF'
fn main() {
    if std::env::args().nth(1).as_deref() == Some("config") {
        println!("{:?} {:?}", option_env!("PROBE_MODE"), std::env::var("PROBE_MODE").ok());
        return;
    }
    println!("first {} {}", std::env::args().nth(1).unwrap(), std::env::current_dir().unwrap().display());
}
#[test]
fn on_worker() { assert!(env!("CARGO_MANIFEST_DIR").contains("/server/workspaces/")); }
#[test]
fn job_limit() { assert_eq!(std::env::var("CARGO_BUILD_JOBS").unwrap(), "3"); }
#[test]
fn workspace_config() {
    assert_eq!(env!("PROBE_FLAGS"), "-DVALUE=alpha -DOTHER=42");
    assert_eq!(std::env::var("PROBE_MODE").unwrap(), "enabled");
    assert!(!std::path::Path::new("../.cargo/config.toml").exists());
}
EOF
echo 'fn main() { println!("{}", cfg!(feature = "extra")); }' > app/src/bin/other.rs
mkdir -p .cargo target
touch .cargo/credentials.toml target/private
cargo --version
"$CARGO_REAL" generate-lockfile --offline
# A failed second probe must not leave a usable toolchain marker. Check the
# actual rustup lock throughout the probe/install/recheck sequence.
mv "$sandbox/server/cargo/bin/rustup" "$sandbox/server/cargo/bin/real"
cat > "$sandbox/server/cargo/bin/rustup" <<'EOF'
#!/bin/sh
set -eu
if flock -n "$BLOOD_BOILER_ROOT/rustup.lock" true; then exit 99; fi
echo "$1" >> "$BLOOD_BOILER_ROOT/probes"
case "$1" in
    run) exit 1 ;;
    toolchain) exit 0 ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$sandbox/server/cargo/bin/rustup"
"$BLOOD_WORKER" reserve probe setup cargo
code=0
"$BLOOD_WORKER" rust probe setup 1.95.0 || code=$?
test "$code" = 1
test "$(cat "$sandbox/server/probes")" = "$(printf 'run\ntoolchain\nrun')"
test ! -e "$sandbox/server/jobs/setup/rust"
"$BLOOD_WORKER" release probe setup
rm -rf -- "$sandbox/server/workspaces/probe"

# A different compiler must fail before upload, or fall back locally in auto.
printf '%s\n' '#!/bin/sh' 'echo mismatch' > "$sandbox/server/cargo/bin/rustup"
if cargo check --locked; then exit 1; fi
if BOILER_REMOTE=auto cargo clean; then exit 1; fi
test -f target/private
BOILER_REMOTE=auto cargo check --locked
# Preflight fallback must pass the original flags and environment to Cargo.
CARGO_TARGET_DIR="$sandbox/env" BOILER_REMOTE=auto cargo build --target-dir "$sandbox/cli" --locked
test -d "$sandbox/cli/debug/deps"
test ! -e "$sandbox/env"
CARGO_TARGET_DIR="$sandbox/env" BOILER_REMOTE=auto cargo build --locked
test -d "$sandbox/env/debug/deps"
test -z "$(find "$sandbox/server/workspaces" -name Cargo.toml)"
rm "$sandbox/server/cargo/bin/rustup"
mv "$sandbox/server/cargo/bin/real" "$sandbox/server/cargo/bin/rustup"
# Only tracked, supported configuration may leave the client.
printf '[env]\nPRIVATE_SETTING = "local"\n' > .cargo/config.toml
if cargo check --locked; then exit 1; fi
BOILER_REMOTE=auto cargo check --locked
cat > .cargo/config.toml <<'EOF'
[env]
PROBE_FLAGS = "-DVALUE=alpha -DOTHER=42"
PROBE_MODE = "enabled"
[profile.dev]
debug = "line-tables-only"
EOF
echo .cargo/config.toml > .gitignore
if cargo check --locked; then exit 1; fi
rm .gitignore
git add .cargo/config.toml
if PROBE_MODE=override cargo check --locked; then exit 1; fi
mv .cargo/config.toml "$sandbox/original"
ln -s "$sandbox/original" .cargo/config.toml
if cargo check --locked; then exit 1; fi
rm .cargo/config.toml
printf '[env]\nPROBE_TOKEN = "private-value"\n' > .cargo/config.toml
if cargo check --locked 2>"$sandbox/refusal"; then exit 1; fi
grep -q 'unsupported workspace' "$sandbox/refusal"
if grep -q 'private-value' "$sandbox/refusal"; then exit 1; fi
if BOILER_REMOTE=auto cargo clean; then exit 1; fi
test -f target/private
mv "$sandbox/original" .cargo/config.toml
mkdir -p app/.cargo
touch app/.cargo/config.toml
if (cd app && cargo check --locked); then exit 1; fi
rm app/.cargo/config.toml
echo Cargo.lock > .gitignore
if cargo check --locked; then exit 1; fi
rm .gitignore
# Reproduce a checkpoint holding the cache lock after its idle check.
# Wait for the worker to block in flock, independent of compiler speed.
exec 9>"$sandbox/server/cache.lock"
flock -x 9
cargo check --workspace --locked 9>&- &
build=$!
inode=$(stat -c %i "$sandbox/server/cache.lock")
tries=0
until grep -Eq -- "-> FLOCK +ADVISORY +READ +[0-9]+ +[^ ]+:$inode " /proc/locks; do
    tries=$((tries + 1))
    if [ "$tries" -ge 300 ] || ! kill -0 "$build" 2>/dev/null; then
        echo 'worker did not block on cache.lock' >&2
        exit 1
    fi
    sleep 0.05
done
test ! -e "$sandbox/server/dirty"
exec 9>&-
wait "$build"
test -f "$sandbox/server/dirty"

# A remote exit 75 is a result, even in auto mode. Local replay would
# incorrectly turn this failure into a successful check.
cat > "$sandbox/exit75" <<'EOF'
#!/bin/sh
if [ "$1" = run ]; then exit 75; fi
exec "$(dirname "$0")/worker" "$@"
EOF
chmod +x "$sandbox/exit75"
code=0
BOILER_REMOTE=auto BLOOD_WORKER="$sandbox/exit75" cargo check --locked || code=$?
test "$code" = 75
set -- "$sandbox"/server/workspaces/*
test -f "$1/src/app/src/main.rs"
test ! -e "$1/src/.cargo/credentials.toml"
test ! -e "$1/src/.cargo/config.toml"
test ! -e "$1/src/target"
test -d "$1/target/debug"
CARGO_BUILD_JOBS=2 RUST_BACKTRACE=1 cargo test -p probe -- on_worker --nocapture
cargo test -p probe -- workspace_config
test "$(cargo run -p probe --bin probe -- config)" = 'Some("enabled") Some("enabled")'
mv .cargo/config.toml "$sandbox/original"
test "$(cargo run -p probe --bin probe -- config)" = 'None None'
mv "$sandbox/original" .cargo/config.toml
BOILER_CPUS=3 CARGO_BUILD_JOBS=1 cargo test -p probe -j6 -- job_limit
cargo clippy --workspace --all-targets --no-deps -- -D warnings
cargo build --manifest-path app/Cargo.toml --profile quick -j 2
test -x target/quick/probe
test -x "$1/target/quick/probe"
cargo clean --profile quick --dry-run
test -x "$1/target/quick/probe"
cargo clean --profile quick
test ! -e "$1/target/quick"
test -x target/quick/probe
# The worker always writes to its workspace cache. Local target overrides
# change only where the client installs validated, top-level binaries.
cargo build --locked --release -p probe --target-dir target
test -x target/release/probe
test ! -e target/release/deps
test -d "$1/target/release/deps"
cmp target/release/probe "$1/target/release/probe"
CARGO_TARGET_DIR="$sandbox/unused" cargo build --locked --release -p probe --target-dir="$sandbox/absolute dir"
test ! -e "$sandbox/unused"
cmp "$sandbox/absolute dir/release/probe" "$1/target/release/probe"
test ! -e "$sandbox/absolute dir/release/probe.d"
cargo clean --target-dir="$sandbox/absolute dir"
test ! -e "$sandbox/absolute dir/release/probe"
test -x "$1/target/release/probe"
cargo build --workspace --release --features extra
test "$(target/release/other)" = true
test -x target/release/probe
test "$(cargo run -p probe --bin other --release)" = false
cd app
out='local [ab]=output'
mkdir -p 'local a=output'
touch 'local a=output/source'
CARGO_TARGET_DIR="./$out" cargo build --profile quick --locked
test -x "$out/quick/probe"
test ! -e "$1/src/app/$out"
test -f "$1/src/app/local a=output/source"
cmp "$out/quick/probe" "$1/target/quick/probe"
touch "$out/private"
test "$(cargo run --target-dir="$out" -- --target-dir=program)" = "first --target-dir=program $PWD"
test -x "$out/debug/probe"
test ! -e "$1/src/app/$out"
# Changing destinations must not turn the previous download into source.
cargo check --locked
test ! -e "$1/src/app/$out"
CARGO_TARGET_DIR="$out" cargo clean
test ! -e "$out/debug/probe"
test -x "$1/target/debug/probe"
# A member's explicit target is distinct from the workspace default.
cargo build --target-dir target --bin probe
test -x target/debug/probe
mv target/debug/probe "$sandbox/original-probe"
ln -s "$sandbox/original-probe" target/debug/probe
if cargo build --target-dir target --bin probe; then exit 1; fi
test -L target/debug/probe
test -x "$sandbox/original-probe"
cargo build --target-dir ../target --bin probe
test -x ../target/debug/probe
test "$(cargo run -- 'two words')" = "first two words $PWD"
sed -i 's/first/after/' src/main.rs
touch -d '2 days ago' src/main.rs
test "$(cargo run --bin probe -- 'two words')" = "after two words $PWD"
version=$("$(dirname "$CARGO_REAL")/rustc" --version | cut -d' ' -f2)
cargo "+$version" build --bin probe
cargo build --target-dir=. --bin probe
test -x debug/probe
test ! -e CACHEDIR.TAG
echo 'compile_error!("failure probe");' >> src/main.rs
code=0
cargo build --bin probe 2>"$sandbox/errors" || code=$?
test "$code" = 101
grep -q 'failure probe' "$sandbox/errors"
test ! -e "$1/src/app/debug/probe"
test "$(../target/debug/probe ok)" = "after ok $PWD"
test -z "$(ls -A "$sandbox/server/jobs")"
test -f "$sandbox/server/dirty"
rm "$sandbox/server/dirty"
cargo clean
test ! -e "$sandbox/server/dirty"
test ! -e "$1/target"
test -x ../target/debug/probe
echo 'Cargo loopback passed'
