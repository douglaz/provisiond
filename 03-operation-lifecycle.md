# 03 — Operation lifecycle

This is the core of the design. Everything else is plumbing around it.

## Why operations exist

A provisioning call can take minutes, can cost money, and can destroy data. The HTTP
request that triggers it can fail at any point — including *after* the provider has
already acted. A control plane that returns the provider's answer synchronously has no
way to tell "the order did not happen" from "the order happened and I lost the reply",
and a control plane that retries on failure will eventually buy two servers.

So every write becomes a durable record with an explicit settled state — plus a third state,
*I do not know*, which is resolution-pending rather than terminal (`OPS-3`): no retry and no
timer leaves it, though evidence does (`OPS-27`).

**OPS-1** Every mutating request MUST create or return a durable operation record before
any provider call is made, and MUST respond `202 Accepted` with that record.

**OPS-2** **AMENDED 2026-08-12.** An operation record MUST persist the full request payload
**while the operation is live**, so a worker can execute it after a process restart without the
original HTTP request. On entry to any settled state — **and to `needs_reconciliation`**
(`OPS-3`) — the payload is purged and replaced by a redacted summary (`ADR-0005`, `STO-9`, which holds
the one exception).

The original text said "MUST persist the full request payload" without qualification, and
`ADR-0005` narrowed it in a different document without editing this sentence — leaving two
normative statements with opposite meanings. Nothing re-executes a purged payload: the operation
is one attempt, and a later attempt is a fresh operation (`ADR-0017`).

**OPS-35** The provider account MUST be resolved and written to the operation record **before**
any driver call. `05` marks it nullable, and a create whose reply is lost is precisely the case
where reconciliation must know which account to search — a search that cannot begin if the
account was only ever determined inside the call that vanished.

## States

| State | Meaning | Terminal |
|---|---|---|
| `queued` | Waiting for a worker | no |
| `running` | Claimed by the engine, whose settled-state writes are guarded on this status and the claim number, and admit their own repeat (`STO-3`) | no |
| `succeeded` | Completed; result recorded | yes |
| `failed` | Completed unsuccessfully — deterministically, or resolved so under `OPS-31`. Asserts that the requested mutation did not complete, and nothing about its side effects (`OPS-3`, *2026-09-15*) | yes |
| `needs_reconciliation` | Outcome unknown; resolution pending (`OPS-3`) | **no** — settles to `succeeded` or `failed` |

```
                    +----------+
   enqueue -------->|  queued  |<---------------------+
                    +----+-----+                      | defer (machine held, OPS-8)
                         |                            | suspend_tenant parent found
                         | claim (OPS-5)              |   running at startup (OPS-15)
                         v                            |
                    +----------+---------------------+
                    | running  |-----------------------> needs_reconciliation
                    +----+-----+   found running at startup (OPS-15)
                         |
        +----------------+----------------+
        |                |                |
   success           failure          ambiguity
        |                |                |
        v                v                v
  +-----------+    +----------+   +----------------------+
  | succeeded |    |  failed  |   | needs_reconciliation |
  +-----------+    +----------+   +----------+-----------+
        ^                ^                   |
        |                |                   | resolved observed/applied -> succeeded
        +----------------+-------------------+ resolved absent/not_applied/
                                                 abandoned -> failed

   queued --- tenant suspended, never claimed (API-58) ---> failed, error conflict
                                                            (details.reason tenant_suspended;
                                                             requested_by stays caller)
```

`needs_reconciliation` is **resolution-pending, not terminal** (`OPS-3`): it settles by evidence
(`OPS-27`) or by an operator verb (`OPS-31`), and by nothing else — no automatic retry of the
mutation, no timer, no caller action. `OPS-27`'s evidence sweep is itself automatic and does move
the state; what the system MUST NOT do automatically is retry (`OVR-5`).

**OPS-3** **AMENDED 2026-09-12 (`ADR-0022`) — the worker's guard is the operation's status and
its claim number, and a repeat of the worker's own write is admitted.** `needs_reconciliation` is
*resolution-pending*, not terminal; `succeeded` and `failed` are the terminal states. **`failed`
asserts that the operation did not complete, and nothing about its side effects** (*added
2026-09-15, `pv-x8r`*): a `failed` install may have partitioned its disk, a `failed` delete may have
been dispatched. The one positive record that nothing took effect is `OPS-31`'s `not_applied`, in
the resolution column, and `abandoned` reaches `failed` having established nothing — so the state
alone never carries either claim. What an install did to its disk is `OPS-45`'s marker's fact, and
`WIR-9a`'s `disk_effect` renders it to the caller, who sees neither the marker nor a verb. **A
transition made *by a worker* MUST be guarded on that operation still being `running` under the
claim number the worker holds** (`STO-3`, `OPS-6`), and the guard MUST admit the row the same
write already produced, so that a write repeated under `OPS-49` after a lost reply affects one row
and changes nothing; a worker whose guarded write affects no row has been overtaken — by
`OPS-15`'s startup pass after a restart, or by a later claim of the same operation after an
`OPS-8` defer — and MUST NOT overwrite the record. *Until 2026-09-12 the guard was the status
alone; the epoch that briefly replaced the lease is deleted (`ADR-0019`).*
**Resolution transitions out of `needs_reconciliation` are made by no worker** — by `OPS-27`'s
sweep or `OPS-31`/`WIR-35`'s operator verb — and are guarded instead by `STO-19`'s write-once
resolution columns. Scoping the worker clause is required, not stylistic: read unscoped it forbids
the operator verb, which no status guard fits.

*Calling it terminal contradicted every requirement that resolves it.* `OPS-27` transitions it
automatically on a correlator match, `OPS-31`/`WIR-35` transition it by operator verb, and `OPS-4`
forbade both by forbidding transitions out of terminal states. The permitted transitions are
exactly:

```
needs_reconciliation --resolved observed (create)--> succeeded
needs_reconciliation --resolved applied (non-create)--> succeeded
needs_reconciliation --resolved absent (create)--> failed
needs_reconciliation --resolved not_applied (non-create)--> failed
needs_reconciliation --resolved abandoned (any kind)--> failed
```

*The two non-create rows were added 2026-09-02 with `OPS-45`. They are not new transitions — the
states either side are unchanged — but the list says "exactly", so a verb missing from it is a verb
`OPS-4` forbids.*

**What was actually load-bearing about "terminal" survives unchanged**, and it is `OVR-5`: the
system MUST NOT retry the mutation automatically, MUST NOT clear the state on its own timer, and
MUST NOT let a caller drive it. Only evidence (`OPS-27`) or an operator (`OPS-31`) moves it. The
caller-facing `terminal` flag (`WIR-10`) is `false` in this state, and `retryable` is `false`
(`API-51`) — the operation is not finished, and it is not the caller's to retry.

The payload purge (`ADR-0005`) happens **on entry** to `needs_reconciliation` rather than at a
terminal state, and that is an explicit privacy exception recorded here so a reader does not
find it contradictory.

**OPS-4** **AMENDED 2026-09-08 (`ADR-0017`) — there is no operator transition out of a terminal
state either.** There is no automatic transition out of a terminal state. A `failed` operation is
re-issued by its caller (`OPS-28`, `API-51`) or, where it is an attempt under an episode, by the
episode's `retry` (`OPS-48`, `API-64`) — in both cases a fresh operation, never this record moved
back to `queued`.

## Claiming

**OPS-47** **AMENDED 2026-09-08 (`ADR-0019`) — the supervisor is the guarantee, and the engine
checks at boot that it is alone.** The engine MUST run as exactly one process under an external
supervisor that retries startup under the deployment restart policy and never runs two.
For reconnect/restart limits, backoff and operator intervention during repeated database-related
startup failures, see `STO-55`. **That is a deployment obligation** (`OVR-19`).
Where two engines run, no write of the first commits once the second's startup pass has
committed a new `STO-59` generation (`OPS-50`); provider calls the first already licensed still
go out. `OPS-50` says "Where the values differ, the transaction MUST roll back". A supervisor guarantees it never *starts* two; it cannot guarantee the first is dead, so
a node cut off from its supervisor while it still reaches the provider is out of scope and is
the operator's to notice (`OVR-18`).

Before any claim the engine MUST take `STO-51`'s session-scoped advisory lock on a connection
outside the pool and hold it for its lifetime. Where the lock is refused it MUST retry for the
stated bound (`OVR-19`) and then exit non-zero having done no work; where the connection
carrying it is lost, the engine MUST, from the moment it detects the loss, log loudly that the
lock connection was lost, claim nothing more and begin no periodic pass, treat the loss as a
stop of every worker not already recording one, record each under `OPS-21` within its
Stop-record bound, subject to its exits, and then exit non-zero. The loss is not a later stop: a
record already pending when the loss is seen continues under its own Stop-record bound and
exits. **The lock is not a fence**: no write is guarded on it (the generation is, `OPS-50`),
holding it proves nothing about the past, and losing it invalidates nothing already written.
`OPS-50` says "MUST read `STO-59`'s row `FOR SHARE` as its first statement". It
answers one question, once, at boot — is somebody else already here — and a refusal is a
misconfigured deployment, which is how two engines actually happen.

*The withdrawn form guarded every engine write on an `engine_epoch` the claiming process had
stamped itself, so the term held by construction and could not fire; `ADR-0019` has the analysis.
A supervised restart is caught without it, by `OPS-15`'s startup pass and `STO-3`'s
`status = running` term. The restart window is the accepted outage, and it is alarmed (`OVR-18`).*

*Amended 2026-10-24 (`pv-buc`; panel r66e, `docs/research/panels-2026-10/r66/r66e/`; owner decisions “Yes, R (Recommended)” and “Adopt; one combined Run”; `ADR-0047`): amended lock-loss handling and added the generation-fence pointer.*
*Amended 2026-10-28 (`pv-oehp`; `ADR-0045`; `STO-55`).*

**OPS-5** **AMENDED 2026-09-08 (`ADR-0019`).** Claiming MUST be atomic: selecting the next
eligible operation and marking it `running` MUST happen in one indivisible step, which also
increments and returns the claim number (`OPS-6`). No claim carries a deadline; a `running`
operation stays claimed until it settles, defers under `OPS-8`, or the startup pass finds it
(`OPS-15`). The claiming step's transaction makes `OPS-50`'s generation check first. `OPS-50`
says "MUST read `STO-59`'s row `FOR SHARE` as its first statement".

*Amended 2026-10-24 (`pv-buc`; panel r66e, `docs/research/panels-2026-10/r66/r66e/`; owner decisions “Yes, R (Recommended)” and “Adopt; one combined Run”; `ADR-0047`): added the claiming transaction’s generation-check pointer.*

**OPS-6** **AMENDED 2026-09-12 (`ADR-0022`) — the counter is the claim number, and it is what
tells two executions of one operation apart.** The claim MUST select the oldest `queued` operation
whose availability time has passed. The claim MUST increment the operation's **claim number**
(`operations.claim_number`, `05-persistence.md`) in the same indivisible step and return it to the
worker that claimed it, and every write that worker makes to the operation MUST carry
`claim_number = mine` (`STO-3`). A claim the per-machine index refuses (`OPS-8`) never left
`queued` and does not advance the number. The selection MUST pass over a create in `OPS-15`'s startup
wait (*added 2026-12-20, `ADR-0057`*), so it never blocks the work queued behind it.

The case the term exists for, stated so it can be checked: execution A defers the operation
under `OPS-8`, its write commits and the reply is lost; execution B claims the row and the
number advances; A repeats its defer under `OPS-49`. Both rows read `running`, so the status
term passes, and the claim term is the only thing that refuses A's write. The value has a second
writer that is not the write being guarded — the later claim — which is what separates it from
the epoch `ADR-0019` deleted. **The number identifies a claim and nothing else**: it bounds
nothing, routes nothing, is not an attempt count — an operation is one attempt (`OPS-2`),
however many times it is claimed — and is not a fence against a second engine; that is
`OPS-50`'s generation check. `OPS-50` says "compare it for equality with the value the engine's own startup pass wrote" and "Where the values differ, the transaction MUST roll back". *Until 2026-09-12 the column was `attempts`, "Attempt count MUST be
incremented on claim", which read as a count of the thing `CONTEXT.md` calls an attempt while
`CNF-288` says a create has no second one by any path.*

*Amended 2026-10-24 (`pv-buc`; panel r66e, `docs/research/panels-2026-10/r66/r66e/`; owner decisions “Yes, R (Recommended)” and “Adopt; one combined Run”; `ADR-0047`): distinguished the claim number from the startup generation.*

## Per-machine serialization

**OPS-8** **AMENDED 2026-09-08 (`ADR-0016`) — the rule is a store constraint, not a lock.** At
most one `running` operation that is not yielded may name a machine at a time, enforced by
`STO-51`'s partial unique index over `operations(machine_id) WHERE status = 'running' AND
yielded_at IS NULL`. Concurrent install, power, delete, and refresh operations on one machine are
not merely wasteful, they are dangerous. A claim (`OPS-5`) that the index refuses because another
running operation holds the machine MUST return the operation to `queued` with a short delay
rather than fail it — the conflicting work will finish.

**One named, bounded phase runs with the machine released.** `RSC-41`'s import-and-poll works on an
image in the operator's catalogue and never on the machine; it is today the only such phase, and a
second needs a requirement naming it. The operation expresses it by setting
`operations.yielded_at` before the phase and clearing it after, and the clear is a conditional
write that the index refuses while another running operation holds the machine — in which case the
operation MUST defer with a short delay, as above. It MUST **re-validate** after re-acquiring
(`OPS-23`): the machine may have been installed, powered or cancelled in the gap, and an
exposure-reducing cancellation taking the machine during an import is the *intended* behaviour
(`CNF-266`). Any such phase MUST be bounded by a stated maximum (`RSC-41` states one).

**A defer is a worker write and a re-claim is a new claim** (added 2026-09-12, `ADR-0022`). The
defer — `running` back to `queued` with `available_at` advanced — is `STO-3`'s fifth guarded
write, on `(id, status = running, claim_number = mine)`, and where it affects no row the meaning is
"already deferred, or already claimed again"; the worker moves on, and does not exit as it would on
a settled-state write (`OPS-22`). The operation is then claimed again through `OPS-5` with a new
claim number, by whichever worker takes it. Clearing `yielded_at` after a phase that yielded the
machine is the *same* execution continuing and carries the same number.

*Why not simply hold it throughout: `PRV-13b` puts the deployment's worst-case operation hold
inside `wind_down_cost`, which sizes the reserve on **every machine in the fleet**, so an unbounded
provider import queue on one driver would raise the commitment every customer must post before
buying anything.*

## Classifying failures — the ambiguity rule

This is `OVR-5` made concrete.

For local successful settlement, see `DOM-8` (refresh) and `PRV-25` (reverse-DNS).
The failure classifier below begins "On failure"; a successful local settlement is not a
failure classification. Asynchronous surface: `API-7`; result bodies: `WIR-10`.
*Amended 2026-10-08 (`ADR-0034`).*

**OPS-11** On failure, the system MUST classify the error into `failed` or
`needs_reconciliation` using the operation kind and the error kind:

| Operation | Classification rule |
|---|---|
| refresh | Always `failed`. It is read-only; a failure changed nothing. *The row read "adopt, refresh" until `ADR-0020` withdrew adopt from v1.* |
| suspend_tenant | Never `needs_reconciliation`, and never `failed` as a whole. It is a parent whose per-machine children carry their own outcomes (`WIR-39`), and it settles `succeeded` once every child has either settled or **reached `needs_reconciliation`** — a child that reached that state counts as complete for the parent. `needs_reconciliation` is not itself settled (`OPS-3`); it is a state only evidence or an operator moves, so an unresolved child is a child-level fact, and blocking the parent on it would leave every suspended tenant's record permanently open. |
| rescue inventory | Same rows as `install`. It is **not** read-only in the relevant sense: it boots the machine into rescue, so an ambiguous failure can strand it there, and `PRV-22` makes an end-rescue failure always ambiguous. Classifying it with `refresh` would mark it `failed` while the machine sits in rescue. |
| install | `needs_reconciliation` for `network`, `timeout`, `provider`, `internal`, `conflict`, and `integrity` **once the write-started marker is set** (`OPS-45`). `failed` for the deterministic caller errors `invalid_request`, `not_found`, `unsupported`, `authentication` and `rate_limited` **where no rescue session was left open** (the paragraph below), **and for any failure at all while `OPS-45`'s two markers say the disk is untouched and no rescue session was left open** — including `integrity` before the connection, which is `RSC-3`'s host-key abort. An install that got further than that may have begun overwriting a disk, or may have left the machine in rescue; one that did neither, provably did neither. **`failed` past the write-started marker, where rescue exited cleanly, asserts that the install did not complete and nothing about the disk** (*2026-09-15, `pv-x8r`*): the deterministic caller kinds stay `failed` there because the engine knows what it did — an installer that rejected the layout it had begun partitioning for is a known outcome — and `needs_reconciliation` is the state for an outcome nobody knows (`CONTEXT.md`), whose only truthful verb here would be `abandoned`, which settles `failed` after a human looked. It does not mean `not_applied`, which `OPS-31` refuses there. What the disk holds is `OPS-45`'s marker's fact, rendered to the caller as `WIR-9a`'s `disk_effect`; the state does not carry it. |
| create | Any create failure the worker records before any step-9 request (before any per-order key upload or order request) MUST settle `failed`, whatever its kind. The boundary is the worker invoking the first step-9 per-order key upload or order call. It is the worker's position: this rule MUST NOT read `about_to_order_at`, nor any snapshot or cached copy of it. The settle write keeps the ordinary worker guard (`STO-3`; `OPS-6`: "every write that worker makes to the operation MUST carry `claim_number = mine`"), with no `about_to_order_at IS NULL` term. The error MUST keep its reported kind. For `network`, `timeout`, `internal`, `provider` with a 5xx or no upstream status, and a cut-off `conflict`, it MUST carry `retryable: true` on both the error and the operation view; a failure classified `failed` without this pre-step-9 rule keeps its stated `retryable`, except an order request that never left. An `OPS-21` cancellation of `execute` stays a cut-off `conflict`. The commitment is released in full under `LDG-32` ("A commitment MUST be closed, and its remaining amount released in full") and `LDG-39` ("**Never debited**; released with the commitment (`LDG-32`)"), with no setup-fee or first-unit debit. Settlement takes the `LDG-35` primitive, then follows `STO-3`: "The guarded status write precedes every money write in the transaction and short-circuits the rest". Where the create holds a resource-offer exclusion, it is freed under `STO-58`: "Its lifetime follows the winning create's outcome settlement". Before step 9 no provider mutation has been requested (`PRV-50`). From step 9 onward, including a key-upload failure or an order-call failure before any byte was sent: `needs_reconciliation` if the failure is *ambiguous*, otherwise `failed`; an order request that never left is not ambiguous, as stated below. |
| power, reverse-DNS, delete, release attachment | Subject to the goal-state success rule, any failure the worker records while `OPS-45`'s write-started marker is unset, where no rescue session was opened or the one opened was closed without error, MUST settle `failed`, whatever its kind (`OPS-45`, which owns the rule), unless the mutation is known to have been accepted (`details.accepted` is `true`). Otherwise `needs_reconciliation` if the failure is *ambiguous*, otherwise `failed`; a request that never left is not ambiguous, as stated below. A release is a delete of a smaller thing (`PRV-45`) and classifies exactly as one. |

*Amended 2026-10-17 (`pv-k4l`; panels r56 and r56b, `docs/research/panels-2026-10/r56/` and `docs/research/panels-2026-10/r56/r56b/`): the restart settlement is outside this classification; see `OPS-15`: "A create found `running` at startup with `about_to_order_at` null MUST be settled `failed`, on a restart only."*

*Amended 2026-10-18 (`pv-qga`; panel r57, `docs/research/panels-2026-10/r57/`; `ADR-0043`): the restart exception reads the null column on a restart; the create row instead classifies a failure recorded by the worker, by position. After step 8 is acknowledged and before step 9 begins, a recorded failure settles `failed` with the column set. A restart in that same window takes the ordinary path (`OPS-15`: "the engine MUST move every `running` operation to `needs_reconciliation`"), since the column is set.*

*Amended 2026-10-23 (`pv-9j6`; panel r64b; owner decision “Yes, settle failed (Recommended)”; `ADR-0046`): made the last row read the write-started marker for recorded failures below goal-state success and except known-accepted mutations, with ambiguity in the fallback branch.*

*Amended 2026-12-13 (`ADR-0050`): on a pay-first channel the accepted request is the unpaid order
(`PRV-51`), so every later failure, refusal or unpaid expiry is ambiguous under the create row as
it stands; `PRV-51`'s step 6 says when such a create may be resolved `absent`.*

**The table MUST be total, and seven kinds added later were missing.** `insufficient_balance`,
`not_activated`, `halted`, `gone`, `suspended`, — added 2026-09-02 — `ceiling_exceeded`
(`DOM-20`, `DOM-21`, `SEC-39`) and — added 2026-09-12 — `overloaded` (`STO-55`) are
**admission-only**: they are decided
before any driver call, they MUST NOT be emitted by a worker or a driver, and any pre-provider
occurrence classifies deterministically as `failed` for every operation kind. Nothing was
destroyed and nothing was ordered, so ambiguity cannot arise. Every kind in `DOM-17` MUST have a
defined classification for every operation kind. There is no implicit default, because the two possible defaults are both wrong:
defaulting to `failed` invites a caller to retry a mutation that may have happened, and
defaulting to `needs_reconciliation` pages a human for a typo. `CNF-31b` tests totality.

One case needs stating because two requirements appear to disagree. `PRV-22` says "Failure of end
rescue is *always* ambiguous". That does not conflict with the install row: an install whose
*rescue exit* fails has already done its work and reached the provider, so it is never a
deterministic caller error, and the install row classifies it `needs_reconciliation` regardless
of which error kind the driver reports. *Amended 2026-09-14: the same holds where the operation died
before reaching it. `OPS-45`'s second marker is one column, `false` for both, so the classification
cannot tell them apart, and the machine may be sitting in rescue either way — which is the fact the
marker records. The never-attempted exit was a third case until `RSC-18` was withdrawn, 2026-09-15.*

*Amended 2026-10-09 and 2026-10-10 (`ADR-0036`): `PRV-40` says to "refuse subsequent
creates on that account and channel before any provider call" and, for a queued
create closed at worker claim, to "settle the existing operation `failed`". These
are occurrences decided before provider acceptance, not an admission-only error
kind. `rate_limited` remains available to drivers and workers. See `API-7` for the
purchase-tail refusal.*

A failure is **ambiguous** when:

- the error kind is `network`, `timeout`, or `internal` — the request may have been
  received and acted on before the transport died — unless the request never left, as below; or
- the error kind is `conflict` *and* it arose from the worker being cut off mid-flight
  (`OPS-21`) rather than from a provider-reported state conflict; or
- the error kind is `provider` *and* the upstream status was 5xx, or no upstream status
  was recorded at all. A 4xx rejection of the mutating request itself means the provider did not
  accept that request; a 5xx means it may have acted and then failed to say so; or
- the operation's mutating request returned a 3xx response and the driver reports unknown
  acceptance (`details.accepted: null`, `PRV-5`), regardless of the mapped error kind; or
- the operation's mutating request was accepted by the provider (`details.accepted: true`,
  `PRV-5`), whatever the later error kind or status.

**Amended 2026-10-08 (`ADR-0035`): acceptance is an additional ambiguity condition for the
create row and the last row.** A later `rate_limited`, `not_found`, `authentication`, or provider 4xx error MUST NOT
classify that accepted mutation `failed`. The goal-state success rule below still takes
precedence. The refresh, parent, install/rescue-inventory and admission-only rows are unchanged;
pre-provider admission has no accepted mutation. Unknown acceptance follows `PRV-5`'s
"MUST report `details.accepted: null` with the mutating request's own failure mapped as above",
never an implicit default.

**Added 2026-12-28 (`ADR-0065`): a request that never left is not ambiguous.** On the create row from
step 9 on and on the last row, a failure of kind `network` or `timeout` whose driver error states
`details.never_sent: true` (`PRV-5`) MUST settle `failed`, with `retryable: true` on both the error
and the operation view. For a create, no order exists: the settlement releases the commitment in full
with no setup-fee or first-unit debit, as before step 9, and on a pay-first channel the same holds of
the unpaid order (`PRV-51`). `PRV-9` still owns a key the create uploaded. The engine MUST NOT infer
the statement from the error kind, the time spent or `details.accepted: false`; without it the failure
stays ambiguous. The statement changes nothing else: known acceptance, every other error kind, a
cut-off `conflict` and the install and rescue-inventory rows classify as they do without it. A lost
process states nothing, so `OPS-15` is unchanged, and `OPS-12` still forbids the system to repeat the
request by itself.

The accepted dated cancellation read-back (`PRV-13`) is an evidence read after a successful
mutating response. Failure of that read alone does not enter this failure classifier; the
settlement for the known accepted date belongs to `PRV-13`. `PRV-13c` says "A failed
post-order read of any kind, `rate_limited` included, MUST NOT enter `OPS-11`'s classifier and
MUST NOT change the create's settlement." *Amended 2026-10-14 (`ADR-0037`, Q31).*
This exception does not reclassify unknown acceptance or a later failure of the mutating
request. *Clarified 2026-10-11
(`ADR-0037`, Q22).*

**AMENDED 2026-08-31 — "a 4xx means the provider did not act" is false, and believing it strands a
customer's money.** For a **goal-state mutation** — delete, power on, power off, end rescue — a
provider may reject the request precisely *because the goal state already holds*, and that rejection
means the opposite of failure. Measured: `DELETE /v2/images/{id}` against a resource already deleted
returns `422 "Can not delete an already deleted image."` Classified `failed` under the sentence
above, a delete that succeeded is recorded as a failure, and `LDG-32` then never closes the
commitment — the customer's satoshis stay reserved against a resource that is gone.

**A provider rejection whose meaning is "already in the target state" MUST classify `succeeded`.**
Which specific codes carry that meaning is a provider fact, so the mapping belongs in the driver
(`PRV-5` already owns translating provider responses) and MUST be recorded in
`08-provider-notes.md`, pinned to codes rather than to message text, and re-verified when the
provider's API changes. This table states the rule; it does not enumerate anyone's error codes.

**OPS-12** The system MUST NOT automatically retry an operation that ended
`needs_reconciliation`, and MUST NOT automatically retry an ambiguous mutation under any
other name (no backoff loop, no "safe" re-poll that re-issues the mutation). The
`retryable` flag on an error is **normative guidance to callers** (`API-51`); what stays
prohibited is the *system* retrying on its own.

**Exactly three requests are excepted** (*two added 2026-12-24, `ADR-0059`; the third 2027-01-01,
`ADR-0066`*). The system MAY
automatically repeat a request whose outcome is unknown when it is:

1. the cancellation of an unsettled Lightning invoice (`LDG-20`), named by that invoice's exact
   identifier at the rail; or
2. the deletion of a temporary SSH key registration at a provider, named by the exact identifier
   the provider gave that registration, while `PRV-9` permits the deletion under its ownership
   rule. `PRV-9` says "A fingerprint names a public key, not a registration", so a deletion that
   names a key by its fingerprint MUST NOT be repeated; or
3. the rescue activation, the reset and the installation that `OPS-52` performs on the server its own
   create bought, before that create settled.

A repeat MUST be the same kind of request naming the same identifier. None of them can buy or
spend, and a repeat leaves the same state as one request. **The list is closed**: every other
ambiguous mutation, creates and machine deletions included, stays under the prohibition above.

**OPS-13** When a mutation's outcome is unknown, the surviving evidence MUST be preserved
and pointed at: the error details MUST record what was attempted, any provider-side
identifiers that were created (transaction ids, key fingerprints, action ids), and — where a
recovery credential was retained — that it was (`RSC-19`; the file is named by the operation id, so
no location is recorded, and `STO-50`'s closed summary needs no row for one).

**For a create, what survives MUST include the offer snapshot** — the `offer_id` and the offer's
`install_strategies` as they stood when the request was accepted — carried in `request_summary`
(`05-persistence.md`), which outlives the purge. The machine's own copy of that list is what the
install gate reads (`WIR-30`), and an ambiguous create has **no machine row yet** to hold it while
`ADR-0005` deletes the payload on entry to `needs_reconciliation` (`OPS-2`). Without the snapshot a
create later resolved-observed attaches a machine whose install eligibility can be reconstructed
from nothing the system still holds: the offer is a live listing that may have been re-priced,
changed or withdrawn in the meantime (`DOM-9`), which is the same reason the gate reads the copy
rather than the offer. It is terms, not secrets, so it survives the purge exactly as the provider
account does — and it is retained as **evidence**, not as a comparison field.

**One snapshot, because there is one attempt** (`ADR-0014`, `ADR-0017`). `request_summary` carries
the create's correlator, its offer snapshot, its at-cost setup fee and its prepaid first unit
(`LDG-67`, `05-persistence.md`; the unit since 2026-10-08, `ADR-0033`), and resolution reads them
without choosing.

*Withdrawn 2026-09-05, and the two sentences are kept verbatim because `F36` quotes them and a
finding whose quotes resolve to nothing is worthless. They read: "`request_summary` holds a list
aligned one-to-one with `correlator_value`", and "Resolution uses the entry of the attempt **whose
correlator matched**". The machinery existed because a second order could be placed under the same
operation, under whatever terms were live then, so the order that finally turned up might be the
first attempt's and resolution would otherwise copy the wrong `install_strategies` onto the machine
— a safety gate — or debit a setup fee the provider never charged for that order. `F36` is the
finding that the selection rule had no discriminator wherever the correlator was the operation UUID.
`ADR-0014` removed the second order instead of repairing the selection.*

## Interrupted workers

With one writer (`OPS-47`), an operation found `running` at engine startup was interrupted, and its
provider call may be uncertain; the exceptions below name the rows that take a different startup path.

**OPS-15** **AMENDED 2026-09-08 (`ADR-0016`) — the startup pass is the sweep.** Subject to the
exceptions below, at startup, before any claim, the engine MUST move every `running` operation
to `needs_reconciliation` — after the generation advance below no earlier engine's write commits
(`OPS-50`), so any `running` row at startup is interrupted — guarded on `(id, status = running)`
(`STO-3`), and MUST log the count it found. `OPS-50` says "MUST read `STO-59`'s row `FOR SHARE`
as its first statement, compare it for equality with the value the engine's own startup pass
wrote" and "Where the values differ, the transaction MUST roll back". It MUST NOT move them back to `queued`: a crashed
worker is exactly the case where the provider may have acted and nobody recorded it. No periodic
pass is needed; nothing but a restart can leave a `running` row with no worker behind it.

The engine's first write transaction after taking `STO-51`'s lock MUST contain only the
replacement of `STO-59`'s startup generation (`OPS-50`'s exception). `OPS-50` says "Except for `OPS-15`'s generation-advance transaction". Its commit MUST be
acknowledged before the engine begins any other write transaction, the remainder of the pass, or
any worker or periodic component. The engine makes no write before that transaction. Its
replacing statement MUST run with `statement_timeout` and `lock_timeout` both set to `OVR-19`'s
Startup-lock wait bound. That statement waits on every open `FOR SHARE` of the row (`OPS-50`),
so every earlier engine's write either committed before it, and is swept here, or is refused
after it. On that timeout or any store error, including a lost reply on its commit, the engine
MUST log loudly and exit non-zero having claimed nothing; this exit is not `OPS-49`'s retry,
which covers workers and periodic components. **Liveness:** a `SyncRep` holder (`STO-7`: "A
standby wait has no server-side timeout"), or share holders that keep turning over, can hold the
advance until that exit, which `OVR-18` alarms; the supervisor's restart is the retry.
`OPS-49` says "Where a store call by a worker, or by a periodic component running in the engine
process (`OVR-17`), errors or times out". `OPS-50` says "hold that lock until it commits" and
"Where the values differ, the transaction MUST roll back". `OVR-18` says "its startup exit on
the generation advance's timeout (`OPS-15`)".

**After a restore the premise fails, and `queued` rows are the danger** (added 2026-09-12,
`ADR-0023`). "Any `running` row at startup is interrupted" is true after a crash and false after a
restore, where the row may have settled at the provider inside the lost interval — and a `queued`
row, which this pass never inspects, may already have run. So on a restore (`STO-54`) the pass
additionally moves every `queued` create, install and rescue inventory to `needs_reconciliation`
while `STO-54`'s step (2) is unmarked, guarded on `(id, status = queued)`, with an `internal`
error naming the restore: a repeat is a second order, a second disk write or a second boot into
rescue, and `OPS-27` establishes what
happened rather than doing it again. The goal-state kinds — delete, power, end-rescue, release
attachment, reverse DNS — stay `queued` and re-run, because `OPS-11` classifies "already in the
target state" as `succeeded`. And the `suspend_tenant` exception below does not fire on a restore while `STO-54`'s freeze holds it off:
a parent found `running`, or found `queued` and unsettled — which is where `OPS-49`'s deferred
parent sits, and the likelier state at any backup instant — waits for operator confirmation and is
not claimed, since the fan-out it would resume may have been reversed inside the interval. Once that freeze has lifted for the exception, a parent found `running` is returned to `queued` with no second confirmation.

**What puts the pass on that branch is a record, not an operator's knowledge** (added 2026-09-20,
`ADR-0023`). `STO-54` says "a process that starts while a restore record is open is continuing that
incident, not restarting", so the successor of a process that died inside the procedure takes the
restore branch, with the rest of the procedure it inherits. *Until then the branch had no
predicate: a crash between the restore landing and this pass left the successor reading the
paragraph above, which is the naive boot `ADR-0023` is written against.*
**The pass over `running` rows runs at every startup, the record open
or not.** `OPS-5` says a `running` operation "stays claimed until it settles, defers under `OPS-8`, or the
startup pass finds it (`OPS-15`)", and a dead worker does neither of the first two. A marked step (2) keeps only
its own work from running again (`STO-54`). While the record is open the create exception stays off, so a
create found `running` goes to `needs_reconciliation`, and a `suspend_tenant` parent follows the restore rule
above.

For marker provenance and its wire rendering, see `STO-54` and `WIR-9a`.

`Provisiond.RestoreIndependent.original_skipped_pass_blocks`,
`Provisiond.RestoreIndependent.both_guards_sweep_and_progress`,
`Provisiond.RestoreIndependent.skipped_pass_required_claim_blocks`,
`Provisiond.RestoreIndependent.pass_only_sweeps_and_progresses`,
`Provisiond.RestoreIndependent.neither_guard_strands_and_progresses`.

**A `refresh` found `running` at startup MUST be settled `failed`** — the same guarded write as
above (`STO-3`), with an `internal` error naming the restart, the nearest of `DOM-17`'s kinds —
and not moved to `needs_reconciliation`: it is read-only (`OPS-11`), so there is
nothing the provider may have done that nobody recorded, and `WIR-35`'s resolve verbs refuse it
by kind. *Added 2026-09-08 (`ADR-0020`): until then this pass sent an interrupted refresh to a
state whose only exits refused it.*

**A create found `running` at startup with `about_to_order_at` null MUST be settled `failed`, on a
restart only.** Where no error is recorded, it MUST carry an `internal` error naming the restart,
with `retryable: true` on both the error and the operation view. An error already recorded stays:
`OPS-16` says the sweeper "fills in an error only where none exists". The operation view's
`retryable` MUST then equal that error's. This is not an `OPS-11` classification: `OPS-45` says
"an operation interrupted rather than classified is `OPS-15`'s". Such a create made no provider mutation and is not ambiguous; it never enters
`needs_reconciliation` and runs no resolution or correlator matching.

For each such row the pass MUST take the tenant's `LDG-35` primitive, then perform the conditional
status write guarded on `(id, status = running, kind = create, about_to_order_at IS NULL)`, then the
money writes, all in one transaction per row. The null test MUST be inside that write, never a
preceding read. Only if the status write affects a row MUST the same transaction close and release
the commitment in full — `LDG-32`'s "the create fails deterministically" — under `LDG-39`'s
"Deterministic rejection before acceptance" row, never debited, and free the resource-offer
exclusion (`STO-58`). If the conditional status write affects no row, the ordinary `(id, status =
running)` write still moves a still-running create to `needs_reconciliation`; a set column takes
that ordinary path. The pass writes neither `about_to_order_at` nor the markers.

Whichever of this null-guarded status write and the live step-8 write commits first, the other's
guard affects no row. This describes their predicates; an earlier engine's step-8 write cannot
commit once the pass has advanced the generation (`OPS-50`). `OPS-47` says "The lock is not a
fence". `OPS-50` says "Where the values differ, the transaction MUST roll back". The exception MUST NOT run periodically. **It does not fire while a restore record is
open** (`STO-54`, `STO-56`). A restore can lose the column's committed write while the provider
holds the order. This restriction lasts for the whole open incident, independently of the
freeze's end.

*Amended 2026-10-17 (`pv-k4l`; panels r56 and r56b, `docs/research/panels-2026-10/r56/` and
`docs/research/panels-2026-10/r56/r56b/`): added the null-only create restart exception; `ADR-0042`
amends `ADR-0016`. The interrupted-worker introduction allows for each exception's startup path.
PR #7's review scoped the restart error to a create with none recorded.*

**`suspend_tenant` is another exception, and on a restart it MUST NOT require an operator.** A
`suspend_tenant` parent (`API-58`) found `running` at startup MUST be returned to `queued` and
re-claimed like any other queued work, resuming its fan-out from wherever it stopped — *on a restart, and on a restore once `STO-54`'s freeze has lifted for the exception; until then it waits, above (`STO-54`)*. It mutates no
provider itself — its per-machine children do, and each child is an ordinary operation the rules
above already govern — so a crashed parent leaves nothing ambiguous to establish, and the re-sweep
is idempotent by `OPS-39`'s dedup: an open episode per machine and key (`STO-52`) makes a repeated
pass enqueue nothing twice. Routing the parent to `needs_reconciliation` instead would contradict
`OPS-11`'s `suspend_tenant` row and would leave a suspended tenant's fleet running, and billing,
until a human noticed — which is exactly what `SEC-45`'s one-action termination MUST NOT depend on.
*Amended 2026-10-23 (`pv-s4m`; panel r63, `docs/research/panels-2026-10/r63/`; owner decisions Q1 “I think we should just suppose synchronous replication”; `ADR-0045`): removed the promoted-asynchronous-standby exclusion from the create restart exception.*
*Amended 2026-10-23 (`pv-n98`; panel r63, r63c’s Form F′, `docs/research/panels-2026-10/r63/`; owner decision Q2 “Clean up every startup (Recommended)”): separated the per-startup running-row pass from step (2)’s mark and bounded the parent wait by the exception’s freeze.*

*Amended 2026-10-24 (`pv-buc`; panel r66e, `docs/research/panels-2026-10/r66/r66e/`; owner decisions “Yes, R (Recommended)” and “Adopt; one combined Run”; `ADR-0047`): added the startup advance and amended the sweep’s ordering.*

**Each provider account converges before a create on it is claimed** (added 2026-12-20,
`ADR-0057`). After the pass above and any step of `STO-54`'s that precedes the first claim, the
engine MUST begin `OPS-27`'s resolution sweep and one `OPS-32` pass on every configured provider
account neither recorded `terminated` (`STO-47`) nor under `PRV-41`'s authentication stop, without
first waiting out either sweep's interval. Until an `OPS-32` pass that this process began has
completed on an account, the engine MUST NOT claim a create naming that account. This is the
**startup wait**.

- **What ends it.** A complete pass, in `OPS-32`'s sense. A pass that fails or yields to
  `rate_limited` ends nothing, and the next one comes when `OPS-32`'s own interval and throttle
  rules bring it. Under `PRV-41`'s authentication stop none does until the operator clears the
  stop. The wait is not for a deletion the pass licenses, nor for an operation to leave
  `needs_reconciliation`.
- **What waits.** Creates naming that account, and nothing else. Creates on other accounts, every
  other kind of operation and every periodic component proceed as their own rules allow.
- **What the caller sees.** An ordinary `queued` operation. The create is never claimed while it
  waits, so its claim number and availability time do not move and its commitment stays open.
  Two administrative writes still settle it `failed` and release that commitment. One is its tenant's
  suspension (`API-58`'s step (4)). The other is its account's recorded termination: `API-63` says
  "transition every `queued`, never-claimed create naming that account straight to `failed`". The
  wait adds no deadline. When it ends, the claim makes every check `OPS-43`
  orders, against the price and status of that moment.
- **What it does not replace.** A completed pass clears the startup wait and no other condition.
  `PRV-51` still governs payment, `OVR-20` pilot admission, `STO-54` a restore, and `OPS-50` with
  `PRV-51`'s steps 5 and 6 an invoice a restart interrupted. `OVR-20` says "a create still queued
  and unclaimed is refused at its claim", and that claim comes after the wait. `STO-54`'s procedure
  does not wait for a pass. Its first pass, once complete, ends the wait, which needs the account
  listed in full and no absence recorded. That pass still records no absence, and the second pass
  and its effective window stand.
- **Whose pass counts.** The wait is this process's memory, not a column: every start begins with
  every account waiting, and a pass by an earlier or superseded engine ends nothing here. `OPS-47`
  and `OPS-50` govern these passes as they govern any other.

**The startup summary.** It leaves out an account already recorded `terminated` when these passes
are scheduled. On every other account the first pass has **ended** when it completes, when it stops
with the `DOM-17` error kind it met, when `PRV-41`'s authentication stop skips it, which is reported
as `authentication`, or when the account's recorded termination stops it. Once all have ended, the
engine MUST log one summary of what needs a person, as it logs the count above, once per start. It
MUST read the store for it in one transaction that makes `OPS-50`'s generation check, and MUST
complete the event's append to the local log while that transaction still holds the check's lock.
The append MUST be bounded and MUST wait for no remote delivery and no other store transaction. Once
it completes, the engine MUST remember that for this start before any further store call, and a
repeat under `OPS-49` MUST NOT append the event again. A successor's generation advance waits on
that lock, so no engine logs a summary once it is superseded. The event lists, and says "none" for
each that is empty:

1. every operation in `needs_reconciliation`: its identifier and kind;
2. every resource those passes reported because the store records no owner for it (`OPS-32`,
   `PRV-9`): its provider account, its resource kind and the provider's identifier for it, where that
   is an opaque identifier distinct from the resource's name, its tag and a key's fingerprint.
   Otherwise the entry is a count by provider account and resource kind;
3. every open `rate_outage` row (`STO-37`), the one deficiency cause with an open state: its
   identifier, subject kind and subject identifier;
4. every unsettled pay-first create whose `STO-61` record holds a payable invoice and no provider
   payment, and whose provider account now has `internal_pilot` off: its operation identifier, as an
   invoice that needs the payer's review (`OVR-20`). It does not say that an authorization was given
   or suspended, or that no payment is in flight: `PRV-51` says "The operator retains the
   authorization and payment evidence outside the engine";
5. every ordering channel whose `STO-58` closure has not ended: its provider account, the channel and
   the closure's end;
6. every provider account not recorded `terminated` whose creates still wait, read from this
   process's memory: the account and the error kind its first pass ended with;
7. in the field `meter_quarantines`, every subject quarantined under `LDG-72`
   (`machines.meter_quarantined` or `machine_attachments.meter_quarantined` is `true`,
   `05-persistence.md`): its subject kind (`machine` or `attachment`) and subject identifier, or
   `"none"` when no subject is quarantined;
8. in the field `solvency_halt`, whether a solvency halt (`LDG-20`, `LDG-40`) is in force
   (`funding_health.solvency_halt` is `true`, `05-persistence.md`): `"solvency"` while halted, or
   `"none"` when not halted. The field is present either way.

The event carries these fields and no others. It reports
only: it changes no state, settles nothing and ends no wait.

**OPS-16** The sweeper MUST NOT overwrite an error already recorded on the operation; it
fills in an error only where none exists. It writes neither of `OPS-45`'s markers, which are facts
about an execution the pass is not (*"marker" here read as that word until 2026-09-16; `OPS-45`
minted it as a term after this sentence was written*).

## Resolving `needs_reconciliation`

Until this section existed, `needs_reconciliation` was a terminal state with no
exit and `OPS-25` retained its records "until an operator resolves them" through a mechanism
that did not exist.

The cost of leaving one unresolved is no longer merely operational. A create places a commitment on
the customer's balance; while the operation sits unresolved, **those satoshis are frozen** — not
spendable, not returned. Resolution latency is money the customer cannot use.

### Resolving an ambiguous outcome

```mermaid
flowchart TD
    A["Operation reached<br/>needs_reconciliation"] --> B{"Is it a create?"}

    B -- "no" --> C["external_id is known.<br/>Read provider evidence, PRV-29"]
    C --> C1{"Strongest source available?"}
    C1 -- "write path says<br/>goal state holds" --> DONE1["succeeded<br/>OPS-11 goal-state row"]
    C1 -- "mutation history<br/>for this id" --> DONE2["settle on the action record"]
    C1 -- "resource read only" --> C2{"Has PRV-36's visibility<br/>window elapsed?"}
    C2 -- "no" --> WAIT["Not evidence.<br/>Stay pending, do not read again yet"]
    C2 -- "yes, still present" --> NOTAPPLIED["not applied, except a pay-first<br/>delete with a lost reply, PRV-13"]
    C2 -- "post-mutation state seen" --> DONE3["applied.<br/>Never reverted by a later read"]

    B -- "yes" --> D["Search the correlator on<br/>EVERY ordering channel, PRV-38.<br/>Union over channels"]
    D --> E{"How many resources?"}

    E -- "exactly one" --> V{"Direct read, OPS-27 / PRV-36"}
    V -- "present with required<br/>settlement evidence" --> F["Resolved-observed"]
    V -- "present without required<br/>pay-first settlement evidence" --> M
    V -- "not_found inside window<br/>or failed read" --> WAIT
    V -- "not_found past<br/>visibility window,<br/>no unpaid pay-first order" --> K
    V -- "not_found past<br/>visibility window,<br/>unpaid pay-first order, PRV-51" --> M
    F --> F1{"Was the commitment<br/>already released by OPS-33?"}
    F1 -- "no" --> G["Attach. It becomes the<br/>machine's running commitment"]
    F1 -- "yes" --> H["OPS-36: attach, then route<br/>straight to exhaustion"]
    H --> H1{"Rate available (LDG-40) AND<br/>available covers wind-down floor?"}
    H1 -- "yes" --> H2["Open a wind-down commitment"]
    H1 -- "no" --> H3["No commitment at all.<br/>LDG-66 operator deficiency"]
    H2 --> I["Enqueue the cleanup cancellation<br/>in the SAME transaction"]
    H3 --> I
    I --> J["Tenant may still extend-runway subject to LDG-40<br/>LDG-62, until OPS-42's fence"]

    E -- "zero, matched order<br/>still in progress, OPS-33" --> WAIT
    E -- "zero, no in-progress match,<br/>authoritative, past the negative window,<br/>no unpaid pay-first order" --> K["Resolved-absent.<br/>Close and release in full"]
    E -- "zero, no in-progress match,<br/>authoritative, past the negative window,<br/>unpaid pay-first order, PRV-51" --> M
    E -- "zero, no in-progress match,<br/>window not elapsed" --> WAIT
    E -- "more than one" --> L["Duplicate. MUST NOT auto-attach either.<br/>OPS-38, operator remediates"]
    E -- "cannot be made<br/>authoritative" --> M["Unresolved. OPS-31's verbs<br/>are the only road"]

    L --> N["Commitment released per OPS-33"]
    M --> N

    G --> DONE4["succeeded"]

    style WAIT fill:#fff3cd,stroke:#856404
    style L fill:#f8d7da,stroke:#721c24
    style M fill:#f8d7da,stroke:#721c24
    style H3 fill:#f8d7da,stroke:#721c24
```

**The red boxes are where a human is required or the operator absorbs a loss; the amber one is the
answer that is easiest to get wrong.** `OPS-29` forbids closing any of them by guessing: two of a
tenant's own concurrent creates can look identical, and attaching the wrong machine hands one
customer another's physical server.

**OPS-27** **AMENDED 2026-09-08 (`ADR-0017`) — one correlator, searched on every channel.** The
system MUST attempt automatic resolution before asking a human.
The engine's resolution sweep covers both create and non-create resolution-pending operations.
For a non-create, dispatch the evidence path in PRV-29 and PRV-36, with OPS-45's marker limits,
OPS-3's resolution transitions, STO-3's resolution guard and OPS-31's operator fallback; the
correlator search and outcome table below apply to create only. Use OVR-19's resolution-read
cadence. OPS-28 says "Automatic resolution MUST be restricted to searching and MUST NOT mutate."
Resolution searches the provider
for the operation's correlator (`PRV-26`, `PRV-27`) on **every ordering channel the driver
reaches** (`PRV-38`), takes the union of what those searches return, and reaches one of the four
outcomes below:

A create with an included installation reaches the first row below only after its system was seen to
start; `OPS-52` owns the rule and the engine's work until then.

Before settle-time success or resolution `observed` on a pay-first channel, the system MUST
apply `PRV-51`'s **Customer settlement** rule.

The second row below never applies by itself to a pay-first create that the provider's record does
not show paid, neither on an empty search nor on a direct read (*added 2026-12-28, `ADR-0063`*).
`PRV-51` says "Only an operator resolves such a create `absent`", so that create stays unresolved
here and goes to an operator (`OPS-31`).

| Finding | Resolution | Effect on the commitment |
|---|---|---|
| Exactly one resource across every channel, confirmed and with the required settlement evidence | **Resolved-observed.** Attach it and complete the operation as though it had succeeded. | Becomes the machine's running commitment (`OPS-36` where it was already released) |
| The provider's search is authoritative and returns nothing on any channel, and the negative window has elapsed — or a matched resource is read directly and is gone, past `PRV-36`'s window | **Resolved-absent.** No resource exists to attach — *"the mutation did not happen" until 2026-09-05, which the matched-and-gone case falsifies: the order landed and left nothing* | Closed and released in full (`LDG-32`); a charged fee per `LDG-39`'s absent row |
| More than one resource across every channel | **Unresolved — duplicate.** MUST NOT auto-attach either. Surface both for operator remediation (`OPS-38`). | Released per `OPS-33`; the duplicate is operator cost |
| Any one of the searches cannot be made authoritative — the provider cannot filter, the listing window has expired, or no verified correlator exists for the operation's ordering channel (`PRV-33`) — or a confirmed pay-first match lacks settlement evidence | **Unresolved.** Escalate to an operator (`OPS-31`, `WIR-35`). | Released per `OPS-33`, which applies here too |

**Amended 2026-10-09 (`ADR-0040`): a lost-reply auction create uses the per-order fingerprint search across every ordering channel. The matched transaction supplies its delivered `server_number` for the confirming read. Offer-number equality is not assumed; an offer-number `not_found` cannot establish absence and a positive offer-number read alone cannot attribute the machine to this order.**

**A correlator match is proof that an order landed, not that the resource exists, and the first
row MUST be confirmed by a direct read before it attaches anything.** `08-provider-notes.md`
records, from a live order, that Hetzner Robot's transaction "still" reports `status: "ready",
server_number: N` after the server is gone — "the listing outlives the machine". So resolution
MUST follow a match with *get machine* (`PRV-12`) on the matched `external_id`. Where that read
finds the machine and the required settlement evidence is complete, the first row applies.
**Where it returns `not_found` inside `PRV-36`'s
visibility window, the operation stays unresolved and resolution retries on its next pass** — a
Robot order reports `ready` with a server number before the server API lists the machine, and a
read inside that window is not evidence of absence. **Where it returns `not_found` past the
window, the operation resolves *absent* (except an unpaid pay-first create, below) — the second
row's outcome, reached without waiting for
`OPS-33`'s negative window, because a direct read past the visibility window is authoritative
where a listing was not**: no machine is attached and the commitment is released in full — with one addition to `LDG-39`, that a setup fee or prepaid first unit (*the unit since 2026-10-08,
`ADR-0033`*) the provider's own transaction shows was charged becomes the deficiency `LDG-39`'s
absent row names for it rather than being pretended away.
**That read does not resolve a pay-first create that the provider's record does not show paid**
(*added 2026-12-28, `ADR-0063`*): the create stays unresolved and goes to an operator, as stated
before the table, and the read is evidence for that operator. `OPS-33` still releases the commitment
on its own terms.
*Added 2026-09-05, and corrected the same day: a first form invented an "accepted-but-gone"
outcome, which had no value in `WIR-35`'s closed `resolution` set, no settled status, no `LDG-39`
row, and ignored the visibility window — so the ordinary Robot create resolved as gone and came
back as an `OPS-36` late attach carrying a wind-down deficiency. Without the read at all,
reconciliation attached, metered and fee-settled a ghost.*

**A create MUST NOT settle `succeeded` on the strength of the reply in hand alone.** Before the
terminal write the system MUST search the correlator across every ordering channel the driver
reaches (`PRV-38`) and MUST settle `succeeded` only where that search yields exactly one
resource, confirmed by the direct read above, with the required settlement evidence.
**After acceptance, missing pay-first settlement evidence, zero or many resources, a
failed search, or any non-authoritative search MUST leave the create in `needs_reconciliation`**;
a failed confirming read likewise cannot establish success or settle-time absence. Later
resolution follows the rows above. A create settles exactly one machine, so **more** than one is
`OPS-38`'s many-case: it
MUST NOT auto-attach either, and it goes to an operator (`OPS-31`), never to `succeeded`. An order
that lands *after* the search was taken is beyond what any settle-time search can see, and
`OPS-32`'s account sweep is the backstop for it. *Until 2026-09-05 the search was over several
attempts' correlators; `ADR-0014` removed the second attempt, and what has to be searched is
several channels, which `PRV-38` found was never covered.*

*Amended 2026-10-08 (`ADR-0035`): the settle-time outcomes above include every unsuccessful
search after acceptance. A matched order still in progress stays unresolved; `OPS-33` owns the
negative-window qualification.*

**A create whose order landed MUST be recorded in one transaction**, in the manner of `LDG-11`.
This is one rule with **three entry points** — successful settle-time verification after the
provider **accepting the order in its reply**,
`OPS-27` **resolving-observed** a create whose reply was lost, and `OPS-36`'s **late attach** of a
machine whose commitment `OPS-33` had already released — because each writes a set of effects a
partial commit of which is unrepairable. Those effects are: the terminal write on
the operation (`STO-19`'s write-once columns), the machine row, the **settlement of the setup fee
and of the prepaid first unit** (`ADR-0033`, 2026-10-08) — each a debit where a commitment is still
open, each an `LDG-66` operator deficiency where `OPS-33` has released it (`LDG-39`, amended
2026-09-02; neither is ever taken from available balance) — the clearing of any parked `LDG-67`
record, and the commitment decrement where a commitment
is still open (`LDG-31`). They MUST commit together, under `LDG-35`'s per-tenant serialization
because the debit reads the balance. **The late-attach entry point carries three further effects,
and they commit in that same transaction**: the attach itself; *either* the wind-down commitment
*or* the `LDG-66` operator deficiency, using `OPS-36` and `LDG-40` for the branch decision,
never neither and never both; and the enqueue of the cleanup cancellation, which opens the
machine's `delete` episode as it goes (`OPS-39`, `OPS-48`). A partial commit leaves a state
nothing in the record can repair: a machine whose fee is still parked bills that setup a second
time when the obligation is next read, a debit without the machine row charges a customer for a
machine no tenant owns, a machine row without its debit runs a create nobody paid for, and an
attach whose cancellation never reached the queue is an unfunded machine billing with nothing
scheduled to stop it.

*Amended 2026-10-14 (`ADR-0037`, Q31).*
*Amended 2026-10-15 (`pv-sgj`): the landed-order transaction's placement sentence gained its MUST keyword.*
*Amended 2026-10-15 (`ADR-0037`, Q34).*
At every entry point to the landed-order transaction above, that transaction MUST include
the column write with the machine row: `PRV-13c` says "The landed-order transaction MUST write the date of a successful read the committing pass holds, otherwise null, in `machines.earliest_cancellation_date` with the machine row".
`PRV-13c` says "The system MUST record the date of the committing pass's successful post-order read in `machines.earliest_cancellation_date`", "An accepted cancellation's response (`PRV-13`) that carries the per-machine date MUST supply it to that column" and "After the committing pass's failed post-order read, the column MUST remain null until such a response supplies the date".
`PRV-13c` says "once, when the create settles, after `OPS-27`'s confirming read".

*Amended 2026-10-04 (`pv-gip.27`, J1): the flowchart and atomic attach include `LDG-40`'s
no-rate branch, "open no commitment, regardless of available balance". Verification: `CNF-308`.*

**Where the machine's tenant is suspended at the moment of the attach, that same transaction also
enqueues a system cancellation** — `requested_by: system`, `system_reason: tenant_suspended`, under
the machine's `delete` episode, opening it or adding the reason to an episode this same transaction
opened (`OPS-39`, `OPS-48`) — the identical mechanism `API-58` step (3) uses on the fan-out and the
identical attach-then-route shape as `OPS-36`. This applies at **all three** entry points. It is needed
because `API-58`'s re-sweep stops once a pass finds no un-cancelled machine, and a create that has
not yet produced a machine passes that test: the parent settles `succeeded` — counting a
`needs_reconciliation` child as complete — and no later pass will ever look again. Without it, a
create resolving *observed* after that settlement attaches a funded, billing machine to a suspended
tenant and runs its whole runway, which is precisely the outcome `SEC-45`'s one-action suspension
must not depend on a human noticing. `OPS-36`'s attach-then-cancel does not cover it: that branch fires only
where `OPS-33` had already released the commitment, and here the commitment is still open and
becomes the machine's running commitment.

**OPS-36** **A correlator match may arrive after `OPS-33` released the commitment and the tenant
spent the balance.** The specification previously had no branch for this and the three available
readings each broke something: attaching unfunded contradicts `ADR-0002`, re-committing
contradicts `LDG-10`, and cancelling contradicts row 1's instruction to attach.

The rule is: **attach the machine, then immediately route it through the exhaustion path**
(`LDG-13`). Attach, because the machine exists and belongs to that tenant and pretending
otherwise creates an orphan the operator pays for. Then cancel, because it has no funding and
`ADR-0002` admits no unfunded machine.

**AMENDED 2026-08-13: the system MUST NOT open a fresh commitment sized to keep the machine
running.** Funding the *cancel* is different in kind and is required — an unfunded cancel is a
machine the operator pays for indefinitely — and it is bounded by the wind-down floor, which is
the smallest amount that ends the exposure rather than any amount that continues it. The
withdrawn sentence said "if the tenant's balance can fund a fresh commitment, the machine
survives" — which is an automatic seizure of available balance the customer may have already
re-planned, sized from a `runway_seconds` the payload purge deleted, ignoring the
`max_commitment_sats` cap the original create may have set. That is precisely the surface
`ADR-0011` abolished, reappearing through reconciliation.

**The wind-down floor is tested against available balance with the setup fee — and the prepaid
first unit, of which `LDG-39` says "Where a row names the fee it names the unit as well" — taken
out of the question** (amended 2026-09-02; the unit added 2026-10-08, `ADR-0033`). `LDG-39` used to debit the late fee from available on this same
branch, which left "does available cover the floor" with two defensible answers and no rule: with
100 sats available, a 70-sat fee and a 70-sat floor, fee-first charges 70 and makes the whole
wind-down an operator loss, while reserve-first ultimately charges the customer 100 — both preserve
`LDG-10` and the set chose neither. Neither the fee nor the unit is debited to the customer once
`OPS-33` has released the commitment; each is an operator deficiency (`LDG-39`, `LDG-66`). **So there is one
number to test and one order to test it in**, and the ordering question dissolves rather than being
answered.

The machine is attached. *Amended 2026-10-04 (`pv-gip.27`): with no currency rate, use
`LDG-40`'s late-attach row.* Where a rate exists and available balance covers the wind-down floor, a commitment of that
size is opened; **where it does not, no commitment is opened at all** and the wind-down is carried
as an operator deficiency (`LDG-66`) — a commitment the balance cannot fund is not a commitment,
and `LDG-10` forbids pretending otherwise. The branch's own
premise is that the tenant spent the balance, so on the common input available is *below* the
floor and `LDG-10` forbids driving it negative. Naming only the commitment left a builder choosing
between two MUSTs with no rule for the remainder. The machine is then routed into exhaustion
immediately (`requested_by: system`,
`system_reason: late_attach_cleanup`); the attach, the commitment-or-deficiency and that enqueue
commit together, under the atomicity rule stated above. **Survival requires a caller action**: the
tenant may
`extend-runway` (`LDG-62`), subject to `LDG-40`'s outage halt, against the attached machine
**before the cleanup cancellation this transaction enqueued has written `OPS-42`'s fence** (`OPS-41`), which is an explicit, capped,
idempotent authorization rather than an inference about what it would have wanted. *"Before the
exhaustion sweep reaches it" was the withdrawn wording, and it described a race against something
that had already happened: the delete is enqueued here, in this same transaction, so there is no
later sweep to beat. `OPS-41`'s re-check under `OPS-42`'s fence is what makes the deadline real and
what makes this survival path work at all.* **A better rate is no caller action** (*added 2027-01-02*): a commitment this
requirement opened reserves the end of the exposure and buys no runway. Until an `LDG-62` extension raises it, every re-derivation of that
machine's `runway_until` (`LDG-33`) MUST take its `reserved_sats` as no more than the wind-down floor at the current rate,
so a rate that made the wind-down cheaper puts no date in the future, and `OPS-41`'s re-check does not stop the cleanup for it.
From the extension on, the commitment counts in full. **Where the branch opened no commitment**, `LDG-62` **creates** one, sized as
`LDG-62` requires — the requested runway at the current rate **plus `protected_sats`** — rather
than growing an absent record; otherwise the survival path is
unreachable for exactly the broke tenant this branch is about. **This is the branch that makes
`OPS-33`'s early release safe**, and without it that release was a hole rather than a decision.

**OPS-37** **The last row applies to the commitment exactly as `OPS-33` does.** An earlier version
said an unresolved outcome leaves the money "frozen" while `OPS-33` said it MUST be released —
the same trigger with opposite MUSTs, and the unresolved row is the *expected* path for any
provider that cannot filter server-side. `OPS-33` governs: the commitment is released and the
operation stays open. **Nothing about a customer's balance may depend on which provider's search
API is weaker.**

**OPS-38** Correlator matching MUST define cardinality: zero, one, or many — counted over every
correlator the operation recorded and every ordering channel the driver can reach (`OPS-27`,
`PRV-38`). A create that recorded none, or whose ordering channel is declared `correlator: none` (see `PRV-33`), has no count: `OPS-27`'s row for "no verified
correlator exists for the operation's ordering channel" applies, and it is **Unresolved**.

**AMENDED 2026-09-05 — the union over attempts is gone; the cardinality check is not**
(`ADR-0014`). A create records one correlator, so there is no union over attempts left to take. **Many
remains reachable and MUST still be handled**: `API-51` requires the contract to state "in words
that re-issuing the request under a fresh idempotency key **is a second purchase**, not a retry",
and nothing stops a caller's agent from doing exactly that — two operations, two correlators, two
machines — while a provider can also answer one order with more than one resource. A search that
finds more than one MUST NOT auto-attach either.

*The withdrawn text made many reachable by a documented procedure — a second order placed under the
same operation, so a late-succeeding first attempt and a successful second were two machines — and
required the union because on a free-field provider both orders carried the same operation UUID
while on a per-order artifact only the union saw the pair. That procedure no longer exists
(`ADR-0014`, `ADR-0017`). What replaces it as
the live source of duplicates is the caller, not the operator — which is worse for detection, since
two operations do not share a correlator to search on, and `OPS-32`'s account sweep is what finds
them.*

A driver MUST reject a caller-supplied label that collides with the correlator's
reserved key, and `OPS-31`'s operator verbs MUST be able to record which of several duplicates was
kept.

**OPS-40** **A signed image URL is validated against the queue's latency, twice** (`F20`).
`OPS-2` persists a request so it can be executed after restarts and deferrals; `SEC-21` wants the
signed URLs inside it short-lived. The two meet as follows: at **accept**, a request carrying a
signed URL MUST be rejected unless the URL's expiry exceeds the deployment's stated worst-case
admission-to-start bound; at **claim**, a worker MUST fail the operation deterministically —
before any provider mutation and before rescue is entered — if the URL cannot outlive the
install's stated worst-case duration, with an error kind and message telling the caller to
re-submit with a fresh URL. An expiry mid-stream after that gate is an ordinary install failure
under `OPS-11`'s classification. **The gate exists because the alternative is entering rescue and
beginning a destructive write fed by a URL that is already doomed.** No refresh mechanism inside the
record is needed, because the caller re-submits with a fresh URL — which this requirement already
tells it to do; the operator never held the signed URL, `STO-9` having purged it.

**OPS-43** **The provider's price MUST be re-checked at claim, and the order refused where the
commitment no longer covers it.** A create is priced and its commitment sized when the API accepts
it; the purchase happens later, in a worker. `WIR-30` says an offer price is "an indicative quote
… `binding` is `false`", and the auction channel is a live market with other bidders in it, so the
provider's own price can move in that window — which on the dedicated product can be long, since
`OPS-33` records that robot-style orders poll through an `in process` state with no documented
bound.

**Sale re-test at claim.** At claim (`OPS-5`), before any provider mutation, the worker MUST
re-test the create's named offer for sale under `PRV-13b` and `PRV-31`, applying `API-7`'s
create-tail verdict: "`invalid_request`/`offer_not_sellable` when the named offer is
not sellable under `PRV-13b` or `PRV-31`, or absent from the offers the check reads".
The inputs are the descriptor the worker runs with
(`PRV-44`: "The descriptor is a typed, immutable value") and one current driver List offers
result taken at claim. Date bounds MUST resolve against provider-local today at the time of
the check.

The worker MUST order the following steps as listed:

1. Read the provider account's stored status (`STO-47`). This is a plain read, not a
   conditional-write guard; the guard remains the conditional write at step 8. If the status
   is not `healthy`, fail `conflict`, with `API-63`'s “`details.reason: "account_terminated"`
   where the status is `terminated` and `"state"` for the two recoverable statuses, since
   presenting an unreachable account as a permanent termination is false, and with
   `retryable: false` for `"account_terminated"` and `retryable: true` for `"state"` on both the
   error and the operation view”. Make no
   provider request and release the commitment in full under `LDG-39`'s "Deterministic rejection
   before acceptance" case.

   Next read this operation's tenant status. Where the tenant is suspended, fail this existing
   create with conflict, details.reason: "tenant_suspended", and retryable: false on both the error
   and operation view. This read precedes channel closure and boundary validation. Make no provider
   request, including List offers or a per-order key upload. Settle failed with full commitment
   release and no setup-fee or first-unit debit under OPS-11's pre-step-9 create rule; OPS-11 says "Any create failure the worker records before any step-9 request (before any per-order key upload or order request) MUST settle `failed`, whatever its kind." and “The commitment is released in full under `LDG-32` ("A commitment MUST be closed, and its remaining amount released in full") and `LDG-39` ("**Never debited**; released with the commitment (`LDG-32`)"), with no setup-fee or first-unit debit.”. Preserve
   requested_by and system_reason as originally recorded; do not emit the admission-only kind
   suspended. This is a plain read; the dispatch guard below closes the race after it.

2. Read the stored channel closure (`PRV-40`: "the worker MUST read the stored closure for that
   account and ordering channel when it claims the operation (`OPS-5`), before any provider
   request, including a per-order key upload").
3. Repeat boundary validation under `OPS-23`: "Validation that was performed at the API boundary
   MUST be repeated in the worker before the driver is called". This includes `PRV-10`'s
   "explicit purchase acknowledgement", `PRV-8`'s "at least one SSH public key", and the
   missing-field checks in `OPS-23`. Validate `request_summary`'s `machine_kind` as `virtual`
   or `bare_metal`. The `api` writes `machine_kind` at admission; for missing or invalid
   fields, see `OPS-23`. Check caller-supplied fields first, then api-written admission
   fields, then gate on `DOM-10`'s matching ordering capability selected by that persisted
   `machine_kind`, using the descriptor the worker runs with. No current offer read supplies
   this gate.
4. Gate on `list_offers` under `DOM-10`, then obtain the current driver List offers result.
5. Check for the named offer's absence from that result, applying the create-tail verdict
   quoted above. If present but its kind differs from request_summary's machine_kind,
   settle failed with invalid_request, details.reason: "offer_not_sellable" and
   retryable: false on both the error and the operation view, before any provider mutation;
   do not substitute the current kind or its capability. Otherwise re-test the named offer
   for sale on that result and the running descriptor. An absent offer or kind mismatch
   gets no price comparison, per-order key upload or order request; the same existing
   pre-step-9 settlement releases the commitment and any resource-offer exclusion; `OPS-11`
   says "The commitment is released in full under `LDG-32`" and "Where the create holds a
   resource-offer exclusion, it is freed under `STO-58`".
6. Compare its price using that same List offers result, as below. An unsellable offer gets no
   price comparison.
7. Run `PRV-47`'s driver validation: "the driver MUST validate every value it forwards to the
   provider, including provider options". For the rejection's error, see `PRV-47`.
8. Perform `API-63`'s conditional write on `STO-47`'s row, in the correlator transaction:
   "the worker MUST repeat the admission check as a conditional write on `STO-47`'s row guarded
   on `healthy`". It remains "the last write before the ordering call" (`API-63`).
   In this same transaction the worker MUST conditional-write the operation's tenants row guarded
   on its status not being suspended. This write and API-58's admission-time suspension flag write
   MUST contend on that same row; a plain read or a lock confined to the earlier claim-time check
   is not a substitute; API-58 says "marks the tenant `suspended` **in the admission transaction, before the `202` is returned**". Where the tenant guard affects no row because suspension won, roll back
   the step-8 transaction and record conflict, details.reason: "tenant_suspended", retryable: false
   on both error and operation view, then settle failed under OPS-11's pre-step-9 rule with full
   release and no setup-fee or first-unit debit; OPS-11 says "Any create failure the worker records before any step-9 request (before any per-order key upload or order request) MUST settle `failed`, whatever its kind." and “The commitment is released in full under `LDG-32` ("A commitment MUST be closed, and its remaining amount released in full") and `LDG-39` ("**Never debited**; released with the commitment (`LDG-32`)"), with no setup-fee or first-unit debit.”. No step-9 key upload or order may begin. A first
   failed transaction commits neither about_to_order_at nor a correlator. A whole-transaction
   repeat after a lost acknowledgement rechecks this guard too: if suspension now defeats it,
   keep any previously committed about_to_order_at and correlator unchanged and settle the
   worker's recorded failure under the same pre-step-9 rule; do not add a null-column term to
   the settlement guard; OPS-11 says "Any create failure the worker records before any step-9 request (before any per-order key upload or order request) MUST settle `failed`, whatever its kind." and “The settle write keeps the ordinary worker guard (`STO-3`; `OPS-6`: "every write that worker makes to the operation MUST carry `claim_number = mine`"), with no `about_to_order_at IS NULL` term.”. OPS-49 says "the component MUST repeat the **whole
   transaction** — never the last failed statement, and never the provider call (`OPS-12`)" and "A
     serialization failure is repeated at once."; retry a serialization failure as a whole transaction and do not treat it as a tenant-status refusal. The operation-row claim guard and acknowledgement-before-
   step-9 rules remain required.
   In this same transaction, on every ordering channel, including `correlator: none`, the worker
   MUST set `operations.about_to_order_at` to `COALESCE(about_to_order_at, <transaction time>)`
   guarded on `(id, status = running, claim_number = mine)` (`STO-3`; `OPS-6`:
   "every write that worker makes to the operation MUST carry `claim_number = mine`").
   The write MUST NOT be guarded on the column being null: a whole-transaction repeat after a
   lost reply affects one row and changes nothing. If this operation-row write affects zero rows,
   something else moved the operation: step 9 MUST NOT run and the worker MUST exit. This differs
   from the zero-row `STO-47` check above, of which `API-63` says "where it affects no row MUST
   fail the operation deterministically". A first attempt that fails that check commits no
   `about_to_order_at`. If an earlier step-8 transaction committed but its reply was lost, and an
   account-status write makes the account non-`healthy` before the whole-transaction repeat,
   the repeat can fail that check with the column already set. The create still settles `failed`
   under `OPS-11`'s create row: `OPS-11` says "Any create failure the worker records before any step-9 request (before any per-order key upload or order request) MUST settle `failed`, whatever its kind."
   Step 9 MUST begin only after step 8's transaction is acknowledged. A lost acknowledgement
   MUST take `OPS-49`'s "repeat the **whole transaction**" path, never speculative dispatch.
9. Perform the per-order key upload, then the order. Here **per-order key upload** means every
   temporary key registration required for this create (`PRV-9`: "the driver MUST register and
   attach them as temporary provider-side resources").

*Amended 2026-10-17 (`pv-k4l`; panels r56 and r56b, `docs/research/panels-2026-10/r56/` and `docs/research/panels-2026-10/r56/r56b/`): made step 8 write the column under the worker guard and await acknowledgement before step 9.*

*Amended 2026-10-21 (`pv-p1y`): pointed step 7's rejection at `PRV-47`.*

*Amended 2026-10-21 (`pv-xer`; owner decision of 2026-10-21): extended step 1's quote of `API-63`
to its `retryable` values.*

The first failing check stops subsequent checks; its owning classification governs disposition.
Claim-time refusals are not collected: the error carries neither `details.refusals` nor
`details.not_checked`. The order differs from admission: a create both closed and unsellable
fails `rate_limited` at claim (`PRV-40`: "If the channel is closed at that read, the worker MUST
make no provider request and settle the existing operation `failed` with `rate_limited`") but
`offer_not_sellable` at admission, where `API-7` orders "`invalid_request`/`offer_not_sellable`"
before "`rate_limited` when the offer's account and ordering channel are closed under `PRV-40`".

The sale re-test and price comparison apply to the named offer as that result lists it. At
claim (`OPS-5`), `PRV-42`'s dispatch check ("the driver MUST confirm that the named offer is
still listed before sending the order request") reads that same step-4 List offers result.
`PRV-42` says "a missing offer MUST NOT be ordered"; for an offer absent from that result, the
worker MUST NOT perform any step-9 provider mutation either, including a per-order key
upload.

If the offer is absent from that result or the re-test finds it unsellable, the worker MUST fail
the operation deterministically before any provider mutation, with `invalid_request`,
`details.reason: "offer_not_sellable"` and `retryable: false` on both the error and the operation
view. The operation settles `failed` under the create row. `OPS-11` says "Any create failure the worker records before any step-9 request (before any per-order key upload or order request) MUST settle `failed`, whatever its kind." The error is `WIR-9`'s inner object under `WIR-10b`; `WIR-9` says "The inner
`error` object is exactly `kind`/`message`/`retryable`/`details` and nothing else, because it is
the object `WIR-10b` embeds in an operation view". It carries neither `details.refusals` nor
`details.not_checked`; `WIR-9a` introduces those keys "**On create and extend-runway tail
refusals**". Its details obey `WIR-9a`'s "no cap or balance result or amount derived from the
withheld offer's price". The commitment is released in full under `LDG-39`'s
"Deterministic rejection before acceptance" case — before provider acceptance — with no setup
fee or first unit debited: that row says "**Never debited**; released with the commitment
(`LDG-32`)". `LDG-32` requires "A commitment MUST be closed, and its remaining amount released
in full" on, among its terminal outcomes, "the create fails deterministically".
Where the create holds a resource-offer exclusion, settlement frees it (`STO-58`: "Its lifetime
follows the winning create's outcome settlement"; `PRV-42`: "An unresolved create retains the
claim until its outcome is known").

*Amended 2026-10-18 (`pv-qga`; panel r57, `docs/research/panels-2026-10/r57/`; `ADR-0043`): pointed settlement at the create row and accounted for a lost step-8 reply followed by an account-status write before the repeat; that refusal can leave the column set.*

After the sale re-test passes, and before any per-order key upload or other provider mutation,
the worker MUST re-read the offer's current price from that same List offers result **in the
provider's own currency** and compare it with the native price the commitment was sized from — **carried on the
operation's `request_summary`, which MUST hold the accepted recurring price, its
currency and its period, and the accepted setup fee and prepaid first unit, the unit with its
`billing_unit.seconds`** (`LDG-2`, `LDG-67`; *the unit and its seconds added 2026-10-08,
`ADR-0033`, because the machine's row copies the seconds for its first seed, `LDG-38`,
`05-persistence.md`*; *the
fields are named so a worker restarted before claim can perform this comparison at all*; *named 2026-09-05 — a first form cited a native figure on the commitment
row, which carries only `reserved_sats`*) — and **fail the operation deterministically — before any
provider
mutation — where the provider's price has risen past what the reserve covers**: `conflict`,
`details.reason: "price_moved"`, the shortfall in `details`, telling the caller to re-submit,
and `retryable: true` on both the error and the operation view (`WIR-9b`). **A
movement in the satoshi rate alone MUST NOT refuse** — that is `ADR-0011`'s business, and it moves
the runway date rather than the order. *Corrected 2026-09-05. The withdrawn test was "recompute
`PRV-13b`'s reserve at the current rate … where the open commitment no longer covers it", and the
reserve carries the satoshi rate, so any downtick between accept and claim refused; the caller
resubmitted at the new rate, the next downtick refused again, and under a falling market creates
failed persistently on a product that had no shortage of provider capacity. It also named no error
kind, and `OPS-11` makes `insufficient_balance` admission-only, so a worker had nothing legal to
emit.* Same shape and same point in the lifecycle as `OPS-40`'s
signed-URL gate: it fails before anything is bought, so nothing ambiguous is created and no
reconciliation is needed.

**Nothing is grown.** This is a refusal, not a top-up, so `ADR-0011` is untouched — a commitment
still increases only by `LDG-62` and `LDG-63`'s scheduled-cancellation branch.

*The asymmetry that exposed it: the second order the set once admitted (`ADR-0014`, `ADR-0017`) was
re-priced because it "happens later — possibly much later". An original create has the same latency
and had no such rule, so the operator absorbed the difference silently and learned about it from an
invoice.*

*Amended 2026-10-16 (`pv-hsm`; panel r54, `docs/research/panels-2026-10/r54/`): added the
claim-time sale re-test, its inputs and the five-step claim order; tied `PRV-42`'s dispatch
check at claim to the step-2 result and barred any step-5 provider mutation for an offer absent
from it; specified the re-test's deterministic failure and pointed at `LDG-39` for the
commitment release.*

*Amended 2026-10-17 (`pv-14b`; panel r55, `docs/research/panels-2026-10/r55/`): completed the
claim order and its precedence, placed validation and account checks, and extended the offer
failure outcome to absence with resource-offer exclusion settlement.*

*Amended 2026-10-21 (`pv-xer`; owner decision of 2026-10-21): gave `price_moved` `retryable: true`
on the error and the operation view.*

*Amended 2026-10-22 (`pv-p3k`; panel r62, `docs/research/panels-2026-10/r62/`; owner decision 2026-10-22): applied the reviewed ordering-capability change.*

*Amended 2026-10-22 (`pv-009`; panel r62, `docs/research/panels-2026-10/r62/`): applied the reviewed claim-time capability gate and refusal checks.*

*Amended 2026-12-13 (`ADR-0050`): on a pay-first channel the provider-native prices this re-check
last accepted also cap the invoice `PRV-51`'s step 3 may record as payable.*

**OPS-28** Automatic resolution MUST be restricted to searching and MUST NOT mutate. Discovering
that nothing exists does not authorize creating it; that is a new decision by the caller, and a
new purchase. `OPS-52`'s installation pass is not resolution (*added 2027-01-01, `ADR-0066`*).

**OPS-39** **AMENDED 2026-09-08 (`ADR-0017`) — the episode is a row, its index is the dedup, and
it is never blocked by a caller's ceiling.** A system-detected condition on a machine is an
**episode** (`DOM-31`, `STO-52`): opened once, and found open by every subsequent sweep until it
closes (`OPS-48`). The episode identifies the *condition* (this machine's exhaustion, this
account's loss), not the sweep that noticed it. `STO-52`'s partial unique index admits at most one
open episode per `(machine_id, key)`, and a sweep MUST enqueue nothing against a machine whose
episode under that key is open — the index, not a claim, is what makes the second sweep enqueue no
duplicate cancellation. **For an exposure-reducing cancellation the key is the action, `delete`,
not the `system_reason`** (amended 2026-08-14), and the reasons that contributed are retained as
the episode's `reasons` **set**. Two reasons to cancel the same machine — exhaustion and its
tenant's suspension, say — are one exposure, not two: keyed by reason, each sweep opened its own
episode and each enqueued its own delete, and `OPS-8`'s per-machine serialization only orders
those two calls, it does not dedupe them. On a provider that accepts a *scheduled* cancellation
(`STO-8a`, `DOM-19`) the second call can then alter or repeat the first's mutation. Every other
kind of system trigger keys on `(machine_id, system_reason)`, because those really are distinct
episodes with distinct remedies. The attempt carries the reason it was enqueued under and the
episode it belongs to (`operations.episode_id`); the added reasons live on the episode, so it
still records why it stayed open.

**Opening a fresh episode per sweep would make the index fire never**, which is the defect this
rule exists to prevent — otherwise a sweep that runs every minute enqueues a fresh cancellation
every minute for the same exhausted machine, which is repeated provider mutation by timer. That
the episode outlives the operations that carry it is trivially true — it is a row, not an entry on
an operation — so `STO-14`'s deletion of settled attempts leaves the dedup intact. **A machine
recorded gone closes its open episode in that same transaction** (`OPS-48`, `ADR-0021`); the
episode *row* outlives the tombstone as the machine's does (`STO-8`), because an operator
investigating an attempt still needs it. *Until 2026-09-09 this sentence said a tombstoned machine
keeps its open episode, and a terminated account's episodes sat `stalled` in `OPS-26`'s listing
forever.*

**Exposure-reducing system cancellations MUST be exempt from `SEC-39`'s per-principal destruction
ceiling.** That ceiling exists to bound what a runaway *caller* can destroy; applying it to the
system's own exhaustion cancels means a tenant that hit its destruction limit keeps running
machines it cannot pay for, with the operator paying. Pacing MAY delay such a cancellation
briefly; nothing may deny it. The wait `OPS-41`'s order gives a cancellation while its machine's
currency has no rate is a delay and not a denial: it ends at the rate's return or at `LDG-64`'s
bound or, for a machine that bound does not reach, at the end of its paid period (*added
2026-10-02, `ADR-0029`; the exception 2026-12-27, `ADR-0061`*).

**System-initiated provider mutations MUST be operations, and the tenant MUST see them.** Exhaustion cancelling a machine (`LDG-14`), `OPS-36`'s attach-then-cancel, and any other
mutation the deployment performs on a tenant's machine without a caller request MUST go through
this queue — the atomic claim (`OPS-5`), per-machine serialization (`OPS-8`), settled states,
`needs_reconciliation` included, because a cancel
whose outcome cannot be established is ambiguous no matter who requested it — and MUST appear in the
tenant's operation list marked `requested_by: system` with a stated reason (`exhausted`,
`late_attach_cleanup`, `tenant_suspended`, `rate_outage_bound`; *`account_lost` was in this list
until 2026-09-05 with nothing that enqueued it — `SEC-46` cancels nothing on an unreachable or
rejected credential and has nothing left to cancel on a termination*). Without this,
`GET /v1/operations` is not the history of
a tenant's fleet, and the hole sits exactly where the most alarming event does: the machine that
vanished overnight (`F31`). A pure balance event with no provider mutation — a commitment
release, a re-derivation — mints **no** operation; the ledger is already that record.

**OPS-41** **An exposure-reducing cancellation MUST apply the ordered decision below under the fence.**
*Amended 2026-10-05 (`pv-gip.43`, Q14, `ADR-0032`): step 2 owns the guarded retry
exception to the funding re-check, including after a resume.* A worker executing **any** exposure-reducing cancellation (`OPS-39`,
`LDG-64`) — *scoped by reason to exhaustion, late-attach cleanup and the rate-outage bound until
2026-09-09, which contradicted the 2026-09-05 paragraph below keying the exemption on the tenant's
current state and not the reason; `ADR-0021`* — MUST, **except where step 2 applies**, **after claiming the
machine (`OPS-8`) and before any provider mutation**, re-read that machine's commitment and its
`runway_until` — **in the same serialized transaction that writes `OPS-42`'s fence**, without which
the extension it is racing can commit between the read and the write. Where re-deriving `LDG-33`
from what it read now puts **`runway_until` strictly in the future**, the worker MUST make no
provider call, settle the operation `succeeded` with a result recording that no mutation was
required, **write that re-derived `runway_until` to the machine row** (*withdrawn 2026-09-25,
`ADR-0028`: "and clear the deadline — `LDG-16`'s `machines.destroy_not_before` (the abort is the
second of the two authorized future-date writes, `ADR-0026`)" — no machine carries a deadline; the
restore grace's unpaused end is `STO-56`'s `grace_ends_at`*), **clear `machines.destroy_committed`**, and close
the episode where
it is still open (`OPS-48`; a gone-write may have closed it first, and a close is permanent) so a
later lapse can open a fresh one. *The date write was added 2026-09-05: the sweep routes on the
**stored** date, and an abort that re-derived a future date and wrote nothing left the stored one in
the past — so the next pass routed the same machine, the worker aborted again, and the fence was set
and cleared once per sweep until the next scheduled re-derivation. That is the non-terminating loop
this requirement warns about for the withdrawn predicate, reached through a stale column instead.
`LDG-62` had the same gap and carries the same write.*
**Those last two happen in the terminal transaction** (`OPS-48`'s no-mutation row): the fence exists to
order this worker against `LDG-62`, and leaving it set on a machine the worker has just decided not
to cancel would refuse extensions on a funded, running machine until another close.

**A claim made while a restore record is open and its `grace_ends_at` is null or in the future
defers, and writes no fence** (*added 2026-09-25, `ADR-0028`*). A worker claiming **any**
exposure-reducing cancellation MUST read the restore record (`STO-56`) at each such claim, before
the fence transaction above, and while a restore record is open and its `grace_ends_at` is null or
in the future the claim MUST defer: the operation is returned to `queued` with `available_at =
grace_ends_at` where the instant is set, and by `OPS-8`'s ordinary short delay where it is not yet
written. No fence is written and the re-check above does not run on that path, so `LDG-62`'s
extension is refused by nothing the grace introduced. The null branch is real: claims begin after
step (2) of `STO-54`'s procedure and the instant is written at step (3), so a delete re-run by step
(2) and claimed before step (3) would otherwise fence, re-check the restored balance and call the
provider on the very tenant the grace exists for. The rule applies whichever path enqueued the
cancellation — a delete re-run by step (2), an operator's retry, `LDG-64`'s bound, a suspended
tenant's. The deferral is the write `OPS-49` gives a waiting parent — `OPS-49` says it is "the same
write as `OPS-8`'s defer, though nothing refused it", in a bullet `OPS-49` marks as `F51`'s. `OPS-8`
itself covers an index refusal and a short delay — `OPS-8` says a refused claim "MUST return the
operation to `queued` with a short delay" — which is why this paragraph states its own scope and
duration rather than citing it. For the startup-read distinction, see `STO-56`.
`OPS-48` gains no row — a re-queued attempt has not settled.

**Amended 2026-10-02 (`ADR-0029`): for a funding cancellation, the grace counts rate-present
time, summed across outages.** From step (3)'s instant, derived as `grace_ends_at` minus one
re-derivation interval, accumulate only time in which the machine's currency has a rate. An outage
MUST pause that measure, neither spending the remaining grace nor resetting what accumulated.
Compute it from the retained per-currency `STO-49` history on the same history basis as `STO-37`'s
outage-start replay, using the stamped verdicts and bounds (*amended 2026-10-04, `pv-gip.28`*).
The rate-present spans use `LDG-58`'s effective-time rule (*amended 2026-10-04, `pv-gip.6`,
Q13*).
Do not use a subject's `absorbed_until`, and do not assume `observed_at` increases in acceptance
order. No accumulated measure or revised grace end is persisted.

The ordered decision below determines which cancellations reach the funding-only paused check
in step 3. With no open restore record there is no restore-grace deferral. `STO-56` owns incident
closure; `STO-54` says "the freeze lifts at `grace_ends_at`"; the paused portion does not extend it.

**AMENDED 2026-09-04 — the abort predicate was the routing predicate, so every correctly routed
cancellation aborted.** *It read "where the remaining commitment now covers the wind-down floor at
the current rate — `LDG-16`'s invariant, the same test that routed it here", and that parenthesis
was the tell nobody followed. `LDG-16`'s invariant is a condition on the routing itself: a machine
enters this path **while** its commitment still covers wind-down, so the operator is never left
paying for a stop it can no longer afford. Every machine the sweep routes correctly therefore
satisfies it on arrival, and a worker re-testing it under the fence aborts every cancellation it was
sent to perform. `LDG-13` — "a machine whose funding fails MUST be cancelled" — becomes unreachable
by the only path that reaches it, and an unfunded machine bills the operator indefinitely. Two
full-set cross-model reviews read past this; the requirement cited the very thing that made it
wrong.* What distinguishes a machine funded **since** routing is not the floor, which held all along,
but the re-derived date. `OPS-41` already re-reads both terms `LDG-33` needs; only the test applied
to them was wrong.

**The predicate is the re-derived `runway_until`, because that is what the sweep routes on.**
`05-persistence.md` indexes `machines` on `(runway_until)` "for the exhaustion sweep (`LDG-13`)" and
the date's clause of `LDG-16`'s routing predicate is "its stored `runway_until` has passed" —
`usable_sats` is a term inside `LDG-33`'s formula and not a stored column, so no sweep can query it.
*`usable_sats > 0` was tried on 2026-09-04 and reverted the same day. The argument for it read
`LDG-33`'s "exhaustion begins when `usable_sats` reaches zero" as the sweep's predicate; in context
that sentence is an argument for subtracting `protected_sats` before dividing, against a withdrawn
form that divided the whole commitment. The two forms differ only where the remaining money buys
under one second, and there the sweep does route the machine — so `usable_sats > 0` aborts, settles
`succeeded` saying no mutation was needed, clears the fence, and hands the same machine back to the
next pass, once per sweep, each cycle minting a tenant-visible operation that claims to be done.*
Note that an extension is not the only thing that can satisfy this test: `LDG-33` re-derives in both
directions, so a price cut moves the date too, and a build testing for a grown commitment rather than
for the re-derived date would be wrong on exactly that path.

**Without this the survival path `OPS-36` offers does not work.** That branch attaches the machine
and enqueues the cleanup cancellation *in the same transaction*, then tells the tenant it may
`extend-runway` (`LDG-62`) "before the exhaustion sweep reaches it" — but there is no sweep left to
beat: the delete is already queued, and nothing in `LDG-62`, `OPS-36` or `OPS-39` withdraws it,
resolves its trigger, or re-examines the machine. The tenant pays, the payment is accepted and
committed, and the disk is destroyed anyway. The satoshis come back when `LDG-32` closes the
commitment; the data does not. `OPS-36` says of this branch "This is the branch that makes
`OPS-33`'s early release safe", so the release was resting on a path that could not deliver.

**The check belongs under the fence, not in the extension.** Cancelling the queued operation from
inside `LDG-62`'s transaction would have to win a race it holds nothing for — the worker may
already have claimed the operation — and would still leave the case where the payment lands after
the claim. Re-reading at the last moment before the mutation is correct under every interleaving,
including a second extension.

**The worker decides in this order, inside the fence transaction and on what that transaction
reads, never on its claim snapshot.** The order holds for every exposure-reducing cancellation,
whatever reason the attempt was enqueued under, and the first step that applies decides.
Enqueue reason does not substitute for step 2's origin test:

1. **The machine is recorded gone, or its episode is closed.** The worker makes no provider call and
   settles the attempt `succeeded` with a result recording that no mutation was required (`OPS-48`;
   a close is permanent). **It writes no `runway_until`**: the date the no-mutation case above
   writes is a re-derived one, and this step re-derives nothing.
2. **The attempt was enqueued by `API-64` retry and `destroy_committed` already holds its
   episode's id, read in this transaction, or the tenant is suspended now.** The funding
   re-check does not apply and the cancellation proceeds, regardless of the current rate.
   A retry reading the fence null decides from step 3 unless the tenant is suspended now.
   The fence read is the pre-existing value, never a fence this decision just wrote.
   Step 1 and the restore claim gate above remain ahead of this decision. The durable origin
   stamp is specified at `API-64`; the suspension paragraph below governs that exemption.
   *Amended 2026-10-05 (`pv-gip.43`, Q14, `ADR-0032`); supersedes the unconditional
   retry exemption of 2026-10-04.*
3. **A rate exists for the machine's currency** (`LDG-59`). The worker re-derives and applies the
   predicate above **first**. If funded, it performs the no-mutation abort and settlement above,
   including the re-derived date write, fence clearing and episode closure where applicable.
   **Only if the predicate would cancel**, and a restore record is open, its original
   `grace_ends_at` has passed, and the currency has accumulated less than one re-derivation
   interval of rate-present time since step (3), the worker MUST return the attempt to `queued`
   by `OPS-8`'s ordinary short delay. The paused check reads the restore record and currency
   history on this transaction's reads, including the returned rate it sees, never the claim's
   rate snapshot. It writes no new fence, makes no provider call, and neither settles the attempt
   nor closes its episode. Otherwise it proceeds to the existing fence and cancellation path.
   *Amended 2026-10-03 (`ADR-0029`): the paused check moved here from the claim. Withdrawn:
   "After that wall-clock end, while a rate exists and a funding cancellation has unspent grace,
   the claim MUST return the attempt to `queued` with `available_at` equal to
   `now + (one re-derivation interval − accumulated rate-present time)`, the paused end computed
   at this claim." The ordinary short delay replaces that availability.*
4. **There is no rate, and the outage's deadline has not passed** (`LDG-64` holds how the deadline
   is computed, and which machine has none and so stays in this step; *clarified 2026-12-27,
   `ADR-0061`*). The claim defers: the operation is returned to `queued` by `OPS-8`'s ordinary
   short delay, and no fence is written.
5. **There is no rate, and the deadline has passed.** This is `LDG-64`'s bound. The worker MUST, in
   the same fence transaction, conditional-write **this machine's** open `rate_outage` deficiency
   record (`STO-37`, guarded on `absorbed_until IS NULL`; a no-op write on the row, whose only
   purpose is to contend). Where that write affects a row, the outage is still open for this
   machine and the cancellation proceeds. Where it affects no row and a rate is now in force —
   restoration (`LDG-64`) closed the record first — the worker takes step 3 at that returned rate,
   including its re-derivation first and paused check on the returned currency history. Where it
   affects no row and there is still no rate, the machine carries no open record and the cancellation proceeds as well: `LDG-64`'s bound reaches a machine the meter
   opened no record for, and step 1 has already settled a machine that is gone.

**At the bound "no rate" is established by that conditional write, not by a read.** A read of "no
rate" from a snapshot taken before restoration committed would let the worker delete a funded fleet
on stale evidence, and `LDG-35`'s per-tenant primitive orders nothing against a deployment-wide
event; the write contends with the one that closes the record (`LDG-64`), so the store orders the
two. **One case is left unordered, and it is accepted** (`ADR-0029`): for a machine with no record
nothing orders the worker against a rate returning at that instant, which takes a machine the meter
never posted for and a rate returning at the bound itself.

**The short deferrals in steps 3 and 4 are not settlements.** The episode stays open and
`OPS-48` gains no row — a re-queued attempt has not settled — and each later eligible claim
decides again from step 1, so a suspension that joins the episode, a rate that returns and a
machine recorded gone are each seen at the next claim, with no wake-up to arrange. The original
wall-clock grace is still read first at the claim and precedes this order, including a bound
inside that interval; the paused portion is decided only at step 3. A paused deferral does not
clear an inherited fence.

*Amended 2026-10-02 (`ADR-0029`), with the withdrawn wording, kept because it reads as sound and
was not. Until then this requirement held: "**Where there is no rate, the cancellation proceeds.**
`LDG-40` requires the exhaustion sweep to continue during a rate outage because it reduces exposure,
and `LDG-65` keeps it running on the last derived `runway_until`. A funding re-check that cannot be
computed MUST NOT be read as "funded": the worker cancels. Failing safe here costs a machine that
may have been rescuable; failing the other way is an unfunded machine billing indefinitely, which is
what `LDG-13` exists to prevent." It cancelled a machine on a stored date that passed during the
outage, and `ADR-0029` holds the argument against that. Withdrawn with it, the reading of
a conditional write that affects no row with still no rate as "the machine's own meter stopped
(`LDG-74`), there is nothing left to cancel, and it settles as the no-mutation case": in the first
minutes of an outage no record exists yet, since the meter opens it only at the subject's first
posting that computes no rate, so that reading settled a live machine's cancellation, closed its
episode, and the sweep queued it again. And withdrawn, the scope of the bound: "A
`rate_outage_bound` cancellation is enqueued only for a machine carrying such a record, which
under `LDG-64` is every machine metered through the outage" — a machine the meter opened no record
for would never meet the
bound. The conditional write itself dates from 2026-09-05, when a `rate_outage_bound` cancellation
was brought inside this requirement's scope; a first form of it named a deployment-wide outage row
that `STO-37` does not have, applied the write on every exposure-reducing cancellation — so on the
ordinary exhaustion path, with a rate in force and no open record, it affected no row and aborted
every delete into the once-per-sweep loop — and mandated abort where restoration had closed the row
even when re-derivation at the restored rate still put the date in the past.*

**The funding re-check does not apply where the machine's tenant IS suspended at the moment of
the re-check, read in the same fence transaction** (`API-58`, `OPS-27`) — keyed on the tenant's
current state, not on the reason the operation was enqueued under and not on the episode's
`reasons` set, which is deduplication history. A suspension is not about funding, and a suspended
tenant topping up its balance is not permission to keep the fleet. *Rewritten twice on 2026-09-05.
The operation's own reason was wrong because `API-58`'s fan-out joins an already-open exhaustion
episode, so the worker may hold an `exhausted` delete on a suspended tenant and a price rise would
have aborted it as funded. The `reasons` set was wrong the other way: the reason is history, so a
tenant that was later **resumed** (`WIR-41`) and funded its machine still had `tenant_suspended` on
the episode, and a later attempt skipped the funding check and destroyed a machine its live tenant
had paid for.*

**AMENDED 2026-09-02 — the exemption is scoped to the re-check, not to the abort.** `OPS-42` keys
its fence on the **action**, so a `tenant_suspended` delete is an exposure-reducing cancellation and
takes the fence like any other — and `OPS-42` then tells a worker whose guarded write affects no row
to "settle as `OPS-41` requires", pointing at a requirement that, read whole, disclaimed the case
entirely. **The abort-and-settle shape below applies to every exposure-reducing cancellation,
whatever its reason**: make no provider call, settle `succeeded` with a result recording that no
mutation was required, and close the episode per `OPS-48` where it is still open. What changes
whether the *funding* test can send a worker down that path is step 2's exemption,
including the tenant's **current** state — not the enqueue reason:
a suspended tenant's machine cannot be found funded, and a
resumed tenant's can, whatever reason the attempt was enqueued under, unless step 2's
fenced-retry exemption applies (*this sentence said "for
exhaustion and late-attach cleanup it can, for a suspension it cannot" until 2026-09-09*). *In practice a suspension cancel loses that race only to another
cancellation of the same machine, which `OPS-39`'s per-action episode key already prevents, and
never to `LDG-62`, which `API-7` step 5b refuses for a suspended tenant. The path is therefore
expected to be unreachable — and it is specified anyway, because "unreachable" is a claim about
today's rules and the abort instruction is written unconditionally.*

*Amended 2026-10-05 (`pv-gip.43`, Q14, `ADR-0032`): step 2 supersedes the 2026-10-04
V2 exclusion of all `API-64` attempts from funding. The general abort-and-settle shape remains
unconditional. Verification: `CNF-312` and `CNF-272`.*

*Model verification amended 2026-10-05 (`pv-gip.43`):
`Provisiond.Fence.extension_first` uses the admitted extension's null fence directly to exclude
the guarded retry exemption. It covers ordinary and retried attempts without assuming either
reachability or a previously fenced episode. The enlarged lifecycle admits interruption,
resolution and abstract pre-fence failure; the former RetryFenceInv and retry_has_episode_fence
are withdrawn, falsified by sweep, claim, interrupt, resolve notApplied, retry with an open
episode and null fence. For the survived-stop record see `OPS-21`: "A cancellation of `execute` that the engine survives MUST be recorded before the engine exits"; for the pre-fence conformance prefix see `CNF-312`. The model does not compose stop delivery or bounded recording with this lifecycle. The proof establishes no full crash/restore procedure, queue scheduling, database
serialization, provider behavior or running-service conformance.*

**OPS-42** **`OPS-41`'s re-check is not sufficient on its own, and a fence is what makes it work.**
The window that decides whether a paying customer keeps its machine is **between the worker's read
and its provider call**, not inside the read's transaction. `LDG-69` forbids a provider call under
the money serialization, so the worker must release it before mutating — and `LDG-62`'s
extend-runway can commit in that gap. Entering the serialization changes nothing; the worker still
reads *unfunded*, still lets go, and still destroys a machine the customer has just paid for.
Nothing in `LDG-62`, `OPS-36`, `OPS-39` or `OPS-41` closed it.

**The cancellation and the extension MUST contend for one row, so that one of them provably loses:**

- Before any provider mutation, an exposure-reducing cancellation MUST record its decision on the
  machine row — `machines.destroy_committed` set to its episode's id (`operations.episode_id`,
  `STO-52`) — as a conditional write guarded on **`destroy_committed IS NULL` *or*
  `destroy_committed` already holding this operation's episode id**, in the manner of `STO-3` —
  **and on that episode being open** (`STO-52`, `state <> closed`; added 2026-09-09, `ADR-0021`,
  since a gone-write may have closed it between the claim and this write, and a fence set under a
  closed episode would clear never).
  Where the write affects no row, another actor won the race and the worker MUST abort the
  cancellation and settle as `OPS-41` requires.

  **AMENDED 2026-09-08 (`ADR-0017`) — the fence holds the episode, not the attempt.** It held the
  attempt's operation id until today, and `IS NULL` alone until 2026-09-02: a first attempt that set
  the fence, called the provider and failed left its own id in the column, a second attempt's write
  affected no row, read that as "another actor won", and settled `succeeded` recording that no
  mutation was required — resolving the episode on a machine still running and still billing, while
  `LDG-62` was refused `conflict` with "the machine is already being cancelled", which was
  permanently false. The episode outlives every attempt (`ADR-0017`), so a `retry`'s fresh attempt
  (`OPS-48`, `API-64`) contends on the same id and executes. **A worker MUST NOT treat its episode's
  id in that column as evidence that a previous attempt succeeded** — the whole reason a retry was
  issued is that the provider did not act.
- `LDG-62` MUST, in its own `LDG-35` transaction, conditional-write that same machine row guarded on
  `destroy_committed IS NULL`, and MUST fail `conflict` where it affects no row. **No commitment is
  opened or grown and no balance moves**; the tenant is told plainly that the machine is already
  being cancelled.
- **`OPS-41`'s re-check and this fence write MUST be one transaction, under `LDG-35`'s per-tenant
  serialization.** The worker holds the machine (`OPS-8`) and enters the serialization for that
  bounded read-and-write, which is the one nesting direction `LDG-69` permits; it releases it before the
  provider call, which `LDG-69` forbids inside. **AMENDED 2026-09-02, because without this the fence
  does not fence.** `LDG-62` runs in its own `LDG-35` transaction, so unless the read and the fence
  write are inside one too, the extension can commit in the gap *between them* — the worker reads
  *unfunded*, the extension commits and grows the commitment, the worker's `IS NULL` write then
  succeeds because nothing has touched that column, and the machine the customer has just paid for
  is destroyed. That is the identical window this requirement was written to close, moved earlier by
  one step. Serializing the pair is what makes the next sentence true.
- Because both transactions take the same tenant primitive and write the same row, the store totally
  orders them. Fence first: the extension is
  refused, and the customer keeps its satoshis. Extension first: the worker's read sees the new
  commitment, `OPS-41` applies, and it makes no provider call at all.

**`LDG-62` never waits on the machine, which is why it is the fence rather than the ordering.**
`LDG-62` is not an operation and holds no machine under `OPS-8` — a synchronous caller write cannot
wait behind an install holding the machine for up to `RSC-35`'s ninety minutes, and refusing to
extend runway for the duration of an install is precisely the wrong failure. **The worker holds the
machine and then takes the tenant primitive**, in that order; `LDG-62` takes the tenant primitive
and never the machine. A cycle needs two acquirers in opposite orders, and there is no second order here.

*This paragraph said the worker takes the machine and never the tenant primitive until 2026-09-02,
and it is retained because the trap is live: that sentence was true of the withdrawn ordering-only
design, it survived the amendment four bullets above that made the worker enter `LDG-35`'s
serialization, and it is the sentence a builder implementing the ordering discipline would have
read. Implementing it reopens the paid-machine deletion race this whole requirement exists to
close. Found by both reviewers of 2026-09-02, independently.*

**The residual is stated rather than solved:** a payment landing after the fence is refused rather
than silently ignored, so the customer learns the machine is going and keeps its money. That is the
honest outcome, and it is the one `OPS-36` promised of its survival branch, "This is the branch
that makes `OPS-33`'s early release safe" — a promise that requirement could not keep alone.

**Amended 2026-10-04 (`pv-gip.11`, `ADR-0032`).** On a `stalled` episode the fence, where written,
persists until a close under `OPS-48`. The operator's paths are `API-64` retry and `API-68`
keep; an extension still meets `LDG-62`'s fence check. The earlier retry-driven revival and
accepted no-exit residual are withdrawn. A provider refusing deletion indefinitely no longer
leaves the operator without a way to admit a customer's later extension: keep supplies that
explicit decision. It buys no runway; `API-68` owns the next-sweep consequence.

*Both reviewers of 2026-08-31 rejected the ordering-only fix independently and converged on a fence;
the shape here is the one that does not make extend-runway wait on the machine.*

**OPS-44** **AMENDED 2026-09-08 (`ADR-0017`).** The end of an exposure-reducing cancellation
episode, outcome by outcome, is `OPS-48`'s table; the fence column there is
`machines.destroy_committed`'s whole life.

**OPS-48** **ADDED 2026-09-08 (`ADR-0017`) — the episode lifecycle.** An episode (`DOM-31`,
`STO-52`) is opened in `attempting` by the sweep or transaction that detects the condition, with
its first attempt enqueued in the same transaction; while it is open the index is the dedup and a
sweep enqueues nothing against it (`OPS-39`). Every attempt is an ordinary operation carrying
`operations.episode_id`, and `current_operation_id` names the latest. **An attempt settling
`failed` does not close the episode**: `failed` is a fact about the attempt, and the episode is
still open, still billing, and waiting on a decision. The transitions are exactly these, keyed on
how the current attempt settled — by the worker, by `OPS-27`'s evidence, or by `OPS-31`/`OPS-45`'s
operator verb — and on the operator verbs on the episode (`API-64`, `API-68`):

<!-- formal: Provisiond.Render.ops48Table -->
| The attempt settled | The episode | `machines.destroy_committed` (the fence, `OPS-42`; exposure-reducing cancellations only) |
|---|---|---|
| `succeeded`, resource gone — including `OPS-11`'s goal-state row | `closed`, `close_reason: resource_gone`, in the terminal transaction | **Cleared**, same transaction |
| `succeeded` recording that no mutation was required (`OPS-41`'s abort) | `closed`, `close_reason: funded`, in the terminal transaction: the condition has ended, and a later lapse opens a fresh episode | **Cleared**, same transaction |
| `succeeded`, **scheduled** — the provider accepted a dated cancellation and the machine remains present (`DOM-19`, `STO-8a`, `PRV-13`) | `scheduled`; the later evidenced gone-write uses the last row, whether before or after the effective date. The date alone does not close it. Tombstoning follows only when `STO-18` permits. | **Unchanged** |
| `failed` — deterministic; the provider did not act | `stalled` | **Unchanged** |
| `needs_reconciliation` | `uncertain`, until the attempt is resolved (`OPS-27`, `OPS-31`) and one of the rows below applies | **Unchanged** |
| Resolved `applied`, the resource gone (`OPS-45`) | `closed`, `close_reason: resource_gone`, in the resolution transaction | **Cleared**, same transaction |
| Resolved `applied` **with an `effective_cancellation_date`** (`WIR-35`) — the operator established the provider *scheduled* it | `scheduled`, as the third row | **Unchanged** |
| Resolved `not_applied` — the machine is still there | `stalled` | **Unchanged** |
| Resolved `abandoned` — nobody established what happened | `closed`, `close_reason: abandoned`, in the resolution transaction | **Cleared**, same transaction, so a later sweep may open a fresh episode and fence again |
| `retry` (`API-64`) on a `stalled` episode | `attempting`, with a fresh attempt enqueued in the same transaction as the state change; admissible in no other state; the attempt follows `OPS-41`'s ordered decision | **Unchanged**: the new attempt contends on the same episode id |
| `keep` (`API-68`) on a `stalled` episode | `closed`, `close_reason: kept`, in the keep transaction; admissible in no other state | **Cleared**, same transaction |
| No attempt settled — **the machine is recorded gone** (`ADR-0021`): the write of `machines.state` to gone with `machines.state_observed_at` (`STO-48`), by any of `LDG-74`'s triggers — a refresh, a driver read during any operation, `OPS-32`'s complete pass — or by `API-63`'s termination; in any open state, `scheduled` included. Where that write and an attempt's terminal write are one transaction, as a delete's own "already gone" answer is, they are one close under the first row | `closed`, `close_reason: resource_gone`, in the transaction that records the gone state | **Cleared**, same transaction |
<!-- /formal -->

**Unchanged** preserves the actual fence value. An episode none of whose attempts reached
the fence transaction holds null. *Token clarified 2026-10-05 (`pv-gip.43`, Q14, `ADR-0032`);
no lifecycle outcome changes.*

*Amended 2026-10-04 (`pv-gip.11`, `ADR-0032`): the automatic funded-close row is
removed; retry and keep use the operator rows above. The earlier still-unfunded universal is
withdrawn. No timer moves a stalled episode; the evidenced gone-write remains a close.*

*The table is a marked region since 2026-09-15 (`ADR-0025`): its outcome tokens render `OPS-48`'s
declaration, and the retry and scheduled rows' fence cells were reworded that day to carry the
verdict token, with no row's meaning changed.*

*Amended 2026-10-11 (`ADR-0037`, Q21/Q22): the scheduled row remains open after its effective
date while the machine is present. An evidenced gone-write, including `PRV-13`'s cancellation
read-back, closes the episode and clears its fence; a retained gone machine can await attachment
release evidence before tombstoning. A later attempt resolution cannot reopen the closed episode.*

**A close is permanent, and the rows above apply to an open episode only** (`ADR-0021`). An
attempt under a closed episode that later settles, or is resolved under `OPS-31`, changes the
attempt and not the episode: `closed_at`, `close_reason` and the cleared fence stand, `STO-52`'s
index admits a fresh episode, and a `not_applied` on such an attempt does not put a closed episode
back in `stalled`. The writes that could race a gone-write are guarded against it: `retry`'s
`stalled → attempting` is a conditional write on `(id, state = stalled)` (`API-64`), and `OPS-42`'s
fence write is guarded on the episode being open; keep uses `API-68`'s conditional close. The gone-write row keys on the **machine's** gone-write and never on the
account's status: a machine `OPS-36` attaches under a terminated account has been observed present,
carries no gone-write, and its cleanup episode goes `stalled` — `API-63`: "That is the honest end
for it". `OPS-25` still
retains the unresolved attempt; the termination establishes that the resource is gone, not which
call made it so.

**A `stalled` episode is never retried by a timer.** A deterministic rejection repeated
automatically is the loop `OPS-39` exists to prevent. A throttle refusing the mutation before
acceptance is `failed` and stalls the episode;
a later failure of an accepted mutation follows `OPS-11`'s
"the operation's mutating request was accepted by the provider" condition. For an accepted
dated cancellation whose read-back fails, `PRV-13` instead says "the accepted attempt settles
`succeeded` as `cancellation_scheduled` with its effective date"; the episode takes the
scheduled row and keeps its fence. Neither case returns the attempt to `queued` (`F48`
records the rejected deferral). *Clarified 2026-10-11 (`ADR-0037`, Q22).*
*Amended 2026-10-08 (`ADR-0035`): the earlier blanket throttled-delete failure description is
withdrawn; the table consumes the classification and its episode/fence effects are unchanged.*
A `stalled` or `uncertain` episode is therefore the operator's to look at
(`OPS-26`): its machine may still be running and billing, and the episode is not over. A later
rate can fund it; a deletion decision already recorded by a fence is not reversed by that rate. The open episode is what keeps a later sweep from enqueuing
a **second** delete against the same machine, and a written fence is what keeps `LDG-62` from selling
runway after the deletion decision. See `OPS-41`'s ordered decision for an unfenced episode's attempt.

**`scheduled` is the row a reader will not expect.** `DOM-19` says "Passing the date
alone is no evidence of absence." While the machine is present it may still cost the operator,
including after its effective date, and the next exhaustion sweep can find it. Closing the episode there
is precisely the case `OPS-39`'s 2026-08-14 amendment warns about — "on a provider that accepts a
*scheduled* cancellation the second call can then alter or repeat the first's mutation" — reached
through resolution instead of through a reason key. So an `applied` carrying an
`effective_cancellation_date` schedules rather than closes, exactly as it would had the worker's
own call returned the schedule. *A cancellation resolves through `OPS-45`'s verbs, not through
`observed`/`absent`: those name a resource a create may have produced, and a cancellation names a
machine that already exists.*

**Nothing else clears `destroy_committed`.** The column's life is stated for every outcome in the
table, and the deliberate answer for an attempt that *did* reach the provider without ending the
exposure is that the fence **persists** — the customer keeps its satoshis and is told plainly that
the machine is being cancelled — the residual `OPS-42` accepts, not an oversight. On
the scheduled branch that is also the right answer on its own terms: runway bought past an
effective cancellation date buys no customer-metered machine time, since `LDG-38` says
"the earlier of its `effective_cancellation_date` and any gone observation" is the stop.
The machine may remain present after that date; `LDG-74` says "A machine **still present after
its date** has its meter stopped and is billing the operator". *Clarified 2026-10-11
(`ADR-0037`, Q21/Q22).*

**OPS-29** A correlator match MUST be exact. Resolution MUST NOT match on hostname, offer,
creation time or any other heuristic, because two of a tenant's own concurrent creates can look
identical, and attaching the wrong machine gives one customer another's server. Where no
correlator exists, the correct outcome is *unresolved*, not a guess.

**OPS-30** Resolution MUST be idempotent and MUST NOT race a healthy in-flight operation. A
resource bearing operation X's correlator belongs to operation X and to nothing else; a sweep
MUST NOT attach a resource whose operation is still `running` and not yielded (`OPS-8`). *"Claim"
here read "attach" until 2026-09-12; the word now names the queue take (`OPS-5`, `CONTEXT.md`).*

**OPS-31** Operator verbs MUST exist for the unresolved case, and they resolve the attempt — an
episode's `retry` (`API-64`) is a different verb on a different record (`OPS-48`): record an
observed resource by its external identifier, record that nothing was created, or
abandon the operation and accept the loss. Each MUST record who resolved it and on what
evidence, and abandonment MUST close the commitment and release it in full (`LDG-32`) **where the
operation opened one** — a create (`LDG-11`). An install, a rescue inventory,
a power action, a
reverse-DNS change and a delete open none (`API-7`'s tail), and the only commitment within reach of one is the
machine's **running** commitment, which abandonment MUST NOT touch: the machine is still there and
still consuming it. *Scoped 2026-09-02; unscoped, abandoning a failed install released the funding
of a machine that is still running, which is `LDG-13`'s unfunded machine created by an operator
verb.*

**AMENDED 2026-09-02 — those three verbs are create-shaped, and the kinds `OPS-45` governs cannot
use them** (*"five" until 2026-09-16; `PRV-45`'s release attachment made six*). `observed` names an
`external_id` that a create produced; `absent` says nothing was created.
An install, a **rescue inventory**, a power action, a reverse-DNS change, a **delete** and a release
attachment all act on
a machine that
**already exists**, so
neither verb has a meaning there and the only reachable one is `abandoned` — which is why every
install that failed after entering rescue could be resolved exactly one way, as a loss, with
`retryable: false` returned to the caller. **On a delete the create-shaped verbs are worse than
useless: `absent` reads as "the resource is gone", which for a cancellation is *success* and for a
create is *failure*** — the same word, opposite meanings, on the operation an exposure-reducing
episode hangs on (`OPS-44`). **Two further verbs therefore exist, `applied` and
`not_applied`** (`WIR-35`), which are the non-create shapes of `observed` and `absent`: the mutation
took effect, so the operation settles `succeeded`; or it did not, so it settles `failed`. `abandoned`
remains for the case nobody can establish. **`not_applied` MUST be refused, on a `rootfs_via_rescue`
or `raw_disk` install only, where `OPS-45`'s write-started marker is set** — a partially written disk
is not "nothing happened", and the verb would record on `STO-19`'s evidence trail that the mutation
did not take effect, which is false. *It read "tells a caller its data survived" until 2026-09-15;
the caller sees no resolution verb (`API-20`) and reads the disk from `WIR-9a`'s `disk_effect`
instead.* There the
honest verbs are `applied` or `abandoned`. *The scope was absent until 2026-09-04, and it is the
difference between a rule and its opposite: on every other kind `OPS-45` sets that marker when the
provider call is **dispatched**, so the refusal covered every operation an operator could ever be
asked to resolve. `WIR-35` carries the same rule for the wire; this sentence is the engine's copy of
it, and the first correction reached only the wire.*

*Amended 2026-10-08 (`ADR-0035`) and 2026-10-09 (`ADR-0037`, Q14): for a release resolved
`applied`, `PRV-45` owns the attachment effect: "A successful completed release with no
effective date MUST write the row's `released_at`"; a result with an effective date stores that
date instead. `LDG-38` owns the exit write. `OPS-48` owns episode and fence transitions.*

**And an operator MUST NOT be the first resort here.** `OPS-45` requires the engine's own record of
whether a write began to be consulted before any of this: most install failures never reached a
disk, and those are deterministic outcomes, not questions for a human.

*Both enumerations above said "an install, a power action, a reverse-DNS change and a delete" until
2026-09-03, and the header counted them as three. **Rescue inventory was the missing member**, in a
set `OPS-45`, `WIR-35` and `05-persistence.md` all state as five. It is not a harmless omission in
either place: `OPS-11` classifies a rescue inventory with `install` precisely because it can strand a
machine in rescue, so it reaches `needs_reconciliation` and `CNF-201` tests that it does — after
which a builder following this list would find `applied` and `not_applied` unavailable for it and
resolve it the one way this amendment exists to abolish, as `abandoned`. **The defect was removed for
four kinds and left standing for the fifth.** The commitment sentence had the mirror gap: rescue
inventory fell between "a create or an adopt" (as the sentence then read), which opens a commitment,
and an enumeration that did not name it, so the requirement gave no rule for the one case it did
not mention.*

**OPS-45** **The engine knows whether it started writing, and that knowledge MUST be recorded and
used before anyone asks a human.** `OPS-11` sends an install's `integrity` failure to
`needs_reconciliation`; `RSC-3`'s host-key abort is an `integrity` failure that happens **before the
connection is made**, with nothing written and the machine's disk untouched — and `OPS-31`'s verbs
could only ever call that outcome "abandoned". So the differentiator's most security-critical
success case (a pinned key that did not match, aborting exactly as designed) ended as an
operator-resolved loss.

**This requirement governs the kinds that act on a machine that already exists — install, rescue
inventory, power, reverse DNS, delete and release attachment (`PRV-45`) — and nothing else.** It does **not** reach `create`:
there is no machine yet, the question is whether a *resource was produced*, and the answer
comes from `OPS-27`'s correlator search rather than from anything the engine can record about
itself (*except, since 2026-10-17, the null `about_to_order_at` that `OPS-15` settles on a restart,
since 2026-10-18, a failure the worker records before any step-9 request (`OPS-11`'s create row), and,
since 2026-12-28, an order request the driver states never left (`OPS-11`); see the notes below*). Nor does it reach `suspend_tenant`, which mutates no provider (`OPS-11`). *Until
2026-09-08 this sentence excluded `adopt` on the same grounds, which were false for a machine that
already exists; adopt is withdrawn (`ADR-0020`).* **Scoping this is
not a formality**: read unscoped, "the marker is unset, so settle `failed`" would settle every
ambiguous create as a deterministic failure, which deletes `OPS-27`'s resolution, `OPS-33`'s
negative window, `OPS-36`'s late attach and `LDG-39`'s whole fee table in one sentence — the
correlator exists precisely because a dispatched create's own execution cannot establish whether the provider produced a resource.

*Amended 2026-10-17 (`pv-k4l`; panels r56 and r56b, `docs/research/panels-2026-10/r56/` and `docs/research/panels-2026-10/r56/r56b/`): the execution-only argument above applies after step 8 may have committed. `OPS-15` now says "A create found `running` at startup with `about_to_order_at` null MUST be settled `failed`, on a restart only." The column is not a marker; only its null, read by that restart pass before any step-9 mutation could have begun, settles anything. A set column leaves the create on the ordinary ambiguous path (`ADR-0042`).*

*Amended 2026-10-18 (`pv-qga`; panel r57, `docs/research/panels-2026-10/r57/`; `ADR-0043`): extended the scope pointer. A worker-recorded failure also settles a create under `OPS-11`'s create row, reading neither the column nor a marker, even when the column is set (after step 8 is acknowledged or after a lost step-8 reply): `OPS-11` says "Any create failure the worker records before any step-9 request (before any per-order key upload or order request) MUST settle `failed`, whatever its kind." The 2026-10-17 note's "only its null, read by that restart pass before any step-9 mutation could have begun, settles anything" and "A set column leaves the create on the ordinary ambiguous path" now describe the restart path only.*

**The engine MUST persist a write-started marker on the operation**, at the moment a phase begins
that could have altered the machine, and before that phase runs:

| Kind | The marker is set when |
|---|---|
| install, `rootfs_via_rescue` | the provider's OS installer is started (`RSC-25` verifies the digest first, so nothing before that point has touched the disk) |
| install, `raw_disk` | the first byte is written to the target device (`RSC-28`) |
| install, `provider_native` / `provider_catalogue` | the provider's rebuild call is dispatched |
| power, reverse DNS, delete, release attachment | the provider call is dispatched |
| rescue inventory (`RSC-38`) | **never** — it writes nothing to a disk by construction, so its whole classification turns on the second marker below |

**Entering rescue is itself a mutation, so a second marker is required and the two are read
together.** Activating rescue reboots the machine into another operating system (`PRV-15`) and
`PRV-22` makes *failure* of the exit always ambiguous — so "nothing was written" is not on its own
"nothing happened". The engine MUST therefore also record **whether the rescue session it opened
was closed without error** — `rescue_exited_cleanly` (`05-persistence.md`), three-valued: **null**,
the column before its first write, which says no session was opened (*reworded 2026-09-19; it read
"where begin rescue was never dispatched"*); **false, written before begin rescue (`PRV-15`) is
dispatched**, as the write-started marker is written before its phase, and standing while the
session is open, where the exit fails and where the operation dies before reaching it; **true**
when the driver's end-rescue call returns success. A dead process writes nothing, which is why
`false` precedes the session and not the exit: it is what lets `OPS-15`'s pass render `rescue_exit:
"unknown"` (`RSC-19`, `WIR-9a`). `false` is the conservative value as much as the open-session one:
a process that dies between that write and the dispatch leaves `false` over a machine that was
never rebooted into rescue, and the column does not separate that row from one whose session is
still open. Null is the only value that means no session was opened, and `false` moves to `true`
and never back. **A driver's report that it cleaned up after a partial activation (`PRV-18`) does
not move this marker**: the engine did not open the session and did not close it. On failed
deactivation `PRV-18` reports "the identifier of the rescue environment left behind"; on failed
eligible-key deletion it reports "the identifier of the key left behind". `PRV-18` also says "A key
deliberately retained while deletion is ineligible is not a failed cleanup." Those reports are
operator-facing facts, not the engine's record of its own execution. *Until 2026-09-16 this read "set when the driver's
end-rescue call returns success, left unset when it fails or when the operation dies" — the
classifier's two-way question standing where the column's three values belonged, and no sentence
said when the column was written; a never-attempted exit was a third case until `RSC-18` was
withdrawn, 2026-09-15. Four readers converged on the pre-dispatch write.*

**An operation settles `failed` — deterministically, with no operator and no reconciliation — when
the write-started marker is unset *and* either no rescue session was opened or the one that was
opened was closed without error.** In that state the engine has positive evidence from its own
execution that the disk is untouched and the machine is back where it started. This rule classifies a failure a
worker recorded; an operation interrupted rather than classified is `OPS-15`'s, whatever the markers
hold, and after a restore `STO-54` quarantines it on the same footing (*scoped 2026-09-16*). Everything else
follows `OPS-11`'s classification, and resolution then
proceeds by `PRV-29`/`PRV-36`'s provider evidence where the driver can produce it, falling back to
`OPS-31`'s `applied`/`not_applied`/`abandoned` where it cannot.

**The marker means two different things across the table above, and only one of them can foreclose
anything.** On `rootfs_via_rescue` and `raw_disk` it means **the destructive phase was allowed to begin** — the
installer invoked, or the first write issued — and from then on the machine's old contents MUST NOT
be represented as preserved, whatever the outcome. The marker is written before the phase runs, so
it establishes that preservation is no longer proven, not that a byte landed: a process that dies
between the write and the phase leaves a set marker over an untouched disk, and nothing later can
tell the two apart (*reworded 2026-09-15; it read "bytes have reached the disk"*). On `provider_native`, `provider_catalogue`, power, reverse DNS, delete and release
attachment it means only
that **a request was dispatched**, which is a fact about this process and not about the machine: a
rebuild the provider never began, a power call it dropped, a delete whose response was lost, all set
the marker and all may have changed nothing. *Recorded 2026-09-04 because a single column carrying
two meanings was read as carrying the first one everywhere — see `WIR-35`, where it made
`not_applied` unreachable on every kind whose marker is set at dispatch, which is every kind that
accepts the verb except the two rescue-based install variants.* Where the marker means
dispatch, whether the mutation landed is exactly the question `OPS-31`'s resolution exists to
answer, and it is answered from the provider (`PRV-36`'s evidence sources), never from this column.

**The markers are per operation, and nothing clears them** (amended 2026-09-08, `ADR-0017`). An
operation is one attempt; a later attempt on the same machine is a fresh operation with unset
markers of its own, so "did **this** attempt dispatch" is answered by this row and no other. *Until
today the dispatch-kind marker was cleared when the same record was re-run, so a second attempt
stopping short did not inherit the first's ambiguity; a settled or unresolved record is no longer
re-run (`ADR-0017`), and there is nothing to clear. A record claimed again after an `OPS-8` defer
is the same attempt continuing under a new claim number (`OPS-6`), and its markers stay.*

**The pinned-host-key abort is the case this exists for.** `RSC-3` refuses to connect when the trust
decision cannot be made — the security-critical decision in the whole workflow, working exactly as
designed — and with the rescue exit succeeding, the machine is back in its installed
system with nothing written. That is a clean, deterministic refusal, and it was reaching
`needs_reconciliation` and then an operator's `abandoned`. **Where the same abort is followed by a
failed rescue exit it stays ambiguous**, because the machine may be sitting in rescue with a
temporary credential registered — which is `PRV-22`'s point and is a fact about the *machine*, not
about the disk.

**Both markers MUST survive the payload purge** (`ADR-0005`, `OPS-2`). They live in named columns on
the operation (`05-persistence.md`), which is what `OPS-11` and `OPS-31` read; the copy in
`request_summary` is a **convenience copy for an operator reading a resolved record**, and the
columns are authoritative. *Stated because one fact with two homes and no authority rule is how
`SEC-46`'s amendment came to ship claiming it had applied.*

**What outlives the operation is the disk, not the marker.** A `rootfs_via_rescue` or `raw_disk`
install whose marker is set may have altered the disk, and no later operation that stops short
re-establishes that it did not; it is read from that operation's row, which `STO-14` retains
as any settled row. `rescue_exited_cleanly` describes **the machine as that operation left it**,
and a later operation that exits rescue cleanly genuinely repairs what a previous one left open,
recorded on its own row.

A worker's write of either is guarded like any other worker write (`STO-3`), and MUST report
whether it affected a row — a worker that has been overtaken MUST NOT record that it began writing;
it exits. **The write sets the marker only where it is null** — `COALESCE(write_started_at, now)` under the
worker guard, never a guard on the marker being null (amended 2026-09-12, `ADR-0022`): a repeat
after a lost reply then affects a row and moves nothing, where a null-guarded write would affect
no row and read as overtaken. The second marker has two writes of the same shape (*2026-09-16*):
`COALESCE(rescue_exited_cleanly, false)` before the begin-rescue dispatch, and `true` on the
end-rescue success, idempotent by value; both under the worker guard, and each acknowledged by the
store before the provider call it precedes is made.

**OPS-32** **AMENDED 2026-08-12 — it is now a MUST, and it keys on the wrong thing no longer.**
Periodic reconciliation MUST run across each provider account independently of any stuck
operation, comparing what the provider reports against what this system believes exists. It
catches drift no operation record would reveal: machines created by hand, machines deleted behind
the system's back, and orphans from an operation whose correlator search was given up on.

**AMENDED 2026-09-02 — the sweep records what it saw, it does not only report it.** Where the sweep
finds a machine this system believes exists and the provider does not, it MUST write that
observation to the machine row — the state and `machines.state_observed_at` (`STO-48`) — in the same
pass. **Only a pass that enumerated the account completely may record an absence.** A sweep that
paginated part way and then yielded to `rate_limited` has seen a subset, and treating that subset as
the account would record every unlisted machine as gone — stopping their meters and closing their
commitments across a whole account, on a throttle. An interrupted pass MUST record nothing about
absence; what it observed *present* it may still record.

**Amended 2026-10-10 (`ADR-0034`, Q20).** A complete pass MUST write the observed state
and `machines.state_observed_at` (`STO-48`) for every managed machine it observed present.
The interrupted-pass permission above remains a permission. A failed read establishes no
observation for the machine that read failed to observe; a failed direct absence confirmation
cannot record absence. Successful present observations from earlier pages remain eligible
under the interrupted-pass rule.

The sweep's gone-write is an exit under `LDG-38`. Provider enumeration and the direct re-read below
remain outside the primitive (`LDG-69`).

**And it may record an absence only about a machine past `PRV-36`'s effective visibility window for
that provider** — `max(declared, max(observed))`, not the declaration alone (`ADR-0018`; this
sentence read "declared" until 2026-09-08) — measured from the end of the create call's wait,
its reply or deadline expiry after a lost reply. *Amended 2026-10-09 (`ADR-0037`, Q13).*
*Added 2026-09-04. The sweep's listing is a read of provider state, and `PRV-36`
reads "a read of provider state is not authoritative about a mutation the driver issued until that
provider's effective visibility window has elapsed". Nothing drew the line to here, so a machine created seconds before
the sweep, whose create the provider's listing had not yet caught up with, was recorded gone:
`LDG-74` stopped its meter, `LDG-32` closed and released its commitment, and the machine went on
running and billing the operator with no funding behind it and nothing scheduled to look again.* A
machine inside the window is not evidence either way and MUST be skipped, not deferred to a second
opinion; the next pass has evidence.

The sweep MUST also visit attachments of every machine still retained by `STO-18`, including a
machine already recorded gone. It uses `PRV-45`'s attachment listing and direct non-mutating
attachment read. Only a complete account pass, a complete attachment listing for that machine,
and a direct absence for a missing billable attachment
permit an observation transaction: write `released_at` at the observation instant and perform
`LDG-38`'s exit write in that transaction. An interrupted or `rate_limited` listing, or a direct
read that finds the attachment or fails, writes no absence. This does not dispatch a release
mutation or change the machine's state. `LDG-32` owns commitment closure and `STO-18` remains
the tombstone gate; an operator still initiates a `manual` cleanup where one is required.
*Amended 2026-10-09 (`ADR-0037`, Q14): automatic attachment absence confirmation.
Amended 2026-10-12 (`ADR-0037`, Q28): on Robot, attachment listing and direct reads
MUST use `GET /ip` and `GET /subnet`, never `GET /server/{n}`. A successful attachment
endpoint read during a failed account pass does not establish a complete pass or authorize
absence writes.*

**A missing machine MUST be re-read directly before its absence is recorded.** The listing narrows
the candidates; it never establishes one. *Added 2026-09-04, replacing a pass-start eligibility
cutoff drafted the same day — which was strictly weaker, because the problem is not only timing.*
**Pagination is not a snapshot.** A live machine can move from an unread page onto one already read
when another resource disappears ahead of it, and a create dispatched before the pass began can
attach locally after its page was fetched. Both survive any age test, and the traversal is
*complete* in each case — so the completeness guard above does not see them either, and a running
machine is recorded gone, its meter stopped and its commitment released. A direct read of
`(provider_account, external_id)` answers the question the listing only suggested, costs one call
per candidate rather than per machine, and is needed anyway on any provider that does not promise
snapshot-consistent pagination — which is all of them.

**It is `PRV-36`'s window and NOT `OPS-33`'s negative window, and the two must not be conflated.**
`OPS-33`'s bounds a **correlator search** for a create whose outcome is unknown — derived from a
provider's allocation behaviour, and on Hetzner Robot bounded by how quickly a human looks
(`PRV-33`). Binding absence detection to it would let a machine the provider terminated in its first
hours go on billing its customer for that whole window, while `LDG-74` says "The stated interval bounds only the scheduled wait to a pass; a complete pass and successful direct confirmation then establish absence". `PRV-36`'s window is
listing lag — eight seconds against live DigitalOcean — which is the quantity actually in play here.
**A machine with no create of its own has no window at all**: a late-attached machine (`OPS-36`)
was observed present at the provider before it became a record here, so an absence is evidence
about it from the first pass. `LDG-74` is why the write exists at all: `DOM-8` says
"`OPS-32`'s account sweep reads each provider account independently of any caller and MUST
write what it saw (state, and `machines.state_observed_at`, `STO-48`)". Present
observations and confirmed absences update the cache without a caller. The cache does not
authorize destruction (`DOM-8`). **This sweep's stated interval is therefore a money
parameter** (`OVR-19`); `LDG-74` qualifies the customer-billing tail when the sweep yields
to `rate_limited` or waits for confirmation.

**A machine is unrecorded when it is absent from the `machines` table by
`(provider_account, external_id)`** — *not* when it bears no correlator. The previous wording
would have reported as unrecorded, on every sweep forever, **every Hetzner Robot machine** (whose
correlator lives on the order, never on the server) —
a 100% false-positive rate on the dedicated product line this specification exists for. An
unrecorded machine MUST NOT be auto-attached to any tenant (`OPS-29`); it is reported to the
operator. *The word was "unclaimed" until 2026-09-12; "claim" now names the queue take (`OPS-5`),
and this is the adopt sense `CONTEXT.md` flags.*

**A pay-first order that shows no payment is not an unrecorded machine** (*added 2026-12-28*). A
provider can list an order as a machine before the order is paid (`PRV-51`). While the commitment of
the order's create is open, a listed machine that the create's record names is left out of the report
in two cases: the create is still at work, or it waits in `needs_reconciliation` with nothing that
shows a payment. The commitment holds the cost, and the order makes no solvency check incomplete
(`LDG-40`). An order *shows a payment* where the evidence retained under `PRV-51` has any of these: the
provider's record of an invoice of that order paid, an observed delivery, or a settlement outside the
approved payer. `PRV-51` says "the payer's report alone does not" make an invoice paid, and it does
not here. **An order that shows a payment while its create has stopped MUST be reported**: the
operator has paid for a machine that no row records. So MUST an order still listed after `OPS-33`
released its commitment.

It was raised from SHOULD because `OPS-33` releases a customer's commitment on the promise that a
late-appearing machine will be *detected as the operator's own problem*. A MUST that gives money
away, compensated by a SHOULD that recovers it, is not a bounded loss — it is an unbounded one
with an optional remedy.

**AMENDED 2026-08-31 — a MUST that money depends on may not have an unstated cost.** The deployment
MUST state the sweep interval; the sweep MUST paginate the provider listing rather than assuming one
response; it MUST yield to `rate_limited` rather than retrying into it (`DOM-17` carries that kind
because providers throttle, and a sweep that trips the limit degrades every tenant's operations in
that account); and it MUST NOT delay caller-initiated work, except the
creates in `OPS-15`'s startup wait (*amended 2026-12-20, `ADR-0057`*). Each first pass after a start
is scheduled on its own under these same rules: it yields to its account's throttle, and
caller-initiated work on that account goes first. **Its lookup is by
`(provider_account, external_id)`**, which `STO-17`'s cross-tenant constraint supplies as an index —
stated there as a constraint and now listed as an index, because the `machines` index list leads
with `tenant_id` and the sweep does not have one.

**The sweep also covers imported images** (`ADR-0013`): an image tagged with an operation's
correlator whose operation has settled or vanished is caller data the deployment promised to purge,
so it is **deleted** rather than reported. That is the opposite remedy from an unrecorded machine, and
the asymmetry is the point — one is a customer's running server, the other is a copy of a customer's
operating system sitting in the operator's account. *A delete may answer that it already happened;
`OPS-11`'s goal-state rule makes that a success.* **And temporary key resources** (*amended 2026-10-09, 2026-10-11 and 2026-10-12, `ADR-0040`*): a key resource carrying an operation id as its name or tag (`PRV-9`) MUST be deleted by the sweep when, and only when, `PRV-9` permits it: apply `PRV-9`'s temporary-key cleanup rule, which owns which keys are eligible and which are kept and reported. Only a complete account pass deletes a key (*amended 2026-12-19, `ADR-0056`*): a pass that yielded to `rate_limited` deletes nothing, since each delete would be a further request into that throttle, and leaves each key to the next complete pass. `PRV-9` also says "On failure before acceptance, the driver MUST delete only a temporary key that its own operation successfully registered." The provider-side registration is distinct from the recovery private key (`RSC-19`).

**OPS-33** **Amended 2026-10-09 (`docs/research/provider-verify-2026-10.md`, V7, retrieved 2026-10-06): Robot transaction listings on both ordering channels cover "within the last 30 days" [observed — Robot-WS, 2026-10-06]. The automatic-recovery horizon leaves a margin because rolling versus calendar alignment is unspecified; it does not alter the measured negative window or the matched-in-progress qualification below.** A negative search MUST NOT reserve a customer's balance indefinitely. Once a bounded
negative window has elapsed, the commitment MUST be closed and released in full even though the
operation remains open, and `OPS-32`'s account sweep MUST continue searching for the correlator
indefinitely afterwards. `OPS-36` governs what happens if the machine then appears.

**Amended 2026-10-08 (`ADR-0035`): the negative window MUST NOT run against a matched order
that is still in progress.** That positive match is not a negative search, even before it yields
a resource for a direct read. While it remains in progress, the create stays unresolved and this
window cannot release its commitment. This adds no timeout on an in-progress order; for a dedicated server
`OPS-53` has one that the caller chose (*2027-01-01, `ADR-0067`*).

**Where a provider channel has no verified correlator** (`PRV-33` — Hetzner Robot's **standard**
channel is the live case after `PRV-30` disqualified its `comment` field; its auction channel
passed `CNF-180` on 2026-09-04), the window MUST still be bounded and the commitment
MUST still be released on it, but the search it bounds is an **operator** search, not an automatic
one. The release rule does not weaken: a customer's satoshis are not held hostage to how quickly a
human looks.

*Amended 2026-12-13 (`ADR-0050`): on a pay-first channel the window releases the customer's
commitment as above and resolves nothing about the operator's payment, which stays open in the
payer's record until the provider's record shows the invoice paid or `PRV-51`'s step 6 shows it
unable to settle. A payable invoice alone is no positive match. A retained match to a paid
order provisioning a machine is positive evidence under the in-progress rule above.
`LDG-39` says "An invoice that is still payable after release may become an operator cost."*

**The window MUST be derived per provider from that provider's own allocation behaviour.** An
earlier version said "on the order of hours", which is wrong for the product that matters:
robot-style dedicated orders poll through an `in process` state with no documented bound, and
`08-provider-notes.md` records a 30-day transaction listing precisely because orders stay
resolvable that long. Cloud VMs allocate in seconds; a dedicated order may not resolve the same
day. **A single figure across providers is guaranteed to be wrong for one of them, and it is
wrong in the direction that costs the operator a setup fee plus a period cap.**

The reasoning is about **who carries the residual risk**, not about confidence in the search.
Releasing early moves the risk from the customer to the operator: a machine that appears late
appears as an *unrecorded machine in the operator's own account*, which the sweep detects and
which immediate cancellation bounds to a setup fee. That is a cost the operator can see, price
and absorb. A frozen balance is a cost the customer can neither see nor escape, and for an agent
buying compute it is indistinguishable from theft. Where the two are in tension, the operator
takes the visible loss.

The window MUST be recorded per provider and MUST be derived from measurement rather than
assumed. For the robot-style ordering shape it interacts with the transaction listing window
(`08-provider-notes.md`): past that horizon automatic resolution is impossible and `OPS-31` is
the only road, but a negative search releases its commitment under the bounded window above.

## Worker algorithm

```
startup:                                          # STO-13, OPS-47, OPS-15
    # STO-13: "A schema outside that declared range MUST cause non-zero exit."
    if not supported_schema(schema_version()):
        exit_nonzero()
    incident = open_restore_record()              # STO-56: an open record means this process
                                                  #   continues that incident, whatever ended
                                                  #   its predecessor (STO-54)
    if not take_startup_lock(bound):              # STO-51: session-scoped, held for life
        exit_nonzero()                            # OPS-47: another engine is already here
    if not advance_generation(bound):             # OPS-15, OPS-50: first write after the lock;
        exit_nonzero()                            #   timeout, store error or lost reply -> exit
    n = run_startup_pass(                         # suspend_tenant -> queued on restart, and on
            restoring = incident is not None)     #   a restore once STO-54's freeze has lifted
    log(n)                                        #   for it (until then they wait); the queued
                                                  #   irreversible kinds are quarantined only
                                                  #   while step (2) is unmarked, STO-54
    # refresh -> failed; restart-only null-column creates -> failed with atomic release.
    # OPS-15 owns the exceptions and their exclusions.
    begin_resolution_sweep()                      # OPS-27
    for account in accounts_to_read():            # not terminated, not under PRV-41's stop
        begin_account_pass(account)               # OPS-15: every account's creates wait until an
                                                  #   OPS-32 pass begun by this process completes
    # once every first pass has ended: log the startup summary (OPS-15)

loop:
    op, mine = claim_next_queued_operation()      # OPS-5: atomic, marks running; passes over a
                                                  #   create in its account's startup wait (OPS-6)
    if op is none:                                # OPS-6: increments and returns claim_number
        idle_sleep(); continue                    # a lost reply here is fatal: exit (OPS-49)
    if claim refused by the per-machine index:    # STO-51: another running op holds the machine
        defer(op, delay); continue                # OPS-8: never left queued, number unchanged

    outcome = execute(op)                         # OPS-21: a survived stop that cancels execute
                                                  #   records a cut-off conflict within the
                                                  #   Stop-record bound (parent: defer)
    # inside execute, a phase RSC-41 names runs with yielded_at set; clearing it is
    # a conditional write the index may refuse, in which case defer(op, mine, delay)
    # (OPS-8)
    # every store write below is retried as a whole transaction under OPS-49
    # a survived stop that did not cancel execute, during an absorbed read or after
    # execute returns, is recorded by the settle write below (OPS-21)

    if outcome is success:
        ok = finish_success(op, mine, result)     # guarded (id, running, claim_number = mine)
    else:                                         #   or (already this outcome), STO-3
        if classify(op, error) is ambiguous:
            ok = finish_needs_reconciliation(op, mine, error)
        else:
            ok = finish_failed(op, mine, error)

    if not ok:                                    # affected no row: something else moved it —
        exit()                                    # a restart, or a later claim (OPS-22)
```

A settled-state write affecting no row means something that was not this execution moved the
operation — `OPS-15`'s startup pass after a restart (after a restart, `OPS-50` refuses an
earlier engine's write before its guard), or a later claim after a defer — so the worker stops
there. `OPS-50` says "MUST read `STO-59`'s row `FOR SHARE` as its first statement" and "Where
the values differ, the transaction MUST roll back".
A repeat of its own write, after a lost reply, affects one row and is success (`STO-3`).
`OPS-42`'s fence writes a machine row and carries no such guard; against a second engine it
carries `OPS-50`'s generation check, as every engine write does. `OPS-50` lists "`OPS-42`'s
machine-row writes". *This sentence named `OPS-45`'s
markers beside the fence until 2026-09-12; they are `operations` columns and are guarded like
any worker write.*

**OPS-21** `execute` MUST be cancellable. A cancellation of `execute` that the engine survives
MUST be recorded before the engine exits, for every operation kind, subject to the bounded
abandonment, later-stop and superseded (`OPS-50`) exits below. “Survives” means the process
outlives the stop. A kill or crash records nothing; at the next start, `OPS-15` says "the engine
MUST move every `running` operation to `needs_reconciliation`", subject to its exceptions. A
stop that arrives while a store transaction inside `execute` is in flight or repeating under
`OPS-49`, such as `OPS-43`'s step-8 transaction or an `OPS-45` marker write, is the cancellation
being recorded. A transaction already sent MAY finish, since `OPS-49` says "the server decides
every statement's fate before the client does"; the worker MUST NOT repeat it or begin anything
it precedes, and makes the record. The worker MUST NOT pursue the record past the Stop-record
bound (`OVR-19`), and the engine MUST NOT wait for it past that bound.

The worker classifies a recorded cancellation under `OPS-11` and makes its record write: the
guarded write of `OPS-22`, except for a parent, whose record write is the defer below. The
recorded error is a cut-off `conflict` with `details.reason: "cut_off"` (`WIR-9a`), for every
kind whose record write is the guarded one, whether the row settles `failed` or enters
`needs_reconciliation`. Where a recorded cut-off enters `needs_reconciliation`, the mutation's
outcome is unknown and `OPS-13` applies: `OPS-13` says "the error details MUST record what was
attempted, any provider-side identifiers that were created". Alongside `details.reason: "cut_off"`
the error MUST carry `details.attempted`, the operation's `kind` as `WIR-10a` spells it (`WIR-9a`
lists the values), and any such identifiers. `PRV-5` says "Known acceptance MUST
remain `true` on every later error, whatever its kind": `details.accepted: true` MUST be retained
once the driver has observed the `2xx` status of the operation's own mutating request, which for a
create is the order request and never the preceding key upload (`PRV-5`). Observing the status is
enough: this includes a stop that cuts off a streaming `2xx` response body. A stop before that
status is observed, or during a create's key upload, MUST NOT record `details.accepted: true`.
A provider call abandoned mid-flight whose failure enters `OPS-11`'s classifier is exactly the uncertainty this design exists to represent.
For a create, a cancellation of `execute` recorded before step 9 is the exception, under the
create row. `OPS-11` says "Any create failure the worker records before any step-9 request (before any per-order key upload or order request) MUST settle `failed`, whatever its kind."
The other classification pointers are `OPS-11`'s install row, "while `OPS-45`'s two markers say
the disk is untouched and no rescue session was left open", rescue inventory's "Same rows as
`install`", the last row's "any failure the worker records while `OPS-45`'s write-started marker is unset", and
refresh's "Always `failed`". The kind's row owns the outcome, including where
it reads ambiguity.
Where the row reads `OPS-45`'s markers, the record MUST classify against the markers its own transaction reads, since a marker write whose reply was lost may have committed.

The record write MUST NOT be cancelled by the cancellation that stopped `execute`.
Store errors in that write use `OPS-49`'s whole-transaction loop, "the component MUST repeat the
**whole transaction**".
A later stop, one arriving after the stop being recorded and before that record lands, ends the record as an exit without worker classification at any point: before the record's first transaction, during it, or while `OPS-49` repeats it; the worker MUST NOT repeat a record transaction already sent when that later stop arrives.
The sent transaction's fate is the server's: `OPS-49` says "the server decides every statement's fate before the client does".
For the retry-loop exit, `OPS-49` says "A worker cancelled during the retry loop stops retrying and exits".
Its store-error exit also classifies nothing: `OPS-49` says "on exhaustion the outcome in hand is
thrown away and `OPS-15` classifies the row as interrupted".

A loss of the connection carrying `OPS-47`'s startup lock is not a later stop: `OPS-47` says
“treat the loss as a stop of every worker not already recording one”. For a worker still in
`execute`, this requirement's cancellation rules apply, including the stop that “MUST NOT cancel
`execute`” and the parent's defer, which “records no error”; for one whose `execute` has
returned, its settle write records it; it ends no record already pending. A stop that arrives
after the engine detects the loss and before that record lands is a later stop. `OPS-50` says “A
refused generation check ends recording without another attempt; an earlier attempt may already
have committed with its reply lost.”

The Stop-record bound is measured from the stop, counts every repeat including serialization failures, and never resets.
This includes the repeats of which `OPS-49` says "do not consume the bound"; that bound is the
Store-retry bound, independent of this one. The Stop-record bound runs until the record lands
and covers connection, execution, commit, read-back and backoff together. On expiry the worker
MUST abandon the record, and the engine MUST log loudly, naming every operation whose record
it did not see land, and exit. For the lost-reply case see `OPS-49`: "unless the bound's last
repeat committed and its reply was lost"; a row still `running` goes to restart recovery as
after a crash. There is no ordering constraint between the Stop-record bound and the
Store-retry bound: whichever ends first ends the record, with the latter's exhaustion exit
unchanged. The deployment's supervisor MUST wait at least the Stop-record bound after a stop
before it kills the engine. A kill before the record lands is a crash.

A cancelled `suspend_tenant` parent MUST be returned to `queued` with `available_at` advanced at any point in its fan-out, subject to the same Stop-record bound and exits.
This is the write `OPS-49` gives a waiting parent, "returned to `queued` with `available_at`
advanced — the same write as `OPS-8`'s defer, though nothing refused it", which `STO-3` guards
"on `(id, status = running, claim_number = mine)`". It records no error.
Its next claim continues as `OPS-15`'s re-queued parent does, "resuming its fan-out from wherever
it stopped"; that re-sweep "is idempotent by `OPS-39`'s dedup" (`OPS-15`), so it enqueues no
child twice.

`execute` returns only once the outcome its settle write records is final, so every provider
call that outcome depends on is made inside `execute`. For a create, the worker's settle-time
verification is inside `execute`: `OPS-27`'s correlator search and its confirming read, so a
stop during either is the cancellation being recorded. `PRV-13c`'s post-order read in that
settlement pass and `PRV-13`'s direct read after an accepted dated cancellation are also inside
`execute`, and their failure leaves the outcome in hand. `PRV-13c` says "A failed post-order
read of any kind, `rate_limited` included, MUST NOT enter `OPS-11`'s classifier and MUST NOT
change the create's settlement." `PRV-13` says "If the machine remains present, or this read
fails for any reason including throttle, authentication, network error or deadline expiry, the
accepted attempt settles `succeeded` as `cancellation_scheduled` with its effective date." A
stop the engine survives after a create's settle-time confirming read succeeds, or after a
delete's cancellation is accepted with an effective date, and before `execute` returns MUST NOT
cancel `execute`. The worker still makes the read that follows, the stop ends it at once as a
failed read unless it has already completed, `execute` returns the outcome that read gives, and
the settle write records the stop as it records a stop after `execute` returns. A stop the
engine survives that arrives after `execute` returns and before the worker's settle write lands
MUST be recorded by that settle write, under the shielding below, and the Stop-record bound and
exits that apply to a recorded cancellation. The settle write that records a stop after
`execute` returns MUST NOT be cancelled or abandoned by that stop. This holds before that
write's first transaction, during it and while `OPS-49` repeats it, whether the repeats began
before the stop or after it, until the write lands or affects no row (`OPS-22`). The record of a
stop after `execute` returns is the guarded write the worker would have made without the stop,
settling the outcome in hand with that outcome's own error, if it has one, and with a failure
classified under `OPS-11`; it is not a cut-off `conflict`. For a `suspend_tenant` parent that
`execute` left waiting on its children, that write is the defer above, which records no error.
The Stop-record bound and its expiry exit, the later-stop exit, the Store-retry bound's
exhaustion exit, the superseded exit (`OPS-50`), the lost-reply case and the supervisor's wait
apply to the record of a stop after `execute` returns as they do to a recorded cancellation; the
cut-off classification and its reason do not, nor does the rule against repeating a transaction
already sent inside `execute`. `OPS-50` says "the engine MUST log loudly that it was superseded and exit non-zero at once". A stop that arrives after a stop has cancelled `execute`, before
that cancellation's record lands, is a later stop under that record's rules, not a stop after
`execute` returns.

*Amended 2026-10-18 (`pv-qga`; panel r57, `docs/research/panels-2026-10/r57/`; `ADR-0043`): pointed the recorded cancellation at the create row; the retry-loop exits remain exits without worker classification.*

*Amended 2026-10-18 (`pv-tst`, `pv-f7a`; panels r58 and r58b, `docs/research/panels-2026-10/r58/` and `docs/research/panels-2026-10/r58/r58b/`; `ADR-0044`): required a bounded, shielded record of a survived stop and a parent defer; assigned the cut-off reason.*

*Amended 2026-10-18 (`pv-tst`; panel r58c, `docs/research/panels-2026-10/r58/r58c/`; `ADR-0044`): a stop during a store transaction inside `execute`, repeating or not, is the recorded cancellation; the record reads the markers its own transaction sees.*

*Amended 2026-10-19 (`pv-zbp`; `ADR-0044`): placed outcome-dependent provider calls within the cancellable execution and extended stop handling to settlement; kept a stop after a cancellation of `execute` a later stop of its record.*

*Amended 2026-10-19 (`pv-zbp`, `pv-ilb`; panel r59, `docs/research/panels-2026-10/r59/`; `ADR-0044`): a survived stop during a read whose failure leaves the outcome in hand ends that read as a failed read and is recorded by the settle write, not as a cut-off.*

*Amended 2026-10-20 (`pv-gq8`): extended the later-stop exit to every point before the record lands, with a sent record transaction left to the server and not repeated; the after-return paragraph's exclusion names the transaction sent inside `execute`, so the later-stop exit's no-repeat clause reaches both records.*

*Amended 2026-10-23 (`pv-9j6`; panel r64b; owner decision “Yes, settle failed (Recommended)”; `ADR-0046`): added the last row to the classification pointers.*

*Amended 2026-10-24 (`pv-buc`; panel r66e, `docs/research/panels-2026-10/r66/r66e/`; owner decisions “Yes, R (Recommended)” and “Adopt; one combined Run”; `ADR-0047`): recorded lock loss and included the generation-refusal exit.*

**OPS-22** **AMENDED 2026-09-12 (`ADR-0022`) — the guard is the status and the claim number, a
repeat is admitted, and zero rows has one meaning.** A **worker** recording a settled state MUST
do so guarded on that operation still being `running` under the worker's claim number, with
`STO-3`'s repeat-admitting branch (`OPS-3`, `OPS-6`); a resolution transition out of
`needs_reconciliation` is made by no worker and is guarded by `STO-19`'s write-once columns
instead. A repeated write after a lost reply (`OPS-49`) affects one row and changes nothing, and
is success. Where the guarded write affects no row, **something that was not this execution
moved the operation** — the startup pass after a restart (`OPS-15`), or a later claim after an
`OPS-8` defer — and the worker MUST log it loudly, saying what it observed rather than asserting
a restart, leave the record alone, and exit. A write that `OPS-50`'s generation check refuses is
not a zero-row write: the engine exits at once (`OPS-50`). `OPS-50` says "the engine MUST log
loudly that it was superseded and exit non-zero at once". *Until 2026-09-12 the clause read
"the startup pass has already classified it", which a retried write after a lost reply made
false without a restart. The epoch term this requirement carried until `ADR-0019` could not
fail, because the claiming process stamped the value it then compared against.*

*Amended 2026-10-24 (`pv-buc`; panel r66e, `docs/research/panels-2026-10/r66/r66e/`; owner decisions “Yes, R (Recommended)” and “Adopt; one combined Run”; `ADR-0047`): distinguished a refused generation check from a zero-row write.*

**OPS-49** **ADDED 2026-09-12 (`ADR-0022`) — a store error is a bounded whole-transaction retry,
then the engine exits.** Where a store call by a worker, or by a periodic component running in
the engine process (`OVR-17`), errors or times out, the component MUST repeat the **whole
transaction** — never the last failed statement, and never the provider call (`OPS-12`) — with
the provider's outcome retained in memory, for a stated bound (`OVR-19`), and on exhausting the
bound MUST log loudly and the engine MUST exit non-zero into its supervisor, where `OVR-18`'s
alarm is watching. A refused generation check (`OPS-50`) is not a store error and is never
repeated. `OPS-50` says "A mismatch is not a store error (`OPS-49`) and is never repeated."
The bound covers connection, execution, commit, read-back and backoff together. Accounting
MUST exclude time observed waiting for the synchronous standby on that sent COMMIT.
Standby wait the observer could not sample MAY count against the bound. After a retryable
failure, charging that wait can cause one ordinary, alarmed retry-budget exit on the affected
attempt. Whole-transaction retry and restart preserve the single purchase and at-most-once money
posting. For the connection lifetime, `STO-7` says "A sent COMMIT is never abandoned".

The bound is a money parameter: on exhaustion the
outcome in hand is thrown away and `OPS-15` classifies the row as interrupted — unless the
bound's last repeat committed and its reply was lost, in which case the row is already written,
the money already posted once, and the startup pass finds nothing `running` to classify (*the
formal layer's claim model exhibits this trace, 2026-09-14*). A periodic component whose
repeated write affects no row under a write-once guard — `STO-3`'s resolution write, `STO-52`'s
episode index — has seen its earlier attempt land, and moves on. **`api`'s components do not run
this loop**: a failed request transaction is the caller's `internal` error, and a failed credit
is `STO-31`'s next replay. `Provisiond.Claim.retryDecision` is the decision this loop
takes after each try.

Ordinary checkout, connection and connection-check failures are store errors for this loop.
They consume the same bound and do not prove rollback of a previously sent COMMIT or
non-execution of a provider mutation. `STO-55` keeps "Pool checkout failure, connection failure
and failed connection checks MUST NOT be interpreted as proof that a previously sent COMMIT rolled
back or that a previously dispatched provider mutation did not execute.".

- **"Too slow" is `statement_timeout`.** The client-side deadline on a store call MUST NOT be
  shorter than `STO-7`'s server-side timeouts, so the server decides every statement's fate before
  the client does and the only lost reply is a dead transport, or a commit returned with
  PostgreSQL's replication warning (`STO-7`). A server-side timeout is a refused
  write, and the repeat finds the row unchanged; a lost reply after a durable commit is the case
  `STO-3`'s repeat-admitting guards exist for.
- **Constraint violations and serialization failures are not store errors** and do not consume
  the bound. A unique violation on a repeat is the repeat landing on its own earlier commit, and
  the guarded status write preceding the money writes short-circuits the rest (`STO-3`). A
  serialization failure is repeated at once. **A `lock_timeout` is a store error for this
  purpose**: on `LDG-35`'s primitive or on `STO-52`'s index it rolls back, releases the connection
  before any backoff, and repeats the whole transaction with the provider outcome retained,
  against this same bound — the symptom of a genuinely stuck store is indistinguishable at the
  client, and a lock timeout outside any bound is an unalarmed loop on a held primitive. *`ADR-0022`
  first said a lock timeout "do[es] not consume the bound" and said nothing about what the worker
  then does; `F51` decided this and the ADR carries the amendment.*
- **A lost reply on the claim itself is fatal, not retried blind.** The claim's returned row is the
  only way the engine learns what it claimed; a claim repeated after a lost reply strands a
  `running` row with no worker, which `OPS-15` says "nothing but a restart can" do. The engine
  exits and the startup pass classifies it.
- **A worker cancelled during the retry loop stops retrying and exits.** `OPS-21` says "A later stop, one arriving after the stop being recorded and before that record lands, ends the record as an exit without worker classification at any point: before the record's first transaction, during it, or while `OPS-49` repeats it; the worker MUST NOT repeat a record transaction already sent when that later stop arrives."
  `OPS-21` says "The record write MUST NOT be cancelled by the cancellation that stopped `execute`."
  A stop during a loop inside `execute` is that cancellation, not this exit: `OPS-21` says "A stop that arrives while a store transaction inside `execute` is in flight or repeating under `OPS-49`, such as `OPS-43`'s step-8 transaction or an `OPS-45` marker write, is the cancellation being recorded."
  A first stop during an ordinary settle write's loop after `execute` returns is not this exit either: `OPS-21` says "A stop the engine survives that arrives after `execute` returns and before the worker's settle write lands MUST be recorded by that settle write, under the shielding below, and the Stop-record bound and exits that apply to a recorded cancellation."
  A later stop and exhaustion both leave restart recovery to `OPS-15`, whose
  ordinary rule is "the engine MUST move every `running` operation to `needs_reconciliation`",
  subject to its exceptions and the lost-reply case above. `OPS-47` says of a lost lock connection
“The loss is not a later stop”: a worker repeating a record when the loss is seen keeps
repeating it.
- **A suspension parent waiting on its children is deferred, not held** (*this bullet is `F51`'s,
  not `ADR-0022`'s*). A `suspend_tenant` parent (`API-58`) whose children are still queued MUST be
  returned to `queued` with `available_at` advanced — the same write as `OPS-8`'s defer, though
  nothing refused it — rather than occupy a worker while it waits; N parents waiting in N workers
  would leave no worker for the children they wait on. Its state while waiting is `queued`, which
  is why `STO-54`'s restore rule holds a `queued` parent for confirmation as well as a `running`
  one.

*Amended 2026-10-18 (`pv-tst`; panels r58 and r58b, `docs/research/panels-2026-10/r58/` and `docs/research/panels-2026-10/r58/r58b/`; `ADR-0044`): distinguished a later stop during the loop from the stop being recorded.*

*Amended 2026-10-18 (`pv-tst`; panel r58c, `docs/research/panels-2026-10/r58/r58c/`; `ADR-0044`): pointed a stop during a loop inside `execute` at `OPS-21`'s record.*

*Amended 2026-10-19 (`pv-zbp`; `ADR-0044`): pointed the first stop during an ordinary settle write's loop at `OPS-21`.*

*Amended 2026-10-20 (`pv-gq8`): replaced the loop-only later-stop definition with a quotation of the record owner's any-point exit.*
*Amended 2026-10-23 (`pv-s4m`; panel r63, `docs/research/panels-2026-10/r63/`; owner decisions Q1 “I think we should just suppose synchronous replication”; S2′ “A: stop on time (Recommended)”; the lost-reply sentences of `STO-7` and `OPS-49` “Amend both (Recommended)”; `ADR-0045`): excluded a commit’s standby wait from the Store-retry bound, and made a commit returned with `STO-7`’s replication warning the second lost reply.*

*Amended 2026-10-24 (`pv-buc`; panel r66e, `docs/research/panels-2026-10/r66/r66e/`; owner decisions “Yes, R (Recommended)” and “Adopt; one combined Run”; `ADR-0047`): distinguished generation refusal from store errors and retained recording on lock loss.*
*Amended 2026-10-28 (`pv-oehp`; `ADR-0045`; `STO-55`).*
*Amended 2026-12-15 (`ADR-0045`): standby wait the observer could not sample may count against
the Store-retry bound.*

**OPS-50** **ADDED 2026-10-24 (`ADR-0047`) — every engine write checks the startup generation,
and a mismatch exits.** Except for `OPS-15`'s generation-advance transaction, every write
transaction made in the engine process — a claim (`OPS-5`), a worker's writes (`OPS-22`,
`OPS-43` step 8, `OPS-45`'s markers, `OPS-42`'s machine-row writes), a settle or cut-off record
(`OPS-21`), an `OPS-8` defer, every component `OVR-17` assigns to the engine, `OPS-27` and
`OPS-32` included, and the `ledger` components `OVR-17` says "run in the engine process" — MUST
read `STO-59`'s row `FOR SHARE` as its first statement, compare it for equality with the value
the engine's own startup pass wrote, and hold that lock until it commits. A component that acts
on the provider from reads (the key deletion `PRV-9` gives `OPS-32`'s sweep) MUST make the check
in the read transaction that licenses the dispatch. Where the values differ, the transaction
MUST roll back, and the engine MUST log loudly that it was superseded and exit non-zero at once,
beginning no other transaction. A mismatch is not a store error (`OPS-49`) and is never
repeated. A refused generation check ends recording without another attempt; an earlier attempt
may already have committed with its reply lost. Writes made in the api process are not checked.
**What it does not cover:** a provider call licensed by a check that committed before `OPS-15`'s
advance goes out — step 9 after step 8 (`OPS-43`: "Step 9 MUST begin only after step 8's
transaction is acknowledged"), an install's destructive phase after one marker, end-rescue,
`PRV-9`/`PRV-18` temporary-key deletion, `OPS-32` after its read. Nor does it fence two writable
copies of the database; its guarantee covers one writable database history.
*Amended 2026-12-13 (`ADR-0050`): nor does it fence a pay-first payment, which is made outside the
deployment; after a restart between a recorded invoice and its payment, the create is
`needs_reconciliation` and `PRV-51`'s steps 5 and 6 account for that invoice before any new create
can order again.*

**OPS-51** A refresh pass MUST read every account declaring `list_offers` at least once per stated offer-listing refresh interval, except while that credential is subject to the authentication stop. `PRV-41` says “A driver MUST therefore treat an `authentication` failure as terminal for that credential, MUST NOT re-attempt it on a schedule, and MUST surface it for an operator (`OPS-26`).”

**OPS-52** **A create whose offer declares `included_install` (`PRV-44`) installs the system before it
settles** (*added 2027-01-01, `ADR-0066`*). It is one operation. It MUST NOT settle `succeeded`, attach a
machine or debit anything on the order's acceptance or the server's delivery; the settle-time rules of
`OPS-27` apply once `RSC-47`'s start was observed.

**An order whose installation is unfinished is a matched order in progress**, and `OPS-33` says "the
negative window MUST NOT run against a matched order that is still in progress". The create MUST NOT
resolve *observed* in that time, although a direct read finds the server.

**The installation pass does the work**, in the engine process, on creates in `needs_reconciliation`
whose order `OPS-27`'s search matched to a delivered server. The worker that placed the order leaves the
create in that state, and `OPS-15` puts an interrupted one there, so there is one path and a restart
adds none. Each step is written to `operations.installation_step`, with `installation_attempt`, before it
begins.

The write of the first step also records the server's identifier in `request_summary`, as `STO-50` allows for
"any provider-side identifiers that were created". From then on the pass names the server by that record
and never by a new search, so the end of the provider's transaction listing changes nothing.

| Step | What the pass does, also after a restart |
|---|---|
| `installing` | installs from the start, in the same attempt: an interrupted engine says nothing about the server |
| `restarting` | observes the start; it does not install again until the attempt has failed |
| `cancelling` | reads the server; it never installs again |

Each of these writes MUST be guarded on the operation's identifier, its status, and the step and attempt
that the pass read, and makes `OPS-50`'s check; a write that affects no row ends the pass for that create. The
pass sends nothing before its write is acknowledged. `OPS-28` restricts the search and not this pass: it
acts on the one server that the create bought, orders nothing, and touches no other. What it needs of the
request is kept by `STO-9`'s exception.

**There are at most two attempts.** Repeating the installation is safe because nobody but the operator has
had the machine; `OPS-12` has the exception. The step becomes `cancelling` after the second failure, where
the server cannot enter rescue, and where `OPS-33` or `OPS-53` released the commitment before the create settled.
In the last case nothing is installed, and this rule takes the place of `OPS-36`: a machine without a
system is not attached to a tenant who no longer pays for it.

**In `cancelling` the engine sends one cancellation of that server and reads until it is gone.** The create
then resolves *absent*, on `OPS-27`'s "a matched resource is read directly and is gone", and `LDG-39`'s absent
row settles it. `OPS-12` holds for the cancellation: one whose outcome is unknown is not repeated. Where the
server still stands past `PRV-36`'s window, or the provider scheduled the end for later, the operator is
told (`OPS-26`) and may act under `OPS-31`. Until the server is gone the create stays open and the server
counts as the operator's exposure.

The customer's meter starts at the settlement. What the provider bills before it is the operator's cost.
A settlement whose start was observed at or after the create's `ready_by` MUST be refused; `OPS-53` owns the end
of the customer's wait (*added 2027-01-01, `ADR-0067`*).
An unfinished create that passes the deployment's stated delivery alarm MUST be surfaced to the operator
(`OPS-26`); the alarm ends nothing.

**OPS-53** **A create of a dedicated server carries the instant until which the caller can use it, and a
server that is not ready by then was not bought** (*added 2027-01-01, `ADR-0067`*). The instant is `WIR-17`'s
`ready_by`. It is required where the named offer's `kind` is `bare_metal`, and refused on every other offer.

**At admission** the instant MUST lie at least the offer's `min_ready_seconds` (`PRV-44`) after the database
clock of the admitting transaction. A create that breaks either rule is refused at `API-7`'s step 5d with
`invalid_request` naming `/ready_by`, so nothing is committed and the provider is asked nothing. The
instant is kept in `request_summary` (`STO-50`).

**Before the order** the worker MUST make the same check in the transaction that licenses the order request
(`OPS-43`'s step 8), against the minimum the create was accepted with. One that fails settles `failed` with
error `provider`, `details.reason: "not_ready_in_time"`, `retryable: false`, and nothing is sent (`OPS-11`): the same request can only
have less time left. The worker MUST read the clock again immediately before each request of step 9 and send
none at or after `ready_by`. A worker that stalls between that reading and the request can still
place an order; what follows covers it.

**At `ready_by`** an order that has not settled ends for the customer. One transaction, with `OPS-50`'s
check and guarded on the create being unsettled, MUST close the commitment and release it in full and record
that same error on the operation. This holds for an order that is matched and in progress, for one that
no search has found, and for one whose installation runs: here this rule takes the place of `OPS-33`'s "the
negative window MUST NOT run against a matched order that is still in progress". The obligations of `LDG-67`
stay parked. Between a settlement in time (`OPS-52`) and
this release, the first to commit decides.

**After it** the create MUST NOT attach a machine or debit anything, and the operation view MUST name no
machine. The operation stays open, and keeps its place in the account's limits, until the order is known to
have left nothing: the search goes on as `OPS-33` has it, and a server that is found goes to `cancelling`
(`OPS-52`). That step, its guards and the recorded identifier apply to every create released here, also
where the offer's `included_install` is null. When it is gone the create resolves *absent* and settles `failed` with the recorded error.
An interrupted engine makes the release late and changes none of it.

**OPS-23** Validation that was performed at the API boundary MUST be repeated in the
worker before the driver is called. The record may have been written by an older version
of the service, or edited in the store. Validation is cheap; a wrong install is not. **A field a
previous-release `api` may not have written is a deterministic failure in the worker, never a
passed check** (added 2026-09-12, `ADR-0024`): a create admitted without `OPS-43`'s accepted-price
fields fails before dispatch rather than dispatching at whatever the offer says now.

For create, install, power and delete, a missing required field MUST fail as follows:

- A field the `api` itself writes when it admits the operation fails `conflict`, with
  `details.reason: "incomplete_record"` and `retryable: true` on both the error and the operation
  view. The accepted-price fields above are such fields; the worker-written correlator is not.
- A field the caller must supply fails `invalid_request` naming the field, with
  `retryable: false` on both the error and the operation view.

A field that is present but fails this repeated validation fails as its writer's bullet above says, on both the error and the operation view, and settles as these missing-field failures do.

These missing-field failures settle `failed` under `OPS-11`. On a create they come at `OPS-43`'s
step 3, and `OPS-11` says "Any create failure the worker records before any step-9 request (before any per-order key upload or order request) MUST settle `failed`, whatever its kind."
Power and delete take its last row's "any failure the worker records while `OPS-45`'s write-started marker
is unset", and its install row gives `failed`
"for any failure at all while `OPS-45`'s two markers say the disk is untouched and no rescue
session was left open". On a create, the commitment is
released in full under `LDG-39`'s "Deterministic rejection before acceptance" case, whose fee
and first-unit outcome is "**Never debited**; released with the commitment (`LDG-32`)".
Install, power and delete release no commitment here. On an install, every check repeated under this requirement, whether it checks for a missing
required field or validates a present caller-supplied or api-written value, MUST finish
before either `OPS-45` marker is written: its rescue marker is "**false, written before begin
rescue (`PRV-15`) is dispatched**". The install settles `failed` with `disk_effect: "none"`
and `rescue_exit: "none"` (`WIR-9a`: "`none` where this operation is established to have written
nothing to the target disk" and "`none` only where no rescue session was opened"). A release
that adds a required field MUST state whether the caller supplies it or the `api` writes it
at admission.

The worker's claim-time absence check and sale re-test at `OPS-43`'s step 5, "Check for the named
offer's absence from that result", are exceptions to this requirement's "before the driver is
called": they run on the result of `OPS-43`'s step 4, "Obtain the current driver List offers
result", after that read.

The offer-kind consistency check at OPS-43 step 5 uses the same exception: it runs on
step 4's current List offers result, after that read and before any provider mutation;
`OPS-43` says "If present but its kind differs from request_summary's machine_kind, settle
failed with invalid_request" and "before any provider mutation", and its step 4 says "obtain
the current driver List offers result".

For non-create capability-check placement and its order relative to this validation,
OPS-40 and OPS-41, see DOM-10.

*Amended 2026-10-16 (`pv-hsm`; panel r54, `docs/research/panels-2026-10/r54/`): added the
pointer to `OPS-43`'s claim-time sale re-test and its timing exception.*

*Amended 2026-10-17 (`pv-14b`; panel r55, `docs/research/panels-2026-10/r55/`): distinguished
caller-supplied and api-filled admission fields, their failure outcomes, and install marker
timing; included offer absence in the timing exception.*

*Amended 2026-10-18 (`pv-qga`; panel r57, `docs/research/panels-2026-10/r57/`; `ADR-0043`):
pointed a create's missing-field failure at the create row's step-9 boundary.*

*Amended 2026-10-22 (`pv-gpw`; panel r62, `docs/research/panels-2026-10/r62/`): applied the reviewed writer-based validation disposition and fixture.*

*Amended 2026-10-23 (`pv-9j6`; panel r64b; owner decision “Yes, settle failed (Recommended)”; `ADR-0046`): pointed power's and delete's missing-field failures at the last row's marker clause.*

## Fairness and retention

**OPS-24** Claim ordering by age alone lets one tenant starve every other. The claim
strategy SHOULD provide per-tenant fairness, and the API layer SHOULD rate-limit
enqueues per tenant.

**OPS-25** The operation log grows without bound. A retention policy MUST exist: **settled** operations older than a configured age are archived or deleted, while operations in
`needs_reconciliation` — which is not a settled state (`OPS-3`) — MUST be retained until they are
resolved.

**OPS-26** Operators MUST be able to enumerate operations by status through the API —
specifically every operation in `needs_reconciliation` (`API-23`). A design that tells
operators to monitor a state and provides no way to list it is incomplete. See `DEF-8`.

**AMENDED 2026-09-08 (`ADR-0017`) — a second thing must be listable, and it is the episode.**
`OPS-48` leaves an episode `stalled` or `uncertain` on a machine that is still running and still
billing, and nothing automatic will retry it — a machine recorded gone closes its episode (`OPS-48`),
but no timer opens another attempt. Operators MUST be able to list open episodes by
state — `stalled` and `uncertain` in particular (`API-64`, `WIR-51`). Filtering operations by
`status=failed` does not find them: it returns every failed operation the deployment has ever
produced, most of them a caller's typo, and `STO-14` deletes the attempt while the episode stays
open. `GET /v1/operations`'s `requested_by` and `system_reason` filters (`WIR-10a`, `API-23`)
remain, as the history of a machine's attempts. *A design that tells operators to monitor a
**condition** and provides only a filter for a state it shares with everything else is `DEF-8`
again, one predicate down; the episode is the condition, made a row.*

*Amended 2026-10-04 (`pv-gip.11`, `ADR-0032`): the automatic funded-close allowance
and the exclusive retry/resolution description are withdrawn. Current transitions: `OPS-48`;
operator paths: `API-64` retry, `API-68` keep and `OPS-31` attempt resolution.*
