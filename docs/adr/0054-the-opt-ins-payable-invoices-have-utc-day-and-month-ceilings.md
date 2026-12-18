# The opt-in's payable invoices have UTC day and month ceilings

**Status:** accepted specification amendment (2026-12-18). Choosing the two ceiling values
and any pilot go-ahead remain separate owner decisions.

## Context

`ADR-0052` bounds a hosted pilot with a wallet funded once, outside the deployment. It
rejected an application spending counter as that bound, because such a counter "depends on the
system that can lose track of an order after dispatch, which is the failure the pilot must
bound." `ADR-0053` then added `max_invoice_sats`, which the deployment enforces on each invoice
in addition to the wallet.

Between those two bounds nothing limits pace. Invoices that each fit `max_invoice_sats` can
become payable one after another until the wallet is empty, and `OVR-20` asks for an
independent read only "at least once each UTC month". A fault that keeps producing payable
invoices is then bounded in total and unbounded in how soon it reaches that total.

## Decision

The day and month ceilings limit how quickly payable invoices can consume the pilot's
budget. The dedicated wallet remains the independent bound when the deployment loses track of
an order after dispatch. See `ADR-0052` for the wallet design and `OVR-20` for the pilot's operating
conditions.

A payable decision is the deployment's last reliable observation of what it has offered the
payer. Confirmation can arrive much later. `OVR-21` owns the ceiling rule, `OVR-19` the
parameter register, and `STO-61` the durable evidence. Aligning the month with the billing
period gives operators a shared calendar for spend and accrual. See `LDG-68` for the period
definition.

## Considered options

- **Rely on the wallet alone.** It bounds the total. A full drain inside one day stays within
  it.
- **Count confirmed payments.** A payable invoice not yet paid would count for nothing, so
  several could be outstanding at once, each fitting the ceiling on its own.
- **Net refunds and returned credit against the count.** The window would reopen for money
  that came back by a path the payer did not approve.
- **Rolling 24-hour and 30-day windows.** Fixed windows cost one known weakness, stated under
  consequences. Fixed windows use the billing calendar in `LDG-68` and give operators
  a stable window identifier even when a decision finishes after the boundary.
- **A count held in process memory.** A restart would zero it.

## Consequences

- `00-overview.md` gains `OVR-21` and updates `OVR-19` and `OVR-20`. `CNF-381` and
  `CNF-382` exercise the ceilings.
- Two adjacent windows can each be filled, so up to twice the day ceiling can become payable
  within a few hours on either side of `00:00:00Z`, and likewise for the month. The month
  ceiling limits the first case and the wallet the second.
- The payer's routing-fee budget remains relevant even when both ceilings have room. See
  `OVR-20` for the payer's limit and the stop procedure.
- After a restart with `allow_orders` false, the invoices that can still become payable belong
  to creates claimed before it, one invoice each, each within the cap its create was admitted
  under.
- `tools/formal/` gains `Provisiond.SpendCap` for the ceilings, `Provisiond.PilotStop` for
  the stop lever and the loss of the opt-in, and `Provisiond.PayFirst` for the pay-first
  create's steps from its claim to its resolution. Each guard has a refused and an admitted
  witness and a row in `.github/workflows/ci.yml`. A theorem is not conformance
  (`ADR-0025`), and the checklist items stay open until a running implementation demonstrates
  them.
