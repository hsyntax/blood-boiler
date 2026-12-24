# Build protocol verification

[Run the Blood suites](../packaging/README.md#try-it-locally) from the checkout root. Each workspace pins Blood's `verify` package as a test dependency. The graph tests require exhaustive exploration of their finite state spaces. Each new model also runs a deliberately broken variant and checks that Blood reports the expected invariant violation. The Cargo properties use fixed seeds for reproducibility.

[GitHub Actions](../.github/workflows/ci.yml) runs all four suites, checks, lint and release builds on pull requests and pushes to `main`. It also runs the [loopback and systemd regressions](../wrapper/testing.md) and [mocked Terraform tests](../infra/README.md#offline-validation). These jobs need no AWS or Tailscale credentials.

## What the models check

- [Checkpoint ordering](../worker/src/checkpoint_tests.blood) interleaves one compiler and one checkpoint, starting with a clean cache, a dirty marker or a pending retry. A completed write must be in the published snapshot or leave a marker for another attempt. Uploads can fail.
- [Worker leases](../worker/src/lease_tests.blood) gives two jobs one shared worktree and a third job another worktree. They compete for the last slot. A stale job cannot renew, run, cancel or release another job's lease. A running or stopping job retains its slot after launcher death, draining waits for all leases to clear, and a fenced worker rejects new reservations. The model uses the worker's admission, start and drain predicates.
- [Wrapper routing](../wrapper/src/model_tests.blood) starts after selecting a remote target. It checks the production fallback decision across preparation, submission, remote exit and fetch. Only automatic mode can retry a preflight failure locally. A remote clean cannot fall back to local deletion.
- [Snapshot publication](../cache/src/model_tests.blood) uses three content addresses and the production manifest and deletion rules. It explores interruptions before and after manifest publication, lost acknowledgements, identical uploads, failed restores and recovery from the previous generation. Referenced blobs must exist, and a new publication must retain the verified generation when its content differs.
- [Toolchain setup](../worker/src/rust_tests.blood) runs a plain request and a Clippy request in either lock order. Every command can fail. The production Rust state machine must require a successful compiler probe, including after an install, and a successful component check or installation for Clippy.
- The [controller model](../controller/src/model_tests.blood) exercises the lease transition function with a finite clock, delayed events, failed launches and interrupted termination.

The wrapper and worker also generate Cargo arguments, environment values and artifact messages to test the boundary between client and worker. These are sampled tests.

## The checkpoint race

A timer can observe an idle worker just before admission. In the original ordering a build could mark the cache dirty, then pause before acquiring its shared lock. The timer could rotate the marker, take the exclusive lock and pack the old cache. Once the compiler had written new files, the timer could publish the old snapshot and remove the last marker.

The worker now acquires the shared lock before marking the cache dirty. If the timer already has the exclusive lock, the marker comes after packing. If the timer rotates the new marker, it can only pack after the writer exits or leave the marker for retry. The [Cargo loopback test](../wrapper/test-cargo.sh) holds the exclusive lock and waits for the actual worker to block before checking the marker.

## Assumptions

The models treat lock acquisition, marker rotation and individual object writes as atomic. They assume one snapshot publisher, unique live job IDs and serialized controller updates. The scheduler models the last available slot, represents timeouts as expiry events and treats successful scope termination as one cleanup step. It assumes the scoped command inherits the locked descriptor and holds it through execution. The [systemd test](../worker/test-slots.sh) checks this assumption by killing the launcher.

The drain liveness check assumes outstanding jobs eventually finish or stop renewing, cleanup eventually succeeds, and the controller eventually answers repeated heartbeats. A permanently unreachable service, storage corruption and lifecycle deletion require separate operational tests. Run both [loopback workflows](../wrapper/testing.md) for the real command and filesystem paths. [Deployment checks](../packaging/README.md#verify-a-deployment) cover AWS, systemd and Tailscale.
