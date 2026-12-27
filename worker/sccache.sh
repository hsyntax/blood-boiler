#!/bin/sh
set -eu
# Only systemd owns the disk cache. Run in the foreground for supervision.
export SCCACHE_CONF=/dev/null
unset SCCACHE_LOG
if [ "$1" = serve ]; then
    if [ -f sccache.conf ]; then
        read -r SCCACHE_BUCKET SCCACHE_REGION scope < sccache.conf
        export SCCACHE_BUCKET SCCACHE_REGION SCCACHE_S3_KEY_PREFIX="cache/sccache/$scope/"
        export SCCACHE_S3_USE_SSL="${SCCACHE_S3_USE_SSL:-true}" SCCACHE_MULTILEVEL_CHAIN=disk,s3
    fi
    export SCCACHE_DIR="$PWD/sccache" SCCACHE_CACHE_SIZE=20G
    # Client-side writes silently drop compressed entries above the default 8 MiB.
    export SCCACHE_MAX_FRAME_LENGTH=67108864
    export SCCACHE_SERVER_UDS="$PWD/sccache.sock" SCCACHE_IDLE_TIMEOUT=0
    export SCCACHE_START_SERVER=1 SCCACHE_NO_DAEMON=1
    exec "$PWD/cargo/bin/sccache"
fi

# A client can connect through the symlink but cannot rebind it on server loss.
export SCCACHE_SERVER_UDS="$CARGO_HOME/bin/sccache.sock"
if [ ! -S "$SCCACHE_SERVER_UDS" ]; then
    echo "sccache unavailable, compiling without the shared cache" >&2
    exec "$@"
fi
# Keep rustc in the job scope. Logging or a distributed config disables client mode.
export SCCACHE_CLIENT_SIDE=1 SCCACHE_ALLOW_INCREMENTAL=1 SCCACHE_IGNORE_SERVER_IO_ERROR=1
export RUSTC_WRAPPER="$CARGO_HOME/bin/sccache"
if [ "${BOILER_CACHE_STATS:-0}" != 1 ]; then exec "$@"; fi
result=0
"$@" || result=$?
"$RUSTC_WRAPPER" --show-stats >&2 || true
exit "$result"
