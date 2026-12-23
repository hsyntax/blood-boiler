# Build bootstrap on Linux x86-64 with glibc 2.39 or earlier.
FROM docker.io/library/ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libcurl4t64 \
    && rm -rf /var/lib/apt/lists/*
COPY --chmod=755 bootstrap /var/runtime/bootstrap
ENTRYPOINT ["/var/runtime/bootstrap"]
