# A create may leave the provider account unnamed; the choice is made once, at admission

**Status:** accepted (2026-12-18). See `OVR-20` for pilot admission.

## Context

Until this decision, a create had to name its account. A tenant with several assignments
read a catalogue per account, chose one, and learned that its choice was unreachable,
rejected, terminated or closed to orders only from the refusal. See `API-57` and `API-62`
for assignments.

The design has to reconcile purchasing convenience with the risk of two orders or two
commitments for one request. `ADR-0014` records the consequences when someone other than
the caller decides what the caller's balance will buy.

## Decision

Allow the caller to delegate the account choice at admission (`API-69`). The admitting
snapshot makes the choice explainable even when a catalogue read and a create arrive at
different times. See `WIR-17` for the request and `WIR-29` for the catalogue.

Equal identifier strings can denote different offers across driver kinds (see the Offer table
in `01-domain-model.md`). See `API-69` for ambiguity handling and `WIR-17` to name the account.

## Considered options

- **One automatic fallback inside the operation**, after a rejection the provider gave before
  accepting the order. It would let a create survive one account's refusal without the caller.
  Rejected for now: it needs an amendment to `ADR-0014` and a second argument that the first
  order request bought nothing, and the benefit over a fresh create by the caller is one round trip.
  It can be reopened with evidence from the admission-only rule.
- **No selection**: the caller names the account, as before, and only the catalogue is merged.
  Rejected: every caller would then carry its own copy of the eligibility conditions, read
  from a catalogue that is advisory by the time the create arrives.
- **A weighted or pluggable score** over price, region, quota and load. Rejected: a score
  nobody can state in one sentence cannot be explained to the customer it placed, and the
  inputs beyond price are not facts the admitting transaction holds.
- **Choosing at claim instead of admission.** A later choice could require repricing an
  open commitment. See `LDG-11` and `API-7`.

## Consequences

- `04-api-contract.md` gains `API-69`; `WIR-17`, `WIR-29`, `WIR-30` and `WIR-9a` are amended;
  `CNF-383` and `CNF-384` exercise the rule.
- `Provisiond.Selection` formalizes the safety properties of `API-69`. The selection
  witnesses are exercised by the `Selection` rows in `.github/workflows/ci.yml`. See
  `ADR-0025` for what the proofs establish and how they relate to conformance.
