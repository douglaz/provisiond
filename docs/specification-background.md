# Specification background

These notes record the origins of the specification and the limits of its original validation.

A language-neutral specification for a multi-provider control plane that provisions,
rebuilds, reimages, powers, and deletes VPS and dedicated (bare-metal) machines.

This directory contains **specifications only**, with one carve-out: `tools/` holds the
gates that check the specifications, and `.github/workflows/` runs them. Nothing that
implements the specified system belongs here, and none should be added. *The carve-out was
made on 2026-08-31 for a concrete reason: the gates had always lived in a scratch directory,
that directory was cleaned by age, and they ceased to exist without anyone noticing. A check
that guards this set has to outlive the machine that last ran it.* The specs were extracted
from a Rust reference implementation. Inspection found that it had never been built or tested
and that two of its load-bearing safety claims had gaps. The *architecture* of that implementation is
worth keeping; the *code* is not. Everything the code got right is written down here as a
requirement, and everything it got wrong is written down in `09-known-defects.md` as a requirement
not to repeat it.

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
| `13-wire-contract.md` | Bodies, headers, bearer auth, the error envelope. Closes `F19`, examined in a panel |
| `docs/adr/` | The decisions, and what was rejected to reach them |

Read `00`, `01`, and `03` first. `03` is the heart of the design — the operation
lifecycle and its treatment of uncertainty is the part that distinguishes this from a
thin API proxy, and it is the part most implementations get wrong.

## How much to trust this

Every requirement here wears the same costume — a MUST, a stable identifier, a conformance
item. **The confidence behind them is not uniform, and the formatting hides that.** Read this
before treating a checklist tick as assurance.

- **The original specification had no validation against a running implementation when it was
  published on 2026-08-09.** The set was extracted from code that never compiled and never ran.
- **Provider facts carry explicit markers** — `[design]`, `[observed]`, `[verify]` — in
  `08-provider-notes.md`. Treat `[verify]` as unverified, because it is.
- **Requirements are reversed in place when they turn out wrong, and the reversals are recorded**
  where they happened rather than tidied away: `DOM-1a`, `PRV-13c` and `OVR-10` were the first three; there have been many since, and the
  amendment markers in place are the record.

That last point cuts the opposite way to how it reads. Recorded corrections mark where inspection
happened to find a problem in the text — they are not evidence that errors get caught. **The honest
inference is the base rate:** three load-bearing reversals across roughly a dozen edits means
the unmarked text plausibly carries similar error density, unmarked.

**One document has received the least scrutiny.** `09-known-defects.md` was written before four
separate changes to the product model and has not been re-read against the final one. Weight
accordingly. `03-operation-lifecycle.md` and `06-rescue-install.md` were once in this sentence and
are not any more: `03` has been rewritten repeatedly after inspection since, and `06` was rewritten on
2026-08-13 (`RSC-26`, `RSC-38`). Both carry their amendment records inline, which is the evidence
to read — not this paragraph.

**A green conformance checklist certifies the requirements that are written down.** It says
nothing about what is missing. The three inventions this paragraph used to list — a wire format,
an adopt operation, the resolution path out of `needs_reconciliation` — were each written
(`13-wire-contract.md`, `OPS-27`–`OPS-38`; adopt was, and `ADR-0020` then withdrew it from v1 as
a verb no launch driver could serve), which does not retire the warning: what is
missing is, by construction, whatever nobody has noticed yet, and `F24` records how that went
last time.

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

The separate [Rust prototype](https://github.com/douglaz/provisiond-rust) has since exercised
selected requirements against provider and payment simulators and real PostgreSQL. Its
[conformance map](https://github.com/douglaz/provisiond-rust/blob/master/docs/conformance-map.md)
records which requirements have evidence. The validation covers a subset of the target system.

Provider API details in `08-provider-notes.md` are marked
**per item**, each with a dated confidence note: some were read out of the reference
adapters and never checked, some have since been verified against current provider
documentation, and the DigitalOcean section came from neither — the reference set had
no such driver. Read the marker on the fact you are about to rely on, and verify
against current provider documentation before implementing an adapter.
