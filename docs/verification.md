# Build protocol verification

[Run the Blood suites](../packaging/README.md#run-the-tests). Graph tests explore all reachable states. Cargo tests sample arguments, environments and artifacts with fixed seeds.

## What the models check

| Model | Property |
| --- | --- |
| [Controller](../controller/src/model_tests.blood) | Reports from previous workers cannot change the lease. Launch retries reuse the EC2 token. Clients cannot acquire stale or draining workers. |
| [Worker leases](../worker/src/lease_tests.blood) | Stale jobs cannot affect other leases. Fenced workers reject reservations and drain when leases clear. |
| [Slot reclamation](../worker/src/lease_tests.blood) | Surviving children retain the last slot after launcher death, compiler failure or cancellation. Cleanup lets a sole waiter start. |
| [CPU sharing](../worker/src/allocation_tests.blood) | Runnable jobs share spare CPU within slice and job caps on the default four-slot worker. Stopping scopes can still consume CPU. |
| [Wrapper routing](../wrapper/src/model_tests.blood) | After target selection, only `auto` permits local fallback before submission. Remote `cargo clean` never deletes local files. |
| [Checkpoint ordering](../worker/src/checkpoint_tests.blood) | Each completed write reaches the snapshot or leaves a retry marker, even on upload failure. |
| [Snapshot publication](../cache/src/model_tests.blood) | Interruptions and lost acknowledgements cannot leave dangling blob references or discard the verified fallback. |
| [Rust toolchains](../worker/src/rust_tests.blood) | The compiler probe must pass. Clippy also requires a successful component check or install. |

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
| [CA initialization](../hosted/src/signer_model_tests.blood) | Two simultaneous initializers must use the stored key. An ambiguous create response cannot authorize signing. |
| [Signing authority](../hosted/src/signer_model_tests.blood) | Only the signer endpoint selects a CA. User and host credentials use distinct secret names and return the opposite trust key. |
| [Issuance policy](../hosted/src/signer_model_tests.blood) | Requests require an Ed25519 key, a valid worker instance and a supported role. Grants bind that subject and instance with the exact backdate and lifetime. |
| [Certificate renewal](../hosted/src/renewal_model_tests.blood) | A request in flight must use the current enrollment and key. A replacement at the same address needs a certificate for its own instance ID. Renewing or revoking a key leaves the original certificate's expiry unchanged. |
| [Metering](../hosted/src/ledger_tests.blood) | Repeated observations never double-charge a second or change the price of an earlier interval. |
| [Quota](../hosted/src/ledger_tests.blood) | Exhaustion blocks acquisition. Running work eventually drains given fair controller calls and job completion, even during a persistent firewall outage. |
| [Locking](../hosted/src/ledger_tests.blood) | A crashed invocation loses its lock after expiry. A delayed unlock cannot delete a successor's lock. |

## The checkpoint race

A timer can see an idle worker just before a build starts. If the build marks the cache dirty before locking it, the timer can snapshot the old cache and clear the marker, leaving new writes unmarked.

Builds take the shared lock first so the timer must capture the writes or leave a marker. The [Cargo loopback test](../wrapper/test-cargo.sh) holds the exclusive lock and verifies that the blocked build creates its marker only after release.

## Assumptions

- **Storage.** Lock acquisition, marker rotations and individual object writes are atomic. Models assume one publisher, unique live job IDs, serialized controller updates, no corruption and no lifecycle deletions.
- **Progress.** The slot model treats expiry as an event and successful scope termination as one step. One waiter renews and polls without competition. The holder exits or expires and cleanup succeeds. Draining requires jobs to finish or stop renewing and the controller to answer repeated heartbeats.
- **CPU.** Service rounds repeat with enough parallel work to use each share. [Worker profiles](../worker/src/profile_tests.blood), [per-run overrides](../worker/src/override_tests.blood) and [Terraform tests](../infra/tests/builder.tftest.hcl) check configuration. The model cannot predict Linux scheduling, peak memory or which process the kernel kills under memory pressure.

[Loopback and systemd tests](../wrapper/testing.md) exercise real processes and filesystems. [Deployment checks](../packaging/README.md#verify-a-deployment) cover AWS and Tailscale.
