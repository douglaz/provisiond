# Every commit waits for a standby, and promotion follows WAL history

**Amended by `ADR-0048` (2026-11-04)**: one designated synchronous standby, ordinary pool
budgets and accepted saturation outages replace the former topology and external grants; every
promotion enters recovery. Connection/read checks and sent-COMMIT uncertainty remain.
`STO-7` keeps "checks each new connection before using it" and "repeat the read-only
flush-position check" (the second quotation is historical from 2026-12-22, when the amendment
below was accepted); `STO-55` keeps "Pool checkout failure, connection failure and failed
connection checks MUST NOT be interpreted as proof that a previously sent COMMIT rolled back or
that a previously dispatched provider mutation did not execute.". `STO-7` keeps "The deployment
MUST NOT let the primary acknowledge a provisiond state-changing transaction, a migration or a
recovery-incident transaction without the designated standby"; `STO-55` keeps "The deployment MUST
state a phase-appropriate ordinary connection budget" and "Connection exhaustion MAY prevent
application progress and fresh observer access."; `STO-54` keeps "Every promotion or replacement
of authoritative history MUST enter the recovery-incident procedure".

**Amended 2026-12-22**: the connection and deposit-read checks may write one non-transactional
WAL message that is never evidence, so a record the sampled flush position cuts can complete; see
"Why the connection check is a read". The message's connection is the one exception to checking
each new connection, issues nothing but the message, and is counted in `STO-55`'s budget and the
engine's fit check. The statements here and below that the check is a read without exception are
historical from 2026-12-22.

**Status:** accepted (2026-10-23; `pv-s4m`). Amended 2026-12-22 with the check message, under
"Why the connection check is a read". The requirement edits precede this record.
Decision record: [panel r63](../research/panels-2026-10/r63/), especially
[the chosen form](../research/panels-2026-10/r63/r63h/forms-chosen.md).
Line references in the voted rationale are at `dc5d40d`.

## Decision and owners

The owner's decision was “I think we should just suppose synchronous replication”. The answers
were S1 “Three servers (Recommended)”, S2′ “A: stop on time (Recommended)”, S3 “B: check each new
connection (Recommended)”, P “Wait (Recommended)”, and owner question F (a quick shutdown while both standbys are down) “Check again (Recommended)”.

`STO-7` owns the commit rule: “`synchronous_commit` is `on` on every connection and
`synchronous_standby_names` is `ANY 1` over the two standbys `OVR-19` names”. It owns the connection
check: “A component checks each new connection before using it”. `STO-54` owns classification:
“Promoting the standby that holds every acknowledged commit is a restart”. Its automatic-failover
choice is “Only an operator starts a promotion that is a restore: an automatic failover promotes
only as a restart, and otherwise leaves the store without a primary until both standbys report
or an operator decides.”

This amends `ADR-0023`: its rejected option “Synchronous replication on every commit, recovery
point zero” is adopted, and the stall it rejected is accepted as writes that wait.
DL removes deadline-driven abandonment during the standby wait; lock-contention exhaustion can still
restart the engine. This is LOCK-A in the [r63f record](../research/panels-2026-10/r63/r63f/tally.md).
The original amendment to `ADR-0022` excluded the entire standby wait from the retry budget.
On 2026-12-15 the owner selected “Amend the spec (Recommended)” on whether unsampled standby wait
may count against the retry budget. `OPS-49` now says "Standby wait the observer could not sample
MAY count against the bound." The conformance drill is `CNF-294`.
An observation gap followed by a lost reply can spend the remaining retry budget and cause one
alarmed exit on the affected attempt, with no extra provider purchase or money posting.
This ADR amends `ADR-0042` by deleting
its create-exception exclusion “nor on a store that may have lost committed writes, such as a
promoted asynchronous standby”; `OPS-15` retains “It does not fire while a restore record is open”.

Design objective: irreversible external consequences must not depend on history a promotion
classified as a restart may discard. A restore can still lose acknowledged history.
This is rationale, not an additional requirement. Known counterexample: `OPS-32`'s sweep acts on
reads (`03-operation-lifecycle.md:1630-1635`): “an image tagged with an operation's correlator whose
operation has settled or vanished” is “deleted rather than reported”; its temporary-key condition
is “when, and only when, `PRV-9` permits it”. Follow-up `pv-v4gp` audits against it.

## PostgreSQL evidence

[PostgreSQL 18, synchronous replication](https://www.postgresql.org/docs/18/warm-standby.html#SYNCHRONOUS-REPLICATION)
says commits waiting when the primary restarts are “marked fully committed once the primary
database recovers”. Its warning about divergent visibility is “Some transactions may not show as
committed on the standby, even though they show as committed on the primary”.
The same documentation says “Users will stop waiting if a fast shutdown is requested.”

The following are **source code** citations, PostgreSQL 18:
[18-syncrep.c:553-559](https://github.com/postgres/postgres/blob/b049b4e7b4a159d373ef394bda67f7cf25758998/src/backend/replication/syncrep.c#L553)
advances the flush position and calls `SyncRepWakeQueue(false, SYNC_REP_WAIT_FLUSH)`;
[18-syncrep.c:905-924](https://github.com/postgres/postgres/blob/b049b4e7b4a159d373ef394bda67f7cf25758998/src/backend/replication/syncrep.c#L905)
releases waiters in WAL order, stopping at `if (!all && walsndctl->lsn[mode] < proc->waitLSN)`.
[18-xact.c:1506](https://github.com/postgres/postgres/blob/b049b4e7b4a159d373ef394bda67f7cf25758998/src/backend/access/transam/xact.c#L1506)
flushes locally with `XLogFlush(XactLastRecEnd)` before the commit is visible. The fast-shutdown
window between releasing waiters and ending every session is **unmeasured**.

Patroni's [strict mode](https://patroni.readthedocs.io/en/latest/replication_modes.html#synchronous-mode)
(`synchronous_mode_strict`) is an example deployment only. It is not the requirement's owner.

## Why the report is per timeline

The report is what each standby holds, not `receive_lsn`. After a restart with the primary dead,
both standbys reported `pg_last_wal_receive_lsn() = 0/4000000`, whatever they held (H-e). An old
primary started as a standby without `pg_rewind` reported a TL1 position ahead of s2's TL2 position,
yet lacks every TL2 commit (H-e2). The committed
[verification record](../research/panels-2026-10/r63/r63g/verify.md) retains these results.

Runtime replication-configuration and routing duties, including their misconfiguration limits, are owned by `STO-7` and `STO-55`. For `pv-c7vg`, on 2026-10-28 the owner answered “Don't add the check”, selecting “Trust the deployment to keep replication on.” The fuller option was “No new control — Rely on the deployment never disabling synchronous replication; document it as an operator requirement. Cheapest, and it puts safety on infrastructure configuration.” No runtime controller was adopted. The separate action/history audit stays with `pv-v4gp`.

## Why the connection check is a read

The [verification record](../research/panels-2026-10/r63/r63g/verify.md), H-f, records the privilege:
without `pg_read_all_stats`, a role sees only pid, usesysid, usename and application_name in
`pg_stat_replication`. So the deployment grants it, or provides a SECURITY DEFINER function owned
by a role that holds it. A missing grant fails closed: no connection is ever used.

The target is the flush position, not the insert position (H-f;
[source code, xlog.c:9488](https://github.com/postgres/postgres/blob/b049b4e7b4a159d373ef394bda67f7cf25758998/src/backend/access/transam/xlog.c#L9488)).
The insert position can sit past a page header that no standby's flush reaches on an idle primary.
A flush target is safe because no connection is below `local`. The check is a read, not a write:
a write check leaves one `SyncRep` waiter per attempt during a stall (H-f: 3 of 3). (Historical
from 2026-12-22, by the amendment below: the check stays free of commits and `SyncRep` waiters, but
may write one non-transactional message.)
Rejected for v1: re-admitting a transaction-mode pooler with a per-transaction check.

**Amended 2026-12-22.** A flush target can itself be unreachable. PostgreSQL's WAL
writer flushes whole pages, so on an idle primary the flush position can stop on a page boundary
inside a record whose tail is inserted but not flushed. The implementation's corrections case
observed it on PostgreSQL 18.7: target `0/3056000`, insert position `0/3056040`, sent
`0/3056000`, standby flush `0/3055FE8`, the end of the previous record; nothing flushed the tail
within the 250 ms checkout bound, so every new connection was refused before `BEGIN`. Why the
standby reports the end of the last whole record rather than the received page boundary is not
established. Writing before sampling would not help, because another session's record can be the
one cut.

The amendment lets the check write one non-transactional WAL message and flush it when the
designated walsender's first valid observation is below the target. Its flush completes every
record before it, including the cut one. It is not the rejected write check: it commits nothing,
takes no transaction ID, writes no COMMIT record, so it never waits in `SyncRep`, and it changes
no table. It is not evidence either. The target stays the flush position sampled before it, and
only a later observation of the designated walsender at or beyond that target passes. So a standby
whose walsender stays below the target, a paused one for example, still fails the check at its bound,
and an absent one fails it at once: an observation that finds no designated walsender, more than
one, or one that is not the designated synchronous streaming peer is invalid, and the check fails
closed on it without waiting, as before. Written on the checked session, the message
would stop the session observing while the primary flushes it, and an acknowledgement arriving
meanwhile would wait for the flush; so it may be written on a separate connection.

That connection is unchecked and unadmitted, which the new-connection rule otherwise forbids, so the
amendment makes it the rule's one, narrow exception: it issues no statement but the message, takes
its session settings as connection parameters, and never carries component work, enters a pool or
reaches a caller. A store holds at most one, from before it connects until its client is closed,
and `STO-55`'s budget and the engine's startup fit check count it. The check does not wait for it:
the check can pass on an acknowledgement while the message connection is still authenticating or
writing. The check's end and the dispatch of the message therefore exclude each other, and neither
the check nor its end waits for the message connection or for anything it holds, such as a lock on
an output the check also writes to. Dispatch is the connection's claim on the
message, one step that the check's end cannot interleave with; the client then hands the whole
encoded message to its connection's queue for writing, without waiting for the network. Dispatch
promises nothing about the wire, so a dispatched message can reach the server
after the check has ended, or never if the connection fails, or its deadline closes it, first. A message not dispatched when
the check ends is never dispatched and never reaches the server, and the check's end does not cut
off one already dispatched. The connection is closed after the server's reply, or at the
client-side deadline on a store call. That deadline is the connection's own, started the moment it takes
the store's message slot, before anything else, so the connection can outlive the check, and the checkout or read that
started it, by up to the store-call deadline. That deadline stops a message not yet dispatched as
the check's end does: the connection never dispatches the message at or after it, even when it
resumes past the deadline with its connection ready, because a timeout checked only between steps
would otherwise let one late step claim, queue and write it. A message still waiting for the slot
when its check ends is never sent. Until it is closed it is the one message connection the store's budget counts.
Closing need not send the termination message, and a close at the deadline
or after a failure may simply drop the socket; it does not wait for the backend to exit. So a
backend can outlive its client after any close, longest when the deadline cut off a connection
attempt or a message. The next message connection does not wait for it, so their backends can
overlap. Such a backend is a residual backend under
`STO-55`, as for any other store connection closed at a deadline, and the budget's one message
connection per store is not an upper bound on a store's message backends.

Rejected with it:

- **A background WAL heartbeat per component**, keeping the check a read and writing often enough
  that a cut record completes within the checkout bound. It writes WAL continuously: at a 50 ms
  interval, about 110 MB of WAL, 14 GB of page writes and 1.7 million fsyncs per day per
  component. It is not deterministic either: a cut record can still outlast the checkout bound
  between beats.
- **No product fix**, accepting the refusal: every new connection is refused on an idle primary.

## Deposit reads and residual availability

The unmeasured fast-shutdown window is the reason for the deposit-read check. `STO-7` owns it:
“Before exposing a deposit destination read from the store, repeat the flush-position check, a read
apart from that message, with a target sampled after that read and its observations made on the
same uninterrupted PostgreSQL session.”
It needs S3-B′'s read permission and an uninterrupted session. It covers deposit destinations only:
`WIR-14`'s “`POST /v1/deposits`”, including `API-45`'s “re-sending one MUST return the **same**
deposit”, and `WIR-15`'s “`GET /v1/deposits/{id}`”. The non-deposit consequences stay with
follow-up `pv-v4gp`.

**Amended 2026-10-28 (`pv-oehp`).** The owner selected “B4* as reviewed (Recommended)”
in [decision 2](../research/panels-2026-10/r74/owner-decisions.md), with authority also in
committed bead comment 836. “B4* plus astra's additions” and “No new machinery” were rejected.
Contract, deployment obligations, costs and capacity argument: `STO-55` in `05-persistence.md`.
Lifecycle companions: `OPS-47` and `OPS-49` in `03-operation-lifecycle.md`; alarms and register:
`OVR-18` and `OVR-19` in `00-overview.md`. Conformance companions and the residual-capacity
drill: `10-conformance-checklist.md`, including `CNF-372`.
Follow-up `pv-26ju` carries the WAL-history proof and counterexamples.

**Amended 2026-10-28 (`pv-1i3n`).** The owner selected “Yes, T-known (Recommended)”
in [decision 3](../research/panels-2026-10/r74/owner-decisions.md), adopting the
[archived T-known package](../research/panels-2026-10/r74/r76/q4-T-known.md).
Promotion classification and its argument: `STO-54` in `05-persistence.md`.
Conformance companion: `CNF-365` in `10-conformance-checklist.md`.

## Rejected options

The [owner questions](../research/panels-2026-10/r63/r63h/owner-questions.md) hold the descriptions
of STOP-B “wait it out”, S3-A, S3-AB, PA-1 and FSW-L. The r63b–r63h records in
[panel r63](../research/panels-2026-10/r63/) hold the alternatives B, D and option F (forbid).
Also rejected: S′ (every promotion a restore), two servers (S1), and INV-STO
(“Nothing irreversible rests on an unacknowledged commit”, 0-4).
