# provisiond — specification set

A language-neutral specification for a multi-provider control plane that provisions,
rebuilds, reimages, powers, and deletes VPS and dedicated (bare-metal) machines.

This directory contains **specifications only**, with one carve-out: `tools/` holds the
gates that check the specifications, and `.github/workflows/` runs them. Nothing that
implements the specified system belongs here, and none should be added. *The carve-out was
made on 2026-08-31 for a concrete reason: the gates had always lived in a scratch directory,
that directory was cleaned by age, and they ceased to exist without anyone noticing. A check
that guards this set has to outlive the machine that last ran it.* The specs were extracted
from a Rust reference implementation that was reviewed and found to be unbuilt, untested,
and holed in two of its load-bearing safety claims. The *architecture* of that implementation is
worth keeping; the *code* is not. Everything the code got right is written down here as a
requirement, and everything it got wrong is written down in `09-known-defects.md` as a requirement
not to repeat it.

## Gates

`bash tools/check-all.sh` runs every gate below — under `nix develop`, since the first one needs
Lean — and CI runs the same script on every push:

| Gate | What it refuses |
|---|---|
| `tools/check_ids.py` | A duplicate identifier, a citation to an id neither defined nor accounted for by the withdrawn index or the exact never-master reservation, a gap in a namespace's sequence outside those records, an id far above its neighbours, a reference to an ADR that does not exist, a launch tier on a conformance item (withdrawn 2026-09-12, `F50`), a checkbox on a withdrawn, merged or split `CNF` id. The never-master reservation also rejects live definitions and root-document citations. It prints the checklist's item count, which is the only place that count is kept |
| `tools/check_fixtures.py` | A JSON example that does not parse, carries a `...` placeholder, repeats an object member, exceeds `WIR-1a`'s integer bound, spells a timestamp `+00:00`, or carries a malformed digest. Also structurally checks every Mermaid diagram, since one that is broken looks fine in source and fails in the browser |
| `tools/check_obligations.py` | A duty assigned to another requirement's subject — "`LDG-62` MUST write `destroy_committed`" — where that requirement's own text names none of the machinery. *`OPS-42` did exactly this to `LDG-62` and the fence protecting a paying customer's machine silently did not exist. Two full-set cross-model reviews read past it; the other gates all passed, because the citation resolved and both requirements had conformance items. Only the relationship was broken.* Run `--selftest` in a full clone to watch it catch that commit |
| `tools/check_coverage.py` | A fall in the number of requirements exercised by at least one conformance item, against a recorded baseline. *It overstated coverage by eight points on its first day — it attributed prose in the tier-assignment sections to whichever item preceded it. Fixed 2026-09-01; a gate that overstates is worse than no gate, because the ratchet then guards a number nobody earned.* |
| `tools/check_citations.py` | A quoted phrase attributed to a requirement whose body does not contain it, a Lean docstring quote found in no root document or ADR, any new unquoted "`X` says …" sentence above the recorded baseline, and a backticked `Provisiond.*` name that the formal index does not carry — a renamed declaration's dangling citation. Also refuses a damaged citation baseline, an exemption whose finding disappeared, and a scan finding no source `.lean` files outside `.lake`; baseline keys remain required even when their families are empty, and the checker never rewrites the file. *A wrong summary — "`WIR-30` forbids" what `WIR-30` mandates — carries no lexical signal and stays a review problem; the gate's docstring says so* |
| `tools/check_formal.sh` | A formalized clause whose proof does not hold. Runs first; `check-all.sh` names the gates below that read what it writes. `tools/formal/` carries formalized clauses as Lean definitions tagged `@[req]` with the identifier each formalizes, their properties as theorems over every input, and the historical defects as executable witnesses (`ADR-0025`); the index `lake exe gate` emits, one line per tagged declaration, is the list of what is carried. `lake build` refuses a theorem that no longer proves; `lake exe gate` refuses a proof resting on any axiom beyond `propext`, `Classical.choice` and `Quot.sound` — so a `sorry`, a project `axiom` and `native_decide` are each red — and refuses an empty index; the wrapper refuses a module the build never imports; `lake exe render` writes the marked regions the last gate reads. *`sorry` is why the second check exists: `lake build` stays green over one, which is `DEF-16`'s green check with a `.lean` suffix.* It replaces `tools/check_arithmetic.py` (2026-09-04 to 2026-09-13), which executed the same two formulas in Python over sampled inputs: *`OPS-41`'s predicate had flipped twice across three cross-model reviews before a ten-line evaluation exhibited the counterexample, one usable satoshi at two satoshis per second. Reading could not settle it; running it did in seconds. That script's first draft derived both sides of the comparison from one variable and was a tautology that could never fail, which is why CI still swaps the withdrawn predicate in and requires a red build.* |
| `tools/check_regions.py` | A marked region — the lines between `<!-- formal: Provisiond.Render.… -->` and `<!-- /formal -->` in a requirement — that is not what its declaration emits (`ADR-0025`). A pure-computation region (a worked table, `DOM-31`'s diagram) is compared line for line and `--write` regenerates it; a table whose rows carry prose (`OPS-48`'s) is compared on the tokens the declaration determines — the state, the close reason, the fence column — and the rationale beside them is free — a header row, and prose in an outcome cell that contradicts the token beside it, are what this does not see. Also refuses a region naming a declaration the index does not carry, one sitting in a requirement other than the one its declaration is tagged with, and an emitted region no document renders. *Two hand-kept copies drift — `SEC-46` — and until this gate every rendered formula and table in the set was one.* |

The workflow also breaks a document deliberately on every run and asserts the identifier
gate rejects it. `DEF-16` is why: the discarded implementation shipped CI that ran a suite
containing zero tests, and a green check beside it.

## How to read this

| Document | Contents |
|---|---|
| `executive-summary.md` | **Start here if you are new.** One self-contained orientation to the whole set — what it is, the decisions everything follows from, why the money model is the security model, what is genuinely hard, and what has and has not been validated |
| `00-overview.md` | Problem statement, design goals, system context, non-goals |
| `01-domain-model.md` | Entities, machine states, the capability model |
| `02-provider-contract.md` | The provider driver interface, operation by operation |
| `03-operation-lifecycle.md` | Async operation queue, claiming, the episode, the reconciliation state machine |
| `04-api-contract.md` | REST surface, authentication, tenancy, idempotency, error envelope |
| `05-persistence.md` | Storage requirements and schema specification |
| `06-rescue-install.md` | Rescue-mode workflow, host-key pinning, image installers |
| `07-security-requirements.md` | Normative security requirements |
| `08-provider-notes.md` | Per-provider API facts worth preserving, and their caveats |
| `09-known-defects.md` | Defects found in the reference implementation, as prohibitions |
| `10-conformance-checklist.md` | What a reimplementation must demonstrate before it serves traffic |
| `11-open-findings.md` | **Read this before building.** Findings `F1`–`F45` accumulated over several successive audits, which are fixed and which are open, and the three questions a builder must ask first — all three now answered. `F37` is the first closed by measuring a live provider rather than by reading one; `F36` is the first closed by deleting the mechanism that produced it (`ADR-0014`) |
| `12-billing-and-ledger.md` | The ledger, commitments, the meter, funding, exhaustion and solvency. Under `ADR-0002` this **is** the authorization system |
| `CONTEXT.md` | Glossary. Which word means what, and which words are banned |
| `13-wire-contract.md` | Bodies, headers, bearer auth, the error envelope. Closes `F19`, panel-reviewed |
| `docs/adr/` | The decisions, and what was rejected to reach them |

Read `00`, `01`, and `03` first. `03` is the heart of the design — the operation
lifecycle and its treatment of uncertainty is the part that distinguishes this from a
thin API proxy, and it is the part most implementations get wrong.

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
| `0052` | Proposed wallet option and small-cap amendment for a constrained hosted LNVPS pilot. See `OVR-20` and the [hosted evidence and assumptions](08-provider-notes.md#hosted-lnvps-pilot) |
| `0053` | Approved conversion for pay-first BTC invoices, an evidence-gated throttle bound and an opt-in small-cap hosted LNVPS EUR rate. See [ADR-0053](docs/adr/0053-hosted-lnvps-eur-custom-offers-and-throttled-traffic.md) |
| `0054` | UTC day and month ceiling specification amendment accepted 2026-12-18. `OVR-21` owns the rule. Both ceiling values and any pilot go-ahead remain separate pending owner decisions |
| `0055` | Rationale for optional account selection at create admission (`API-69`) |
| `0056` | Orphan cleanup reads ownership from the store and only a complete pass deletes a key. `PRV-9` owns the ownership rule and `OPS-32` the pass rule; it narrows `0040`'s 2026-10-12 amendment |
| `0057` | After a start, creates on a provider account wait for that account's first complete pass, and the engine logs one summary of what needs a person. `OPS-15` owns both rules. `PRV-41`'s authentication stop, once recorded, now outlives the process |

**Read `ADR-0002` through `ADR-0004` before `12-billing-and-ledger.md`**, and read `ADR-0003`'s
dissent before treating satoshi denomination as settled. The credential question is settled:
customer requests carry a **server-issued bearer token, stored hashed** (`API-39`, reversed
2026-08-13 from a caller-supplied-key scheme after a wire-contract panel found the signing
protocol guarded a non-extractable balance at outsized interop cost). A leaked table of token
hashes discloses nothing usable.

## How much to trust this

Every requirement here wears the same costume — a MUST, a stable identifier, a conformance
item. **The confidence behind them is not uniform, and the formatting hides that.** Read this
before treating a checklist tick as assurance.

- **Nothing here has been validated against a running implementation.** The set was extracted
  from code that never compiled and never ran.
- **Provider facts carry explicit markers** — `[design]`, `[observed]`, `[verify]` — in
  `08-provider-notes.md`. Treat `[verify]` as unverified, because it is.
- **Requirements are reversed in place when they turn out wrong, and the reversals are recorded**
  where they happened rather than tidied away: `DOM-1a`, `PRV-13c` and `OVR-10` were the first three; there have been many since, and the
  amendment markers in place are the record.

That last point cuts the opposite way to how it reads. Recorded corrections mark where a review
happened to collide with the text — they are not evidence that errors get caught. **The honest
inference is the base rate:** three load-bearing reversals across roughly a dozen edits means
the unmarked text plausibly carries similar error density, unmarked.

**The least-reviewed document is identifiable.** `09-known-defects.md` was written before four
separate changes to the product model and has not been re-read against the final one. Weight
accordingly. `03-operation-lifecycle.md` and `06-rescue-install.md` were once in this sentence and
are not any more: `03` has been rewritten repeatedly under review since, and `06` was rewritten on
2026-08-13 (`RSC-26`, `RSC-38`). Both carry their amendment records inline, which is the evidence
to read — not this paragraph.

**A green conformance checklist certifies the requirements that are written down.** It says
nothing about what is missing. The three inventions this paragraph used to list — a wire format,
an adopt operation, the resolution path out of `needs_reconciliation` — were each written
(`13-wire-contract.md`, `OPS-27`–`OPS-38`; adopt was, and `ADR-0020` then withdrew it from v1 as
a verb no launch driver could serve), which does not retire the warning: what is
missing is, by construction, whatever nobody has noticed yet, and `F24` records how that went
last time.

## Requirement conventions

Requirements use RFC 2119 keywords: **MUST**, **MUST NOT**, **SHOULD**, **SHOULD NOT**,
**MAY**. Each is tagged with a stable identifier so it can be cited in code review,
tests, and issue trackers:

| Prefix | Domain |
|---|---|
| `OVR-n` | Overview and scope |
| `DOM-n` | Domain model |
| `PRV-n` | Provider driver contract |
| `OPS-n` | Operation lifecycle |
| `API-n` | HTTP API contract |
| `STO-n` | Persistence |
| `RSC-n` | Rescue and image installation |
| `SEC-n` | Security |
| `DEF-n` | Defect prohibitions |
| `LDG-n` | Billing and the ledger |
| `WIR-n` | Wire contract |
| `CNF-n` | Conformance checklist items |

A conformance item carries no launch tier. From 2026-08-09 to 2026-09-12 each carried one of
**BLOCKING**, **PRE-SCALE** or **DEFERRED** — in prose, and from 2026-09-09 as a tag on the item
line; the tiers were withdrawn whole on 2026-09-12
(`F50`) because an item is a property the system has or does not have, and when to demonstrate
which is a launch plan's question, not this set's. `tools/check_ids.py` refuses a tag on an item. *Amended
2026-12-12 (`ADR-0049`): `OVR-20` answers that question once, for one constrained pilot, without
listing or tagging items.*

### Identifiers are append-only. Text is not.

**AMENDED 2026-08-31.** The rule was doing two jobs and only one was paying for itself.

**Identifiers, absolutely.** An identifier is never reused and never renumbered. This costs nothing
— zero bytes — and it is what makes a citation durable across seventeen documents, commit messages
and future tests. `SEC-46` is cited from six places and `LDG-33` from eight; renumbering silently
repoints every one of them, and a wrong citation in this set is how `SEC-46` shipped an amendment
claiming to have applied while the requirement said the opposite.

**Text, only where a trap sits behind it.** Withdrawn wording is retained when deleting it would let
someone re-lay a trap — something that looked correct, was nearly built, and broke. `PRV-30`'s
`comment` field, `LDG-8`'s posting index, `OPS-36`'s automatic seizure and `PRV-13e`'s failed
versions are all of that kind, and they stay. Withdrawn wording that merely records a fact that
changed is **deleted outright** — no marker, no tombstone paragraph. Nobody re-adds five reserve
columns by accident.

**Deleting the text is not reusing the number.** The gap in the sequence *is* the tombstone. A
published requirement whose text is deleted goes in the withdrawn-identifier index below so an old
citation still resolves. `tools/check_ids.py` reads that index. **Amended 2026-10-11 (`pv-ucs.2`; `docs/verification/pv-ucs.2-2026-10-11.md`):** identifiers removed before their revision reached master are a separate, narrow class.
The gate's exact `UNMERGED_RESERVED` registry records them, permits their gaps and historical ADR
mentions, and refuses their reuse or citation in live root documents. They are not withdrawn
published requirements and get no withdrawal markers. All other missing identifiers and dangling
citations remain errors.

*The measurement behind the change: 61 of 719 requirements carried an amendment record and 199 lines
carried a marker, about 2% of the set. Retention was never what made this large; 719 requirements
did. But its value is wildly uneven, and the test above is what separates the halves.*

### A decision gets its identifier when it is accepted, not when it is written

**Added 2026-08-31, from a defect this convention would have caught.** A review session accepted
forty-seven changes. Forty-six were phrased against an identifier — "amend `LDG-38`", "add
`OPS-42`" — and one was phrased as "record this in `07-security-requirements.md`". That one was
never written, and it was the only one that could not be. Checking the other forty-six was a `grep`;
checking the last one required remembering it existed.

So: **when a decision is accepted, name the identifier that will carry it** — the requirement it
amends, or the next free number in the right namespace if it needs a new one. Mint the number at
acceptance. An accepted decision with no identifier has nothing to search for, and the gates cannot
help: nothing dangles, because nothing points at it.

This costs one line at decision time and turns "did we apply everything?" into a command.

### Withdrawn identifiers

Deleted from the documents. Never reused. Listed so an older citation still resolves.

| Identifier | Was | Why it went |
|---|---|---|
| `DOM-12` | A round-trip rule for the rescue-session type | Folded into `DOM-11`, which forbids persisting one at all. `DEF-9` keeps the defect it came from |
| `API-30` | The front service's tenant-override rule | `ADR-0001` chose one deployable; the header it governed does not exist |
| `API-31` | The front service's own audit log | Same shape, same reason. `SEC-32` already names the identity and tenant |
| `PRV-24` | The driver's iPXE shebang check | Swept with the rest of the iPXE surface — `DOM-22` deferred the capability from v1 and no launch driver declares it |
| `SEC-40` | Where per-principal ceilings live | `SEC-39` carries the whole obligation unconditionally |
| `SEC-25` | "Installs and deletions MUST carry a per-request destructive acknowledgement" | A word-for-word restatement of `API-14`, adding no security obligation. Deleted 2026-09-02 under this document's own scope note; `SEC-39` is the requirement that says something about what an acknowledgement is worth against a caller that is a program |
| `SEC-26` | "Orders MUST carry a per-request purchase acknowledgement *and* an account-level opt-in" | Same, for `API-15` and `PRV-10` |
| `CNF-66` | The front service's chosen tenancy option, recorded | Conditional on a deployment shape `ADR-0001` deleted |
| `CNF-67` | The front service's per-tenant signing or allowlist test | Same |
| `CNF-68` | The front service's own audit log, joined by correlation id | Same |
| `CNF-75` | "Recorded which separation form it chose" | The form is a constant, so the item tested nothing |
| `CNF-204` | A duplicate of `CNF-193`'s middle clause | Duplicate |
| `CNF-205` | A duplicate of `CNF-198` | Duplicate; its one distinct assertion moved into `CNF-198` |
| `WIR-6` | The Ed25519 signed byte string | Reversed by `API-39`, which carries the argument in full — elaborate authentication guarding a non-extractable asset, at the cost of the most interop-fragile construct in the set |
| `WIR-7` | Clock-skew tolerance for the signature timestamp | Nothing is signed |
| `WIR-8` | Ed25519 key rotation | Superseded by `WIR-38`, authorized by the recovery credential |
| `OPS-7` | Lease renewal on a heartbeat | `ADR-0016`: one engine; there is no lease to renew |
| `OPS-9` | Atomic machine-lock acquisition and takeover | `ADR-0016`: `OPS-8`'s at-most-one-running rule is a store index, and defer-on-refusal moved into `OPS-8` |
| `OPS-10` | Machine-lock lease renewed with the operation lease | `ADR-0016`: neither lease exists |
| `OPS-14` | The lease sweeper | `ADR-0016`: with one writer, `OPS-15`'s startup pass is the whole sweep |
| `PRV-28` | Adoption as get-machine plus a local row | `ADR-0020`: adopt is withdrawn from v1; no launch driver can price a machine it did not buy |
| `API-18` | Adoption as an operator-only verb with entitlement by assignment | `ADR-0020`; the history stays in place because `DEF-1` is why it was operator-only |
| `WIR-18` | `POST /v1/machines/adopt` | `ADR-0020`; returns synchronous, in `API-48`'s list |
| `LDG-36` | Adopt places a commitment and gets a runway | `ADR-0020`; its reason is why the return is read-first |
| `SEC-7` | Adoption requires entitlement proof | `ADR-0020`; `DEF-1` keeps the defect |
| `CNF-258` | Adopt places a commitment and gets a runway | `ADR-0020` |
| `OPS-17` | Sweep interval tied to lease duration | `ADR-0016`: no lease, no interval |
| `OPS-18` | Requeue restricted by kind | `ADR-0017`: requeue is deleted |
| `OPS-19` | Requeue audit trail | `ADR-0017`: the episode and `WIR-51`'s `reason` carry it |
| `OPS-20` | Requeue places a second order, reuses and re-prices the commitment | `ADR-0014` withdrew it for creates; `ADR-0017` deleted the verb |
| `OPS-34` | Requeue equivalence check | `ADR-0017`: nothing is requeued, so nothing is compared. `F38` holds the `target` history |
| `OPS-46` | The admissible requeue set | `ADR-0017`: reduced to one kind by `F39`, and that kind's recovery is `API-64`'s `retry` on the episode |
| `STO-2` | Conditional upsert for the machine lock | `ADR-0016`: `machine_locks` is deleted; `STO-51` is the index that replaces it |
| `STO-11` | `machine_locks` primary key | Same |
| `STO-20` | `operation_requeues` audit columns | `ADR-0017`: the table is deleted with the verb |
| `API-19` | Requeue is operator-only | `ADR-0017`: `API-64`'s `retry` carries the operator-only rule |
| `WIR-28` | `POST /v1/operations/{id}/actions/requeue` | `ADR-0017`: `WIR-51` is the episode surface. Its fixture carried an acknowledgement its own prose forbade — `F43` |
| `RSC-37` | The operation lease during a long install, renewed by heartbeat | `ADR-0016`: no lease; a long install simply holds the machine (`OPS-8`) |
| `SEC-28` | Requeue operator-only and re-purchase explicit | Both cited rules are deleted by `ADR-0017`; restating `API-64` here would be the second copy the scope note forbids |
| `CNF-28` | A worker whose lease is stolen mid-flight abandons its work | `ADR-0016`: `CNF-290`'s restart clause is the analogue, and `ADR-0019` deleted the stale-epoch one |
| `CNF-48` | A 90-minute install does not lose its lease | `ADR-0016`: nothing to lose |
| `CNF-221` | The requeue equivalence test | `ADR-0017`: it tested `OPS-34` by name |
| `CNF-261` | Two operations racing `machine_locks` | `ADR-0016`: `CNF-290` and `CNF-27` assert `STO-51`'s index instead |
| `CNF-372` | Residual backends covered by durable external connection admission | Withdrawn by `ADR-0048`; the changed saturation/recovery contract is `CNF-373` |

*Swept 2026-08-31. The `machines` table also lost five `reserve_*` columns in the same pass —
written by nothing, read by nothing, and left over from the `holds` model `LDG-30` replaced on
2026-08-12. Columns carry no identifier, so they are recorded here rather than listed above.
`CNF-5` left this table 2026-09-09: it survives in the checklist as a marker bullet, which is the
retained-trap case above, not a deletion.*

*Amended 2026-10-08 (`ADR-0037`, accepted 2026-10-06): `provider_observations.kind` is dropped
with the billing-stop sample kind. See `STO-53` for the amended table. Columns carry no
requirement identifier.*

## Language and runtime

Nothing in this specification assumes a particular language or HTTP framework, and
`02-provider-contract.md` "deliberately does not give a signature in any language."

**The database engine is no longer open**: it is PostgreSQL (`ADR-0015`, 2026-09-06). That was
always the one choice with architectural consequences — the reference implementation used Rust,
an async HTTP framework and SQLite, and only the last of those reached the requirements.
`05-persistence.md` still states what the store must provide rather than how, so a
reimplementation is free to satisfy `STO-1`–`STO-7` another way; what it may not do is satisfy
them on an engine that forbids a second `api` replica. `api` is the module that scales; the
engine is deliberately one supervised process (`ADR-0016`), and its outage window is alarmed
rather than replicated away (`OVR-18`). That the process is one is, in `OPS-47`'s words, "a
deployment obligation" (`ADR-0019`); `OPS-50` refuses a superseded engine's writes ("the
transaction MUST roll back", `ADR-0047`).

For the supported initial deployment profile, see `05-persistence.md` (`ADR-0048`).

## Status

These documents describe a target system. No part of them has been validated against
a running implementation. Provider API details in `08-provider-notes.md` are marked
**per item**, each with a dated confidence note: some were read out of the reference
adapters and never checked, some have since been verified against current provider
documentation, and the DigitalOcean section came from neither — the reference set had
no such driver. Read the marker on the fact you are about to rely on, and verify
against current provider documentation before implementing an adapter.
