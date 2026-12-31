# Scheduling concurrent local builds

Four agents can all see the same idle machine before any compiler starts. The [client](../wrapper/src/admission.blood) addresses that race by measuring idle CPUs and publishing a reservation before launching each local command. The [admission model](verification.md#concurrent-local-builds) checks the interleavings, and the [client guide](../wrapper/README.md#local-cpu-reservations) lists the estimates.

## Why reserve whole commands?

- **Account for work before it appears in measurements.** Jamin et al. [adjust the load estimate when admitting a new flow](https://conferences.sigcomm.org/sigcomm/1995/papers/jamin.pdf#page=5). Boiler applies the same idea to compilation. If six CPUs are idle, a four-CPU build leaves two available to another caller even when the next sample still sees six. Once the build consumes those four, its reservation and the observed CPU load overlap.
- **Coordinate independent invocations.** [Cargo's jobserver](https://doc.rust-lang.org/cargo/reference/build-scripts.html#jobserver) coordinates compiler and build-script parallelism within a build. [This Hacker News discussion](https://news.ycombinator.com/item?id=9282218) describes sharing tokens with nested commands. Independent shells and worktrees also need a common point of admission. Boiler uses file locks across invocations and leaves each build's internal parallelism alone.
- **Let the kernel reclaim abandoned claims.** [distcc's lock implementation](https://github.com/distcc/distcc/blob/master/src/lock.c) uses locks to track work across clients and recover on exit. [Gentoo's account of system-wide jobservers](https://blogs.gentoo.org/mgorny/2025/11/30/one-jobserver-to-rule-them-all/) describes the complications of sharing tokens across tools. Boiler holds each reservation through an inherited file descriptor so ordinary process death needs no timeout or background service.

## Adjusting the estimate

[Borg’s resource reclamation algorithm](https://research.google.com/pubs/archive/43438.pdf#page=10) starts with requested resources and adjusts them from per-task observations. Boiler [samples the compiler tree](../wrapper/src/monitor.blood) every half second, counting live descendant processes and time already accumulated for waited children. It uses the Linux [process CPU counters](https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html) and walks [each thread’s children](https://man7.org/linux/man-pages/man5/proc_tid_children.5.html). This is a best-effort estimate. Children can exit during a walk and the host and build sampling windows can differ.

The [accounting rule](../wrapper/src/admission.blood) requires both of these conditions, with `required = max(2, predicted CPUs)`.

- Total reserved CPUs plus required CPUs fit the client’s affinity and quota.
- Required CPUs plus the sum of each build’s remaining unused reservation fit the measured idle CPUs.

For example, on an eight-CPU machine with two CPUs busy outside Boiler, a four-CPU claim using three leaves three idle. One of those is reserved for the build, leaving two available. If unrelated load disappears, a subsequent measurement can admit more work. After a spike the [adaptive rule](../wrapper/src/feedback.blood) raises the reservation at once. Four consecutive low readings allow it to release one CPU. A missing or stale sample restores the original estimate and gives no credit for overlap.

[Cargo contributors](https://github.com/rust-lang/cargo/issues/12912) discuss lag in load averages, and [Ninja contributors](https://github.com/ninja-build/ninja/issues/1706) explore Linux memory pressure. [One multi-agent Rust workflow](https://www.reddit.com/r/ClaudeAI/comments/1y2up5i/how_are_you_handling_rust_builds_with_many/) illustrates how separate worktrees multiply the load. Boiler uses [Linux memory PSI](https://docs.kernel.org/accounting/psi.html) as a separate signal with a cooldown to avoid repeated changes of direction.

The [rolling predictor](../wrapper/src/history.blood) starts with command defaults while collecting local observations. The [initial thresholds](../wrapper/README.md#local-cpu-reservations) are heuristics. Validate them by comparing isolated and simultaneous builds on the same checkout with the same cache state. Track local responsiveness, completion time and cold worker starts separately. A successful admission proof cannot predict how many cores a compiler will actually use.

## Go routing

The [Go adapter](../wrapper/src/go.blood) gives focused tests a local preference and race detection a remote preference. In automatic mode with a controller, focused tests check the local CPU budget and memory pressure first. They only request a worker when local admission fails. Race detection requests a worker immediately and skips CPU sampling and training. Other Go commands follow the usual admission rules. An explicit `-p` overrides the estimate and disables learning for that invocation.
