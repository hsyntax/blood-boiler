#!/bin/sh
# Start inside this job's scope so rustc shares its CPU, memory and lifetime.
# Keep compiler messages on stdout untouched for the artifact reader.
set -eu
read -r SCCACHE_BUCKET SCCACHE_REGION scope < "$CARGO_HOME/../sccache.conf"
export SCCACHE_BUCKET SCCACHE_REGION SCCACHE_S3_KEY_PREFIX="cache/sccache/$scope/"
export SCCACHE_S3_USE_SSL="${SCCACHE_S3_USE_SSL:-true}" SCCACHE_IGNORE_SERVER_IO_ERROR=1
export SCCACHE_SERVER_UDS="$TMPDIR/sc.sock"
cache="$CARGO_HOME/bin/sccache"
if "$cache" --start-server >/dev/null; then
    trap '"$cache" --stop-server >/dev/null 2>&1 || true' EXIT
    export RUSTC_WRAPPER="$cache"
    result=0
    "$@" || result=$?
    if [ "${BOILER_CACHE_STATS:-0}" = 1 ]; then
        "$cache" --show-stats >&2 || true
    fi
    exit "$result"
fi
echo "sccache unavailable, compiling without the shared cache" >&2
exec "$@"
