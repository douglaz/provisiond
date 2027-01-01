# Architecture decision index

## The decisions this specification is built on

Earlier revisions opened with two unanswered questions — the separation form (`OVR-10`) and the
tenant registry (`DOM-1a`) — and warned that inheriting either by accident produces a deployment
with requirements it cannot satisfy. **Both are now answered, along with the product decisions
that followed from them.** They live in `docs/adr/`, and each records what was rejected:

| ADR | Decision |
|---|---|
| `0001` | One deployable, not a customer-facing service in front of a credential-holding engine. Settles `OVR-10`; `OVR-10a` is therefore the only structural credential defence left |
| `0002` | Self-serve enrolment, with a prepaid balance as the entire spending authority. Settles `DOM-1a` in favour of a registry |
| `0003` | The customer float is denominated in satoshis, with a recorded dissent |
| `0004` | The regulatory perimeter is held by product design — no withdrawal, no transfer, no fiat refund, B2B only |
| `0005` | Collect nothing about customers; purge caller payload once an operation stops being live |
| `0006` | v1 is pass-through: setup fees at cost, no machine reuse. Inventory and the VM line are deferred together |
| `0007` | Margin is a percentage of machine time; installs and rescue are free but metered |
| `0008` | A deposit is one object — amount and expiry — payable over Lightning or on-chain; the payer chooses. Attribution is by destination, never by payer |
| `0009` | The process is watch-only and cannot spend the float. Lightning is hot and therefore capped; that cap is the blast radius |
| `0010` | v1 ships three drivers — Hetzner Cloud, Hetzner Robot, DigitalOcean — for both machine shapes across two companies. Settles the launch-set question |
| `0011` | Commitments are fixed at open and never auto-widen — save for the scheduled-cancellation branch, the one automatic exception (`LDG-63`); a price move shifts the runway date instead. Closes `F27`; amends `ADR-0003`'s matching claim |
| `0012` | Abuse handling is the operator's in both directions: the provider's notice, case reference and one-shot statement link never reach a tenant, and a tenant's statement reaches the provider only through the operator. Closes `F34` |
| `0013` | Catalogue install is a second feature, not a second strategy: DigitalOcean has no rescue API, but imports custom images, so bring-your-own-OS exists on both companies by different means and with different promises. Closes `F32` |
| `0014` | A create cannot be requeued: the operator cannot re-place the customer's order and `ADR-0002` leaves nobody to ask for it. Closes `F36` by deleting the mechanism that produced it; opens `F38` and `F39` |
| `0015` | PostgreSQL is the store. The single-writer engine's single point of failure is an outage of every mechanism that stops a machine billing, and `LDG-35`'s "MUST state which" had been met by accident for as long as it stood |
| `0016` | The engine is one supervised process; `api` alone is replicable. The leases, the heartbeat, the sweep cadence and the machine lock are deleted rather than fenced, and the restart window is the accepted outage. Amends `0015`; its per-lifetime epoch is deleted by `0019` |
| `0017` | A cancellation episode is an entity with its own states; `failed` is a fact about one attempt, and "known but not done" belongs to the episode. Requeue, reduced to one kind by `0014`, is deleted — that kind's recovery is an operator `retry` on the episode |
| `0018` | A driver's declarations are one typed, immutable descriptor, and a measured window is the larger of the declared bound and the largest observed sample, held in the store. Attachments get list and release methods under `delete_machine` |
| `0019` | `0016`'s epoch was not a fence: the claiming process stamped the value it then compared against, so the guard held by construction. It is deleted, a second concurrent engine is stated as out of scope, and the engine takes a session-scoped lock at boot to refuse a second *start*. Amends `0016` |
| `0020` | Adopt is withdrawn from v1 with its whole surface: no launch driver can price a machine it did not buy. Returns operator-only, synchronous and read-first, with a driver that can. Closes `F47` |
| `0021` | A machine recorded gone — by termination or by evidence — closes its open episode `resource_gone` in that write, and a close is permanent. The unsupported `abandoned` edge is removed. The former retry-as-withdrawal argument is superseded by `0032` (2026-10-04). Completes `0017`; closes `F49` |
| `0022` | A store error is a bounded whole-transaction retry, then the engine exits; every worker write is idempotent under repeat and carries its claim number, because one `running` row can belong to two executions of one process |
| `0023` | A restore is a recovery incident with a stated procedure, never a restart; durability is bought with synchronous commit only on the two writes with no second truth; its second half is amended by `0045` (2026-10-23); amended by `0048` (2026-11-04) |
| `0024` | Migrations run before the release under their own lock while the previous release serves; only a contract step or a shared-predicate change needs an outage; amended by `0048` (2026-11-04) |
| `0025` | A formalized clause lives in Lean under `tools/formal/`, the Markdown requirement renders it, and a proof is never conformance. No Mathlib; standard axioms only; every guard a dated amendment added is a model parameter with a theorem for its absence |
| `0026` | The exhaustion mark is two facts, an observation to confirm against and a deadline, and neither is a derivation instant. Superseded by `0027` (the confirmation reference) and `0028` (the deadline) |
| `0027` | The rate is the window median of accepted observations, and one observation cannot move it outside the others. Supersedes `0026`'s first fact |
| `0028` | The restore grace is one instant in the restore record, and no machine carries a deadline. Supersedes `0026`'s second fact and the grace mechanism `0023` gave; amended for outages by `0029` |
| `0029` | During a price outage, a funding cancellation waits for the rate or the outage bound; an outage pauses the restore grace, and a solvency check that cannot be computed has not failed |
| `0030` | Purchase tails report every applicable refusal, not only the first |
| `0031` | Provider invoices replace derived accrual |
| `0032` | Revival is an operator decision, never automatic |
| `0033` | A machine's first billing unit is prepaid machine time |
| `0034` | Tenant traffic cannot spend the provider request budget the system needs |
| `0035` | A failure after the provider accepted a mutation is ambiguous |
| `0036` | The Robot order budget is closed by the provider's throttle and not shared out |
| `0037` | The billing-stop window is withdrawn, and wind-down is sized to the gone-write. Amends `0035` and `0018` |
| `0038` | A network restriction is positive evidence from either source |
| `0039` | Only offers with no traffic overage are sold until a counter is proven fresh. Narrows `0010`'s v1 sale scope |
| `0040` | A lost auction order is resolved by its fingerprint, and a temporary key outlives an unsettled operation |
| `0041` | Robot rescue host keys are pinned from the last-rescue record after boot |
| `0042` | A create interrupted before step 8 ordered nothing, and settles `failed` on a restart. Amends `0016` |
| `0043` | A create failure recorded before step 9 settles `failed` by worker position |
| `0044` | A survived stop records `execute` within a bound |
| `0045` | Every commit waits for a standby, and promotion follows WAL history. Amends `0022`, `0023` and `0042`; amended by `0048` (2026-11-04) |
| `0046` | Existing-machine failures before the write-started marker settle `failed` |
| `0047` | A lost startup-lock connection is a stop the engine records, and every engine write checks a startup generation that a later startup pass replaces; a mismatch exits. Adopts the option `0019` rejected; amends `0022` |
| `0048` | One designated synchronous standby, ordinary pools with accepted saturation outages, every promotion entering recovery, and offline releases; replica safety and startup-generation fencing remain; `STO-6` keeps "`api` MAY run as any number of replicas against the shared store."; `OPS-50` keeps "Where the values differ, the transaction MUST roll back" |
| `0049` | Admission for one constrained pilot. `OVR-20` owns the conditions and gate |
| `0050` | Pay-first ordering and payment outside the deployment. `PRV-51` owns the ordering and handoff rules |
| `0051` | A provider account record created on first contact. `PRV-52` owns the exemption |
| `0052` | Proposed wallet option and small-cap amendment for a constrained hosted LNVPS pilot. See `OVR-20` and the [hosted evidence and assumptions](../08-provider-notes.md#hosted-lnvps-pilot) |
| `0053` | Approved conversion for pay-first BTC invoices, an evidence-gated throttle bound and an opt-in small-cap hosted LNVPS EUR rate. See [ADR-0053](adr/0053-hosted-lnvps-eur-custom-offers-and-throttled-traffic.md) |
| `0054` | UTC day and month ceiling specification amendment accepted 2026-12-18. `OVR-21` owns the rule. Both ceiling values and any pilot go-ahead remain separate pending owner decisions |
| `0055` | Rationale for optional account selection at create admission (`API-69`) |
| `0056` | Orphan cleanup reads ownership from the store and only a complete pass deletes a key. `PRV-9` owns the ownership rule and `OPS-32` the pass rule; it narrows `0040`'s 2026-10-12 amendment |
| `0057` | After a start, creates on a provider account wait for that account's first complete pass, and the engine logs one summary of what needs a person. `OPS-15` owns both rules. `PRV-41`'s authentication stop, once recorded, now outlives the process |
| `0059` | Two requests may be repeated after a lost reply. `OPS-12` owns the closed list; amends `0013`'s remark that it has no exceptions |
| `0060` | The forward stress term covers provider accounts the operator declares as paid directly in bitcoin. `LDG-76` owns the calculation and `OVR-19` the declaration |
| `0061` | A price's age counts from the source quote's own time; an outage with no start in history counts from each machine's last charged instant; the outage bound leaves pay-first machines to end at their paid expiry |
| `0062` | A solvency check older than a stated maximum age stops minting and purchases until a counted check whose own time is within that age; one snapshot, taken under the tenant's lock, orders a purchase and a halt |
| `0063` | An operator may end an unpaid pay-first order that the provider removed, on evidence from the paying node; the service resolves no unpaid pay-first create `absent` by itself. `PRV-51` owns the rule |
| `0064` | A machine's outage row records when its outage ended, and an ended row never gives a later outage's start; a row with no recorded end counts as the present outage's. `LDG-64` owns the rule and `STO-37` the field; amends `0061` |
| `0065` | A `network` or `timeout` failure whose driver states that no byte of the mutating request was sent settles `failed` and retryable, on the create row from step 9 on and on the last row of the classifier. `PRV-5` owns the statement and `OPS-11` the classification; amends `0035` and `0043` |
| `0066` | A create whose offer includes the installation installs the operator's system through the pinned rescue path, writes `user_data` as a local first-boot seed, and settles only when the installed system was seen to start; after two failed attempts the server is cancelled and the create resolves `absent`. `OPS-52` owns the create, `RSC-47` the installation and `STO-9` what is kept for it; amends `0005` and `0059` |
| `0067` | A create of a dedicated server carries `ready_by`; missing or too near, it is refused before any commitment or order, and an order not ready by then is released in full and its late server cancelled. Dedicated offers are listed only on request. `OPS-53` owns the rule; amends `0035` by one exception |

**Read `ADR-0002` through `ADR-0004` before `12-billing-and-ledger.md`**, and read `ADR-0003`'s
dissent before treating satoshi denomination as settled. The credential question is settled:
customer requests carry a **server-issued bearer token, stored hashed** (`API-39`, reversed
2026-08-13 from a caller-supplied-key scheme after a wire-contract panel found the signing
protocol guarded a non-extractable balance at outsized interop cost). A leaked table of token
hashes discloses nothing usable.
