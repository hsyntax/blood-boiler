# Adding a toolchain

Boiler compiles adapters into one wrapper and one worker. Each installed shim is a copy of the wrapper with its own executable name. The [shared workspace](../workspace.blood) builds the wrapper, worker and protocol against one lockfile. The controller only needs to know whether to reuse or acquire capacity.

## Client

1. Register the tool in [the protocol](../protocol/src/request.blood), the [shim dispatcher](../wrapper/src/toolchain.blood) and [packaging](../packaging/src/main.blood). Find the real executable without recursing into the shim.
2. Add a variant to [ToolchainPlan](../wrapper/src/plan.blood). Parse only supported commands and flags into a plan. Return `.Err(reason)` for local commands. The reason appears in the client's output, so leave out argument values. Preserve the original argument vector so local execution, including preflight fallback, behaves like a direct invocation.
3. Choose a CPU estimate and routing preference. Keep explicitly constrained jobs out of [CPU history](../wrapper/src/history.blood). Separate measurements when commands have different performance characteristics.
4. Resolve the project from the caller's directory. Reject settings and inputs the worker cannot reproduce before acquiring capacity. Describe upload exclusions in `SyncPolicy`, successful outputs in `OutputPolicy` and worker arguments in `protocol.Request`. Keep local destinations and arguments to downloaded programs on the client.
5. Verify the selected toolchain during reservation, before uploading the mirror. Use [supervised operations](../wrapper/src/transport.blood) to maintain the lease and handle interruption. Only validated preflight identifiers belong on the SSH command line. Build arguments travel in the job's JSON request.

## Worker

Implement request validation and command construction in the new adapter. Register it in [the worker dispatcher](../worker/src/toolchain.blood) and add a preflight action if provisioning is needed. The worker checks the request independently. [Go's shared argument parser](../protocol/src/go.blood) illustrates how to apply the same rules on both sides while rejecting client-only flags on the worker.

Keep toolchains and shared caches outside the synchronized source. Install under a lock and verify the version before accepting a job. Decide whether writes affect S3 snapshots. Apply the requested CPU cap to the tool's own parallelism. The common worker supplies the job directory, cancellation, systemd scope and slot lifetime.

## Verification

Run `blood pkg fetch`, `blood test --dev`, `blood check` and `blood lint` at the repository root. Build both binaries and exercise the new shim with a [loopback test](../wrapper/testing.md) in CI. Include mismatched toolchains, concurrent clients, cancellation and output recovery. Once the wrapper starts the SSH run command, a lost reply or an unsuccessful download must never cause a local replay.
