# Build bootstrap on Linux x86-64 with glibc <= 2.39 before building the image.
FROM public.ecr.aws/aws-cli/aws-cli:2.28.0 AS cli
FROM docker.io/library/ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*
COPY --from=cli /usr/local/aws-cli /usr/local/aws-cli
ENV PATH="/usr/local/aws-cli/v2/current/bin:${PATH}" AWS_PAGER="" AWS_CLI_AUTO_PROMPT=off HOME=/tmp
RUN aws --version
COPY --chmod=755 bootstrap /var/runtime/bootstrap
ENTRYPOINT ["/var/runtime/bootstrap"]
