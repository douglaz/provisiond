# A create may leave the provider account unnamed; the choice is made once, at admission

**Status:** accepted (2026-12-18). Using a second real provider account is not part of this
decision and stays under `OVR-20`.

## Context

A tenant may hold assignments to several provider accounts (`API-57`, `API-62`). Until this
decision a create had to name its account. A tenant assigned three accounts therefore read
three catalogues, chose among them itself, and learned that its choice was unreachable,
rejected, terminated or closed to orders only from the refusal.

The question was how far the deployment may go in choosing for the caller. `ADR-0014` sets the
limit on one side: a create cannot be placed a second time, and the next purchase is a fresh
create submitted by the caller. The risk it guards against is the one that matters here too,
two machines or two commitments for one request.

## Decision

The deployment chooses the account for a create that names none, once, in the transaction that
admits the create and opens its commitment. Nothing chooses again after that. An admitted
create belongs to its account whatever happens to the account or to the order, and a create
that fails is followed, if at all, by a new create from the caller, which is chosen for afresh.

`ADR-0014` is unchanged. This decision adds no path on which an operation orders twice,
because it adds no step after admission at all: the choice is an input to the one order
`ADR-0014` already allows, not a second order.

The choice is by a fixed rule over facts the admitting transaction already reads, so that the
same catalogue and the same account states give the same account, and an operator can say
why a create landed where it did.

`API-69` owns the rule: who is eligible, the order among the eligible, the refusal when nobody
is, and what binds an admitted create to its account. `WIR-17` owns the optional request
member, and `WIR-29` the catalogue a tenant reads across its accounts. This record restates
none of them.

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
- **Choosing at claim instead of admission.** Rejected: the commitment is opened at admission
  against one account's price (`LDG-11`), so a later choice would either reprice an open
  commitment or pick by something other than what the customer was charged.

## Consequences

- `04-api-contract.md` gains `API-69`; `WIR-17`, `WIR-29`, `WIR-30` and `WIR-9a` are amended;
  `CNF-383` and `CNF-384` exercise the rule.
- A create that names its account behaves as it did. A caller that wants a particular account
  keeps the means to say so.
- An account that stops being eligible stops receiving new unnamed creates without anyone
  acting, and starts again when the condition clears. Creates already admitted to it are not
  moved; `SEC-46` and `API-63` still say what happens to them.
- The caller of a failed create decides whether to buy again. The deployment does not decide
  for it, which keeps `ADR-0014`'s principle that an operator may not choose what a
  customer's balance buys.
- Choosing by the lowest commitment sends new creates to the cheapest eligible account until
  it stops being cheapest or eligible. `SEC-43`'s distribution is of tenants across accounts,
  which assignment still decides; selection works inside one tenant's assignment.
- `tools/formal/` gains `Provisiond.Selection`. Each guard has a refused and an admitted
  witness and a row in `.github/workflows/ci.yml`. The order among eligible accounts is stated
  in `API-69` and carried by the model's selector, and no theorem is claimed about it. A
  theorem is not conformance (`ADR-0025`), and the checklist items stay open until a running
  implementation demonstrates them.
