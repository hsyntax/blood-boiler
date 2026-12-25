# Build protocol verification

[Run the Blood suites](../packaging/README.md#try-it-locally) locally. The graph tests explore every reachable state in each finite model. The Cargo argument, environment and artifact tests sample inputs with fixed seeds.

## What the models check

| Model | Property |
| --- | --- |
| [Controller](../controller/src/model_tests.blood) | Delayed reports from old workers cannot change the lease. Launch retries keep the EC2 token, and clients cannot acquire a stale or draining worker. |
| [Worker leases](../worker/src/lease_tests.blood) | Stale jobs cannot act on another job’s lease. A fenced worker rejects new reservations and drains once outstanding leases clear. |
| [Slot reclamation](../worker/src/lease_tests.blood) | A surviving child keeps the last slot occupied even after launcher death, compiler failure or cancellation. A sole waiter eventually starts after cleanup. |
| [CPU sharing](../worker/src/allocation_tests.blood) | On the default four-slot worker, runnable jobs share spare capacity within the slice and job caps. A stopping scope can still consume CPU. |
| [Wrapper routing](../wrapper/src/model_tests.blood) | Once a remote target is selected, only `auto` can retry locally, and only before submission. Remote clean never falls back to local deletion. |
| [Checkpoint ordering](../worker/src/checkpoint_tests.blood) | A completed write reaches the snapshot or leaves a retry marker, even if the upload fails. |
| [Snapshot publication](../cache/src/model_tests.blood) | Interruptions and lost acknowledgements cannot leave a manifest pointing to a missing blob or discard the verified fallback. |
| [Rust toolchains](../worker/src/rust_tests.blood) | Installation alone cannot establish readiness. The compiler probe must succeed, and Clippy requests also require a successful component check or install. |

## Hosted control plane

The [hosted suite](../hosted/README.md#verification) verifies the decisions used by the running API. Run `blood test --dev src/` from `hosted/`. The separate [gateway models](../gateway/src/enrollment_tests.blood) cover one-time codes, signup races and initial ownership.

| Model | Property |
| --- | --- |
| [Tenant allocation](../hosted/src/ledger_tests.blood) | Concurrent assignments preserve a one-to-one binding between accounts and stacks. First provisioning checks the source and quota before making the assignment. |
| [Enrollment](../hosted/src/access_tests.blood) | Two calls may both validate the same worker. Only one can reserve enrollment and proceed to fetch a secret. A concurrent account update invalidates the snapshot. A reported failure keeps the grant consumed and fair sweeps stop the worker. |
| [Secret cleanup](../hosted/src/secret_tests.blood) | Publishing a key fences off deletion. Fair retries eventually remove retired and abandoned keys, including after a lost reply. |
| [Network changes](../hosted/src/access_tests.blood) | Switching networks requires a stopped worker and closed public ingress. A failed private join cannot authorize a public grant. |
| [Key changes](../hosted/src/account_model_tests.blood) | Racing promotions and revocations preserve an owner. Revocation cannot commit during locked issuance. |
| [Certificate admission](../hosted/src/access_tests.blood) | A new credential requires a valid key and a ready worker with matching enrollment, tenant and network. Revocation does not invalidate credentials already delivered. |
| [Certificate renewal](../hosted/src/renewal_model_tests.blood) | A request in flight must use the current enrollment and key. A replacement at the same address needs a certificate for its own instance ID. Renewing or revoking a key leaves the original certificate's expiry unchanged. |
| [Metering](../hosted/src/ledger_tests.blood) | Repeated observations never double-charge a second or change the price of an earlier interval. |
| [Quota](../hosted/src/ledger_tests.blood) | Exhaustion blocks acquisition. Running work eventually drains given fair controller calls and job completion, even during a persistent firewall outage. |
| [Locking](../hosted/src/ledger_tests.blood) | A crashed invocation loses its lock after expiry. A delayed unlock cannot delete a successor's lock. |

## The checkpoint race

A timer can observe an idle worker just before a build starts. If the build marks the cache dirty before taking the shared lock, the timer can rotate the marker, pack the old cache and clear the last marker without capturing the build’s writes.

Taking the shared lock first means the timer must either pack after the writer exits or leave work pending. If the timer already holds the exclusive lock, the build marks the cache dirty after packing. The [Cargo loopback test](../wrapper/test-cargo.sh) holds that exclusive lock and waits for the worker to block before checking the marker.

## Assumptions

- **Storage and ownership.** Lock acquisition, marker rotation and individual object writes are atomic. The models assume one snapshot publisher, unique live job IDs and serialized controller updates. They exclude storage corruption and lifecycle deletion.
- **Progress.** The slot model treats expiry as an event and successful scope termination as one step. The sole waiter keeps renewing and polling without new competitors. The holder eventually exits or expires, and cleanup succeeds. Draining also requires jobs to finish or stop renewing and the controller to answer repeated heartbeats.
- **Resource limits.** The CPU model assumes repeated service rounds and enough parallel work to use each ideal share. [Worker profiles](../worker/src/profile_tests.blood), [per-run overrides](../worker/src/override_tests.blood) and [Terraform tests](../infra/tests/builder.tftest.hcl) check configuration. These checks cannot predict Linux scheduling, peak memory usage or which process the kernel will kill under memory pressure.

For real processes and filesystems, run the [loopback and systemd tests](../wrapper/testing.md). The systemd test simulates compiler death with a fatal signal to avoid exhausting host memory. [Deployment checks](../packaging/README.md#verify-a-deployment) cover AWS and Tailscale.
