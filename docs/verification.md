# Build protocol verification

[Run the Blood suites](../packaging/README.md#run-the-tests). Graph tests explore all reachable states. Cargo tests sample arguments, environments and artifacts with fixed seeds.

## What the models check

| Model | Property |
| --- | --- |
| [Controller](../controller/src/model_tests.blood) | Reports from previous workers cannot change the lease. Launch retries reuse the EC2 token. Clients cannot acquire stale or draining workers. |
| [Worker leases](../worker/src/lease_tests.blood) | Stale jobs cannot affect other leases. Fenced workers reject reservations and drain when leases clear. |
| [Idle heartbeats](../worker/src/heartbeat_tests.blood) | An old client cannot reserve after the controller commits a drain, even if the reply is lost and the service restarts. A confirmed ready reply restores admission after a timeout. |
| [Slot reclamation](../worker/src/lease_tests.blood) | Surviving children retain the last slot after launcher death, compiler failure or cancellation. Cleanup lets a sole waiter start. |
| [CPU sharing](../worker/src/allocation_tests.blood) | Runnable jobs share spare CPU within slice and job caps on the default four-slot worker. Stopping scopes can still consume CPU. |
| [Local admission](../wrapper/src/admission_tests.blood) | Three concurrent clients cannot reserve the same idle CPU capacity. A compiler surviving wrapper death retains its reservation. |
| [Adaptive reservations](../wrapper/src/feedback_model_tests.blood) | With changing demand, stale samples and pressure, new admissions respect both CPU budgets and the cooldown. |
| [Wrapper routing](../wrapper/src/model_tests.blood) | After target selection, only `auto` permits local fallback before submission. Remote `cargo clean` never deletes local files. |
| [Checkpoint ordering](../worker/src/checkpoint_tests.blood) | Each completed write reaches the snapshot or leaves a retry marker, even on upload failure. |
| [Snapshot publication](../cache/src/model_tests.blood) | Interruptions cannot leave dangling blob references or discard the verified fallback. After a lost manifest reply, the same worker can publish identical or changed bytes. |
| [Rust toolchains](../worker/src/rust_tests.blood) | The compiler probe must pass. Clippy also requires a successful component check or install. |

## Concurrent local builds

See the [scheduling research](local-admission.md) for the rationale behind whole-command reservations.

The [admission model](../wrapper/src/admission_tests.blood) explores two four-CPU builds and a two-CPU check that all observe six idle CPUs on an eight-CPU machine. It calls the same accounting and admission functions as the client. A claim holds the gate from its budget check through publication. The model explores cancellation, completion, wrapper death with a surviving compiler, and remote placement. Two negative controls must find overcommitment when the gate is released before publication or the launcher alone owns the reservation.

The [feedback model](../wrapper/src/feedback_model_tests.blood) explores a running build, two more two-CPU checks, and zero or two CPUs of external load. It interleaves fractional CPU measurements, clock noise, spikes, stale readings, arrivals, completions and pressure events. Two recovery steps represent the cooldown. An independent calculation checks each routing decision. Negative controls must expose double charging, forgetting pending work, ending the cooldown early and rounding a small measurement error up to another CPU. The graph must reach both a spike after two admissions and a reduced reservation after sustained low usage.

The models assume reliable file locks and a shared directory. They cover normal admissions with known capacity and assume matching measurement windows for fresh usage. Explicit fallback, missing telemetry, unrelated CPU load changes, and compiler demand above estimates can exceed that budget. [Loopback tests](../wrapper/testing.md) exercise actual lock inheritance and the controller protocol.

## The checkpoint race

A timer can see an idle worker just before a build starts. If the build marks the cache dirty before locking it, the timer can snapshot the old cache and clear the marker, leaving new writes unmarked.

Builds take the shared lock first so the timer must capture the writes or leave a marker. The [Cargo loopback test](../wrapper/test-cargo.sh) holds the exclusive lock and verifies that the blocked build creates its marker only after release.

## Assumptions

- **Heartbeat replies.** The idle model starts with a client that already knows the worker address. It runs the worker heartbeat against a mock Lambda and reconstructs the worker from local markers between attempts. The controller serializes requests and never returns ready after committing a drain for that instance. The lease model covers jobs after admission.
- **Storage.** Lock acquisition, marker rotations and individual object writes are atomic. Models assume one publisher, unique live job IDs, serialized controller updates, no corruption and no lifecycle deletions.
- **Progress.** The slot model treats expiry as an event and successful scope termination as one step. One waiter renews and polls without competition. The holder exits or expires and cleanup succeeds. Draining requires jobs to finish or stop renewing and the controller to answer repeated heartbeats.
- **CPU.** Service rounds repeat with enough parallel work to use each share. [Worker profiles](../worker/src/profile_tests.blood), [per-run overrides](../worker/src/override_tests.blood) and [Terraform tests](../infra/tests/builder.tftest.hcl) check configuration. The model cannot predict Linux scheduling, peak memory or which process the kernel kills under memory pressure.

[Loopback and systemd tests](../wrapper/testing.md) exercise real processes and filesystems. [Deployment checks](../packaging/README.md#verify-a-deployment) cover AWS and Tailscale.
