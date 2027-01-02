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
unset BOILER_DEBUG_SYMBOLS BOILER_EXPLAIN BOILER_ARTIFACTS
mkdir -p "$sandbox/bin" "$sandbox/server/cargo/bin" "$sandbox/client/app/src/bin"
(cd worker && "$BLOOD_REAL" build --dev worker.main -o "$BLOOD_WORKER")
(cd wrapper && "$BLOOD_REAL" build --dev wrapper.main -o "$sandbox/bin/cargo")
(cd wrapper/loopback && "$BLOOD_REAL" build --dev loopback.main -o "$sandbox/bin/tailscale")
for proxy in cargo rustup rustc rustdoc cargo-clippy clippy-driver; do
    ln -s "$(dirname "$CARGO_REAL")/$proxy" "$sandbox/server/cargo/bin/$proxy"
done
# Keep downloads and routing history out of the real home directory.
export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
export PATH="$sandbox/bin:$PATH" HOME="$sandbox/home"
mkdir "$HOME"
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
fn on_worker() {
    assert!(env!("CARGO_MANIFEST_DIR").contains("/server/workspaces/"));
    assert!(std::path::Path::new(&std::env::var("BOILER_ARTIFACT_DIR").unwrap()).is_dir());
}
#[test]
fn saves_seed() { std::fs::write(std::path::Path::new(&std::env::var("BOILER_ARTIFACT_DIR").unwrap()).join("seed"), "42").unwrap(); }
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
test -x "$sandbox/cli/debug/probe"
test ! -e "$sandbox/env"
CARGO_TARGET_DIR="$sandbox/env" BOILER_REMOTE=auto cargo build --locked
test -x "$sandbox/env/debug/probe"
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
if PROBE_MODE=override cargo check --locked 2>"$sandbox/refusal"; then exit 1; fi
grep -q '.cargo/config.toml: env.PROBE_MODE conflicts with the environment variable PROBE_MODE' "$sandbox/refusal"
if grep -Eq 'override|enabled' "$sandbox/refusal"; then exit 1; fi
mv .cargo/config.toml "$sandbox/original"
ln -s "$sandbox/original" .cargo/config.toml
if cargo check --locked; then exit 1; fi
rm .cargo/config.toml
printf '[env]\nRUSTC_WRAPPER = "private-value"\n' > .cargo/config.toml
if cargo check --locked 2>"$sandbox/refusal"; then exit 1; fi
grep -q 'env.RUSTC_WRAPPER is reserved' "$sandbox/refusal"
if grep -q 'private-value' "$sandbox/refusal"; then exit 1; fi
if BOILER_REMOTE=auto cargo clean; then exit 1; fi
test -f target/private
mv "$sandbox/original" .cargo/config.toml
mkdir -p app/.cargo
touch app/.cargo/config.toml
if (cd app && cargo check --locked 2>"$sandbox/refusal"); then exit 1; fi
grep -q 'app/.cargo/config.toml requires local execution' "$sandbox/refusal"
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
cargo test -p probe -- saves_seed 2> "$sandbox/saved.log" || { cat "$sandbox/saved.log"; exit 1; }
saved=$(sed -n 's/.*Artifacts saved to \(.*\) (1 file, 2 B)$/\1/p' "$sandbox/saved.log")
test "$(cat "$saved/seed")" = 42
# An xtask alias runs locally and inherits the workspace defaults. Its nested
# test must still run remotely, while a different value stays a conflict.
cp .cargo/config.toml "$sandbox/original"
printf '[alias]\nxtask = "run -q -p probe --bin nested --"\n' >> .cargo/config.toml
cat > app/src/bin/nested.rs <<'EOF'
fn main() {
    let status = std::process::Command::new("cargo")
        .args(["test", "-p", "probe", "--bin", "probe", "--", "on_worker", "workspace_config"])
        .status();
    std::process::exit(status.unwrap().code().unwrap());
}
EOF
BOILER_EXPLAIN=1 PROBE_NOTE=private-value cargo xtask 2>"$sandbox/explain" || { cat "$sandbox/explain"; exit 1; }
for line in 'Explain · cargo xtask · BOILER_REMOTE=always' \
    'Local execution · cargo xtask always runs locally' 'Explain · cargo test · sending to a worker' \
    'PROBE_FLAGS (environment has the same value), PROBE_MODE (environment has the same value)' \
    'not on the forwarding list: .*PROBE_NOTE'; do
    grep -q "$line" "$sandbox/explain" || { cat "$sandbox/explain"; exit 1; }
done
if grep -q 'private-value' "$sandbox/explain"; then exit 1; fi
if PROBE_MODE=override cargo xtask 2>"$sandbox/refusal"; then exit 1; fi
grep -q 'conflicts with the environment variable PROBE_MODE' "$sandbox/refusal"
# Cargo lets these override project settings, so the worker must not ignore them.
for name in CARGO_ENV_PROBE_MODE CARGO_PROFILE_TEST_DEBUG CARGO_ALIAS_CLIPPY; do
    if env "$name=private-value" cargo test -p probe 2>"$sandbox/refusal"; then exit 1; fi
    grep -q "client-specific Cargo settings: $name" "$sandbox/refusal"
    if grep -q 'private-value' "$sandbox/refusal"; then exit 1; fi
done
rm app/src/bin/nested.rs
mv "$sandbox/original" .cargo/config.toml
if BOILER_EXPLAIN=yes cargo --version; then exit 1; fi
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
test ! -e target/release/build
test -d "$1/target/release/build"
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

# Keep the Cargo target cache warm while changing only the tracked CPU flag.
mkdir -p "$sandbox/symbols/app/src/bin" "$sandbox/symbols/.cargo"
cd "$sandbox/symbols"
git init -q
cat > Cargo.toml <<'EOF'
[workspace]
members = ["app"]
resolver = "2"

[profile.dev]
split-debuginfo = "unpacked"

[profile.dev.package."*"]
debug = "line-tables-only"

[profile.quick]
inherits = "dev"

[profile.embedded]
inherits = "dev"
split-debuginfo = "off"

[profile.light]
inherits = "dev"
debug = 0

[profile.release]
split-debuginfo = "packed"
EOF
cat > app/Cargo.toml <<'EOF'
[package]
name = "symbols"
version = "0.1.0"
edition = "2021"

[features]
require-v3 = []
EOF
cat > app/src/main.rs <<'EOF'
#[inline(never)]
fn compute(input: i32) -> i32 {
    let local_value = input + 7;
    let result = local_value * 3;
    std::hint::black_box(result)
}
#[cfg(all(feature = "require-v3", not(target_feature = "avx2")))]
compile_error!("missing AVX2");
fn main() {
    println!("avx2={} {} {}", cfg!(target_feature = "avx2"), compute(5), env!("LIBSQLITE3_FLAGS"));
}
#[test]
fn features() {
    assert!(env!("CARGO_MANIFEST_DIR").contains("/server/workspaces/"));
    main();
}
EOF
echo 'fn main() {}' > app/src/bin/unused.rs
cat > .cargo/config.toml <<'EOF'
[env]
LIBSQLITE3_FLAGS = "-DHAVE_FDATASYNC=__linux__"

[target.'cfg(target_arch = "x86_64")']
rustflags = ["-C", "target-cpu=x86-64-v3"]
EOF
"$CARGO_REAL" generate-lockfile --offline
git add .
sed -i 's/x86-64-v3/native/' .cargo/config.toml
if cargo check --locked 2>"$sandbox/error"; then exit 1; fi
grep -q 'config.toml: target.*has unsupported settings' "$sandbox/error"
BOILER_REMOTE=auto cargo check --locked --target-dir "$sandbox/fallback-target" 2>"$sandbox/fallback"
grep -q 'Local execution.*config.toml: target.*has unsupported settings' "$sandbox/fallback"
sed -i 's/native/x86-64-v3/' .cargo/config.toml
cargo check --locked -p symbols --features require-v3
out="$sandbox/custom target"
for cpu in v3 v2 v3; do
    sed -i "s/x86-64-v[23]/x86-64-$cpu/" .cargo/config.toml
    expected=$("$CARGO_REAL" run --locked --bin symbols -q --target-dir "$sandbox/local")
    BOILER_DEBUG_SYMBOLS=0 cargo build --locked --bin symbols --target-dir "$out"
    test "$("$out/debug/symbols")" = "$expected"
    cargo test --locked --bin symbols -- --nocapture > "$sandbox/features"
    grep -Fq "$expected" "$sandbox/features"
    test ! -e "$out/debug/symbols.dwp"
done
test ! -e "$out/debug/deps"
test ! -e "$out/debug/build"

# Hide the worker checkout, target and job directory from GDB. The breakpoint
# alone can still work without the DWP, so check the local value and stepping.
debug_offline() {
    mv "$sandbox/server" "$sandbox/unavailable"
    DEBUGINFOD_URLS= gdb -nx -batch -iex 'set auto-load off' \
        -ex 'break app/src/main.rs:4' -ex run -ex 'bt 2' -ex 'print local_value' \
        -ex next -ex next -ex 'frame' "$out/debug/symbols" > "$sandbox/gdb.log" 2>&1 || {
        cat "$sandbox/gdb.log"; exit 1
    }
    mv "$sandbox/unavailable" "$sandbox/server"
    grep -Eq 'Breakpoint 1, .*compute.*app/src/main.rs:4' "$sandbox/gdb.log" &&
        grep -Eq '^#1 .*symbols::main' "$sandbox/gdb.log" &&
        grep -Fxq "$1" "$sandbox/gdb.log" &&
        grep -Eq '^#0 .*app/src/main.rs:[56]' "$sandbox/gdb.log" &&
        grep -Fq 'std::hint::black_box(result)' "$sandbox/gdb.log" || {
        cat "$sandbox/gdb.log"; exit 1
    }
}
BOILER_REMOTE=auto cargo build --locked --bin symbols --target-dir "$out"
test -s "$out/debug/symbols.dwp"
test ! -e "$out/debug/unused.dwp"
debug_offline '$1 = 12'
cp "$out/debug/symbols" "$sandbox/previous"
cp "$out/debug/symbols.dwp" "$sandbox/previous.dwp"
sed -i 's/input + 7/input + 27/' app/src/main.rs

# Inject faults on the client after rsync copies the new executable.
REAL_RSYNC=$(command -v rsync)
export REAL_RSYNC
cat > "$sandbox/bin/rsync" <<'EOF'
#!/bin/sh
set -eu
case "$*" in
    *loopback:*/symbols.dwp*)
        "$REAL_RSYNC" "$@"
        for dest do :; done
        if [ -d "$dest" ]; then dest="$dest/symbols.dwp"; fi
        case "$FAULT" in
            partial) : > "$dest"; exit 23 ;;
            missing) rm "$dest" ;;
            stale) cp "$(dirname "$0")/../previous.dwp" "$dest" ;;
        esac ;;
    *) exec "$REAL_RSYNC" "$@" ;;
esac
EOF
chmod +x "$sandbox/bin/rsync"
for fault in partial missing stale; do
    if FAULT=$fault cargo run --locked --bin symbols --target-dir "$out" > "$sandbox/stdout" 2> "$sandbox/error"; then exit 1; fi
    case "$fault" in
        partial) grep -q 'symbols.dwp.*rsync failed' "$sandbox/error" ;;
        missing) grep -q 'missing debug symbols.*symbols.dwp' "$sandbox/error" ;;
        stale) grep -q 'mismatched debug symbols.*symbols.dwp' "$sandbox/error" ;;
    esac
    test ! -s "$sandbox/stdout"
    cmp "$sandbox/previous" "$out/debug/symbols"
    cmp "$sandbox/previous.dwp" "$out/debug/symbols.dwp"
    test -z "$(find "$out" -name '.boiler-*')"
done
rm "$sandbox/bin/rsync"
test "$(CARGO_TARGET_DIR="$out" cargo run --locked --bin symbols)" = 'avx2=true 96 -DHAVE_FDATASYNC=__linux__'
debug_offline '$1 = 32'
sed -i 's/"unpacked"/"packed"/' Cargo.toml
cargo build --locked --bins
test -s target/debug/symbols.dwp
test -s target/debug/unused.dwp
test ! -e target/debug/build
(cd app && cargo build --locked --profile quick --bin symbols)
test -s target/quick/symbols.dwp
for profile in embedded light release; do
    cargo build --locked --profile "$profile" --bin symbols
    test -x "target/$profile/symbols"
    test ! -e "target/$profile/symbols.dwp"
done
BOILER_DEBUG_SYMBOLS=1 cargo build --locked --profile embedded --bin symbols
test -s target/embedded/symbols.dwp
BOILER_DEBUG_SYMBOLS=0 cargo build --locked --bin symbols --target-dir "$sandbox/packed-off"
test ! -e "$sandbox/packed-off/debug/symbols.dwp"
if BOILER_DEBUG_SYMBOLS=1 cargo build --locked --release --bin symbols --target-dir "$out" 2>"$sandbox/error"; then exit 1; fi
grep -q 'symbols.dwp' "$sandbox/error"
test ! -e "$out/release/symbols"

# Profile settings in tracked config also work when they are the only
# settings in that file, and take precedence over the workspace manifest.
printf '[profile.dev]\nsplit-debuginfo = "off"\n' > .cargo/config.toml
cargo build --locked --bin unused --target-dir "$sandbox/config-off"
test -x "$sandbox/config-off/debug/unused"
test ! -e "$sandbox/config-off/debug/unused.dwp"
printf '[profile.release]\ndebug = 2\nsplit-debuginfo = "unpacked"\n' > .cargo/config.toml
cargo build --locked --release --bin unused
test -s target/release/unused.dwp
echo 'Cargo loopback passed'
