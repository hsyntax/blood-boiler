#!/bin/sh
# Real compiler and local Git dependency. No cloud resources or network required.
set -eu
cd "$(dirname "$0")/.."
sandbox=$(mktemp -d /tmp/boiler-fetch.XXXXXXXX)
trap 'rm -rf -- "$sandbox"' EXIT
export BLOOD_REAL="${BLOOD_REAL:-$HOME/.blood/bin/blood}" BLOOD_WORKER="$sandbox/worker"
mkdir "$sandbox/bin"
(cd worker && "$BLOOD_REAL" build --dev worker.main -o "$BLOOD_WORKER")
(cd wrapper && "$BLOOD_REAL" build --dev wrapper.main -o "$sandbox/bin/wrapper")
(cd wrapper/loopback && "$BLOOD_REAL" build --dev loopback.main -o "$sandbox/bin/loopback")
# Simulate the SSH boundary so only the request can enable offline mode.
cat > "$sandbox/bin/tailscale" <<'SH'
#!/bin/sh
unset BLOOD_OFFLINE
exec loopback "$@"
SH
chmod 755 "$sandbox/bin/tailscale"
unset BLOOD_DB BLOOD_OFFLINE BOILER_EXPLAIN BOILER_ARTIFACTS

export BLOOD_BOILER_ROOT="$sandbox/server" BLOOD_BOILER_HOST=loopback BOILER_REMOTE=always
export PATH="$sandbox/bin:$PATH" BLOOD_PKG_CACHE="$sandbox/local-cache"
mkdir -p "$sandbox/server" "$sandbox/client/app"
git init -q "$sandbox/client"
git init -q "$sandbox/lib"
echo 'Package { name: "lib", version: "0.1.0" }' > "$sandbox/lib/package.blood"
echo 'namespace lib; pub fn answer() -> u8 { 42 }' > "$sandbox/lib/lib.blood"
git -C "$sandbox/lib" add .
git -C "$sandbox/lib" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false commit -qm fixture
rev=$(git -C "$sandbox/lib" rev-parse HEAD)
cd "$sandbox/client"
echo 'Workspace { members: ["app"] }' > workspace.blood
echo "Package { name: \"app\", deps: [Dep { name: \"lib\", source: .Git { url: \"file://$sandbox/lib\", rev: \"$rev\" } }] }" > app/package.blood
echo 'namespace app; pub fn main() -> u8 { lib.answer() - 42 }' > app/main.blood
"$BLOOD_REAL" pkg lock
cp package.lock "$sandbox/original"
cd app
if BLOOD_OFFLINE=1 wrapper check >"$sandbox/out" 2>"$sandbox/err"; then exit 1; fi
grep -q 'offline' "$sandbox/err"
wrapper build --dev app.main -o "$sandbox/result file" >"$sandbox/out" 2>"$sandbox/err" || { cat "$sandbox/err"; exit 1; }
if grep -q 'verified dependencies' "$sandbox/out" "$sandbox/err"; then exit 1; fi
"$sandbox/result file"
mv "$sandbox/lib" "$sandbox/absent"
BLOOD_OFFLINE=1 wrapper check
cmp "$sandbox/original" ../package.lock
cmp "$sandbox/original" "$sandbox"/server/workspaces/*/src/package.lock
echo 'Broken' > ../package.lock
if wrapper check >"$sandbox/out" 2>"$sandbox/err"; then exit 1; fi
grep -q 'pkg: package.lock' "$sandbox/err"
test -z "$(ls -A "$sandbox/server/jobs")"
echo 'Package fetch loopback passed'
