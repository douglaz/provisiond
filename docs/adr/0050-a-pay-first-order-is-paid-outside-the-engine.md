# A pay-first order is paid outside the engine, and only a paid, delivered order charges a customer

**Status:** landed (2026-12-13, `92d8af1`). The owner asked for the amendment to be written and
reviewed before implementation.

**Amendment (2026-12-15).** The local pay-first journeys use a 31-day declaration for one calendar
month and the provider's actual paid expiry for entitlement. A duration fixed before the order
can cover February and a 31-day month without moving an actual expiry. `PRV-51` owns the
declaration and the payer handoff. The restricted record belongs to `STO-61`.

For settlement, retain when the machine was first observed delivered. A machine can appear in
the provider's inventory after its paid period has ended. The pre-expiry delivery requirement
in `PRV-51` keeps that late discovery from becoming a customer debit.

BTC pricing uses the fixed unit conversion in `LDG-4`. Market observations measure an
exchange between currencies and add no information to a conversion within BTC.

A provider can apply previously returned credit during an invoice request. The renewal read
alone cannot guard that separate setting, and a read of credit auto-apply cannot lock it. For
that reason the operator controls the settings through the request and the driver brings any
contrary evidence into reconciliation. The exact stopped-in-grace state and commitment release
belong to `DOM-19` and `LDG-32`. The operator's late-payment exposure is accounted for under
`LDG-39` and `LDG-75`. An entire UTC month's accrual would disappear if a single-machine invoice
were recorded as covering that month.

## Context

Every provider this set was written for bills the operator after the machine exists. Some
providers take payment first: the provider accepts an order unpaid, issues an invoice for it, and
provisions only once the invoice is paid. One such provider's software was run end to end on a
test network on 2026-12-13 (`docs/research/pay-first-trial-2026-12-13.md`). The run showed an order
row with no payment and nothing provisioned, automatic renewal on by default, a 600-second invoice
from a separate call, provisioning after payment, and a delete that returned unused paid time as
account credit rather than money.

Four things in the set do not fit that shape as written:

- A create is one order request followed by verification. Here an accepted order has bought
  nothing; the invoice and the payment are separate effects, each of which can be lost.
- Someone has to pay the invoice, and nothing in the deployment may. `SEC-48` says "The
  credential MUST NOT be able to: pay an invoice or send a keysend", and `OVR-10b` keeps the
  lifecycle side away from rail material.
- A lost invoice reply or an expired invoice invites a second invoice for the same order, and two
  payable invoices can mean two payments.
- The provider's money comes back, if at all, as credit at that provider, which is not money the
  operator or a customer holds.

## Decision

`PRV-51` owns the rule; the requirements it touches carry pointers to it. In short:

- A pay-first ordering channel is declared in the descriptor. Step 9's order request is the unpaid
  order. Each later effect — renewal turned off and read back, the invoice issued, the invoice
  paid, the machine delivered — is recorded before the next is attempted.
- **The engine never pays.** A payer the operator runs outside the deployment pays a recorded
  invoice on an authorization made outside the engine. The deployment holds no credential that can
  make it pay and applies no cap of its own: the payer's balance and the operator's approval bound
  the spend.
- The engine never requests a second invoice. After the order is accepted every failure is
  ambiguous, and an unpaid create is resolved absent only once every invoice issued for the order
  is shown unable to settle, on the provider's record and on the payer's. A new invoice comes only
  from a new create.
- The machine is recorded with its paid expiry as a scheduled cancellation, so the customer's meter
  stops at the end of the paid period.
- A paid order with no machine is never paid again and never charged to a customer; the amount
  paid is an operator deficiency under `LDG-39`'s existing causes.
- Only a create whose invoice the provider's record shows paid, and whose machine settle-time
  verification finds delivered, debits a customer.
- Credit returned on delete is counted as no refund.

## Considered options

- **Let the engine pay through a narrowly scoped payment credential with a cap in the
  implementation.** Rejected: it reverses `SEC-48`'s prohibition, puts payment material on the
  lifecycle side `OVR-10b` keeps clean, and is the in-implementation cap `ADR-0049` already
  rejected, because "the implementation's own view can be wrong exactly when an ambiguous create
  leaves a machine it has not recorded".
- **Treat the accepted unpaid order as the landed order.** Rejected: nothing has been bought, and
  a debit at that point charges a customer for an outcome that has not happened.
- **Request a fresh invoice whenever one expires or its reply is lost.** Rejected: an invoice that
  is still payable, or a payment still in flight, can settle beside the new one.
- **Settle a create `failed` once its unpaid invoice is shown unable to settle.** Rejected: the
  order was accepted, and `OPS-11` keeps every accepted create out of `failed`; resolution
  `absent` reaches the same release without that exception.
- **Count returned credit as a refund.** Rejected: credit at one provider pays no customer and no
  other cost, and counting it would understate what the operator spent.

## Consequences

- The no-correlator fallback stands: a pay-first channel with no verified correlator declares
  `correlator: none`, and an ambiguous order goes to an operator (`PRV-33`).
- Money stays separated. A customer's commitment is released by `OPS-33`'s window as it is today;
  the operator's payment stays open in the payer's record until the provider's record settles it.
- Renewal is specified only as far as turning automatic renewal off. Extending a paid period is a
  new payment under the same rule, specified when a driver needs it.
- Pilot admission belongs to `OVR-20`. The subsequent LNVPS wallet decision is in `ADR-0052`.
- No driver is added to the launch set (`ADR-0010`).
