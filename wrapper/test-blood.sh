#!/bin/sh
set -eu
source_repo=${1:-}
cd "$(dirname "$0")/.."
export BLOOD_REAL="${BLOOD_REAL:-$HOME/.blood/bin/blood}"
sandbox="$(mktemp -d /tmp/blood-boiler.XXXXXXXX)"
trap 'rm -rf "$sandbox"' EXIT
mkdir "$sandbox/bin" "$sandbox/server"
git init -q "$sandbox/client"
(cd worker && "$BLOOD_REAL" build --dev worker.main -o "$sandbox/worker")
(cd wrapper && "$BLOOD_REAL" build --dev wrapper.main -o "$sandbox/bin/wrapper")
(cd wrapper/loopback && "$BLOOD_REAL" build --dev loopback.main -o "$sandbox/bin/tailscale")
fixture="$PWD/wrapper/loopback/lambda.py"
cat > "$sandbox/bin/aws" <<'EOF'
#!/bin/sh
touch "$BLOOD_BOILER_ROOT/aws-called"
exit 125
EOF
chmod +x "$sandbox/bin/aws"
export PATH="$sandbox/bin:$PATH" BLOOD_WORKER="$sandbox/worker"
export BLOOD_BOILER_ROOT="$sandbox/server" BLOOD_CONTROLLER=local-test BOILER_REMOTE=always
unset BLOOD_BOILER_HOST BLOOD_DB BOILER_EXPLAIN BOILER_ARTIFACTS
cd "$sandbox/client"
echo 'Package { name: "probe" }' > package.blood
echo 'namespace probe; pub fn main() -> u8 { 0 }' > main.blood
touch .env untracked later-ignored
cat > "$sandbox/probe-jobs" <<'EOF'
#!/bin/sh
set -eu
test "$BLOOD_JOBS" = "$EXPECTED_JOBS"
test -n "$BLOOD_DB"
test "$BOILER_REMOTE" = never
EOF
chmod +x "$sandbox/probe-jobs"
if BOILER_CPUS=0 wrapper check; then exit 1; fi
if BLOOD_JOBS=8 wrapper check; then exit 1; fi
python3 "$fixture"
test ! -e "$sandbox/server/aws-called"
export BLOOD_BOILER_HOST=loopback
# With no mode override, a configured client still runs on the worker.
(unset BOILER_REMOTE
 EXPECTED_JOBS=2 BLOOD_REAL="$sandbox/probe-jobs" BLOOD_JOBS=2 wrapper check)
EXPECTED_JOBS=3 BLOOD_REAL="$sandbox/probe-jobs" BOILER_CPUS=3 BLOOD_JOBS=6 wrapper check
wrapper build --dev probe.main -o "$sandbox/result file"
"$sandbox/result file"
wrapper run probe.main -- "two words"
set -- "$sandbox"/server/workspaces/*/src
cat > saved.blood <<'EOF'
namespace probe;
test "save a seed" {
    provide { std.sys.Host } {
        let dir = std.sys.Env.var("BOILER_ARTIFACT_DIR") ?? ""
        std.sys.write_text("$dir/seed", "42")?
    }
}
EOF
wrapper test --dev 'probe.save a seed' 2> "$sandbox/saved.log" || { cat "$sandbox/saved.log"; exit 1; }
saved=$(sed -n 's/.*Artifacts saved to \(.*\) (1 file, 2 B)$/\1/p' "$sandbox/saved.log")
test "$(cat "$saved/seed")" = 42
rm -r "$saved" saved.blood
test -f "$1/untracked"
test -f "$1/later-ignored"
test ! -e "$1"/.env
rm untracked
echo later-ignored > .gitignore
wrapper check
test ! -e "$1"/untracked
test ! -e "$1"/later-ignored
test -z "$(ls -A "$sandbox/server/jobs")"
if [ -n "$source_repo" ]; then
    mkdir "$sandbox/archive"
    git -C "$source_repo" archive HEAD | tar -x -C "$sandbox/archive"
    cd "$sandbox/archive"
    git init -q
    git add -f -- .
    BLOOD_STD_STORE=0 wrapper build --dev blood.drive.main -o "$sandbox/compiler"
    "$sandbox/compiler" --version
    set -- "$sandbox"/server/workspaces/*/seed
    test "$#" = 1
    cmp "$BLOOD_REAL" "$1"
fi
echo 'Blood loopback passed'
