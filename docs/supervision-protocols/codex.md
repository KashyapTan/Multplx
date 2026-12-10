Mode: Codex Stop-owned exact-thread queue bridge.
The named `bin/` commands select the Rust supervision runtime.

Activation: this protocol applies only when `MX_CODEX_IDLE_CLI=1` is present and a native SessionStart readiness receipt matches this live lock owner, thread and `CODEX_HOME`.
Managed `multplx codex` and managed Codex worker launches set it automatically without a user setting.
Direct terminal CLI launches must explicitly opt in with `MX_CODEX_IDLE_CLI=1 codex`; otherwise use the bounded foreground fallback in `codex-inactive.md`.
Codex Desktop event delivery is unverified and is not activated by this CLI flag automatically.
Complete the provider's native one-time hook trust review when prompted, and keep hooks enabled.
The tracked SessionStart `--register` handshake writes `state/.codex-idle-hook-ready.json`; a flag alone or an unrelated session's receipt does not prove readiness.
The renderer also requires the provider's current `CODEX_THREAD_ID` to match that receipt exactly; a missing identity retains the bounded fallback.
Without that matched receipt, follow `codex-inactive.md` and its bounded foreground waits instead of assuming queue delivery.

`bin/mx-codex-idle.sh --status` reports read-only readiness, exact-session capability and retained failures.
A matched receipt allows the Stop hook to verify the native delivery route.
A verified managed route supplies an exact control socket.
A socketless route must supply a validated same-thread transcript under its captured `CODEX_HOME`.
The status reports the receipt retirement capability separately from hook readiness and live bridge ownership.
Use the bounded fallback in `codex-inactive.md` when Stop reports that native delivery is unavailable.
Use this status for diagnosis, not recurring model polling.

When this session owns supervision and away mode is not active:
1. Claim queued wakes with `bin/mx-wake-drain.sh`, reconcile current task state, record each durable disposition and acknowledge only after handling.
2. End the handling turn when no immediate work remains.
   The Stop hook owns a detached singleton watcher bridge, binds the exact hook-supplied thread UUID, `CODEX_HOME` and live session-lock identity, and returns so generation ends.
3. A real watcher event queues one marked input to that bound thread through `codex queue --thread <uuid> --message <input>`.
   The bridge owns subsequent watcher cycles; never start a foreground checkpoint or manual arm after an ordinary wake.
4. Human input remains available while generation is idle.
   A notification accepted while the thread is busy is handled after its current turn.
5. Away mode, lost session-lock identity, or explicit session end stops the bridge and its tracked watcher.
   The first qualified Stop parks even when no work exists, without starting a watcher or invoking the model.
   Later durable work for that home wakes the bound session without a human message.
   When supervision is no longer needed, the watcher stops and the bridge returns to its park.
   Accepted dispatch-queue entries keep supervision needed even before task metadata exists, so the watcher can admit queued workers.
   A queue transport receipt is separate from disposition or acknowledgement, so pending work stays durable until handled.
   After acknowledgement, managed routes retire only the exact staged native item, preserving active turns and other queued inputs.
   Socketless routes require the provider's observation of the exact submitted input in the bound transcript before the next group can be queued.
   An unverified submission stays recorded and later wakes remain durable.
   On socketless routes, a wake handled by a separate human turn may still arrive as a native input before the bridge can verify its consumption.
6. On a failure warning, inspect `state/.codex-idle-failure` and any uncertain submission before recovery.
   `bin/mx-codex-idle.sh --retry` requires the same live lock-owning session and its exact `CODEX_THREAD_ID`; use the recorded thread binding, never a guessed ID.
   An uncertain submission may already have reached Codex, so an explicit retry can duplicate that notification and handling must remain idempotent.
   The Stop hook retains the failure instead of silently resending or blocking repeatedly.
7. A prior owner's unresolved native receipt can require an explicit operator decision after that owner exits.
   Close any active replacement session for this home.
   Run `bin/mx-codex-idle.sh --status` from a terminal and read the prior receipt token under `operator_retirement`.
   A known native receipt uses its exact submission ID, and an ambiguous submission without a native ID uses a fingerprint of the exact local journal and old binding.
   After reconciling the old transport and deciding to end its automatic delivery, run `bin/mx-codex-idle.sh --retire-submission TOKEN` with that exact token.
   The command requires proof that the prior owner exited and refuses a live system lock.
   It archives the transport receipt in `state/.codex-idle-retired.json` and prevents automatic submission of that group's unfinished wakes.
   The native queue and canonical wake ledger remain intact. A native message already staged can still run if its provider thread resumes.
   Restart the receiver for unrelated wakes and use regular claim, disposition, and acknowledgement commands to handle the retired group's still-unfinished canonical wakes.
   The read-only `retired_unfinished` status shows their current internal sequence keys.
   Repeat the same token if the explicit retirement command was interrupted.
8. `bin/mx-codex-idle.sh --end` stops only this thread's bridge and has the same manual identity requirement.
   `--run` belongs to the runtime owner and is not a model supervision command.

The bridge checks queue capability through its captured native executable and reports unsupported queue capability through `bin/mx-codex-idle.sh --status` or a visible compatibility warning.
Use that owner-reported status for capability diagnosis; a bare PATH `codex` command may select the Multplx launcher instead of the native provider executable.
Do not probe native queue capability yourself when the owner reports healthy supervision.
When the owner reports unavailable native delivery, use the explicit foreground fallback `bin/mx-watch-checkpoint.sh --seconds "${MX_CODEX_WATCH_CHECKPOINT:-180}"`.
The bounded checkpoint returns control for human messages and pending wakes; it does not provide turn-ended event delivery.
Never use shell `&` or Codex background tool tasks for supervision.
