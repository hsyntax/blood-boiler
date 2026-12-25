# Build from the dist directory after hosted/package.sh.
FROM docker.io/library/ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libcurl4t64 libssl3t64 \
    && rm -rf /var/lib/apt/lists/*
COPY --chmod=755 control /var/runtime/bootstrap
COPY --chmod=755 signer /var/runtime/signer
ENTRYPOINT ["/var/runtime/bootstrap"]
