# An operator may end an unpaid order the provider removed

**Status:** accepted specification amendment (2026-12-28). `PRV-51` owns the rule. Amends `ADR-0050`.

## Context

`PRV-51` lets an unpaid pay-first create end as `absent` on a provider read made after its invoice
expired. A provider can remove an unpaid order, with its invoice, about an hour after it was made. If
the engine was stopped from before the invoice's end until after that, nobody ever made that read,
and nobody can make it any more. An empty listing does not show that nothing was paid. The customer's
reserve was then held without an end, short of an abandonment.

Two more questions were open. `OPS-27` could be read to resolve such a create by itself (`pv-5n0y`),
and no conformance item said that an unpaid create is never resolved `observed` (`pv-vccd`).

## Decision

- **Evidence.** The operator's own paying node takes the place of the provider's read. An invoice
  that has expired, and that the node neither paid nor can still pay, bought nothing.
- **Conditions.** `PRV-51` lists them, and all are needed. The authorization is withdrawn before the
  node's record is read, so no payment can begin after the read.
- **An operator only.** No unpaid pay-first create is resolved `absent` by the service, because the
  service cannot read the payer's record.
- **The command.** `WIR-35`'s `absent` carries the evidence as typed members, so the service checks
  what it can and refuses a payment that succeeded, is in flight or is unknown.

## Considered and rejected

- **Release the reserve when the provider lists nothing.** A paid order the provider lost would look
  the same.
- **Give the service read access to the paying node.** `PRV-51` keeps payment outside the deployment,
  and the payer holds funds.
- **Leave it to abandonment.** `OPS-31` calls that to "accept the loss". Here the operator can show
  that nothing was lost, and the record should say so.
- **Accept only an opaque reference as evidence.** The command could then not refuse a paid order.

## Consequences

- The service trusts the operator's statement about the node. It checks the recorded hash, the times,
  the payment state and its own provider reads.
- A create for which the service recorded no invoice has no hash, so this rule does not reach it.
  `pv-rfpk` stays open for it, and abandonment stays available.
- A payment that is found later is still recorded as the operator's cost (`LDG-39`).
- `CNF-375` carries the cases, and `Provisiond.PayFirst` the conditions.
