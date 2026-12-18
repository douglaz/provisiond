# The opt-in's payable invoices have UTC day and month ceilings

**Status:** proposed specification amendment (2026-12-18), written together with the formal
modules that check it. Accepting the rule, choosing the two values and any pilot go-ahead are
separate decisions.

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

`OVR-21` owns the rule and `OVR-19` registers its two parameters.

- **Two ceilings per opted-in provider account.** `max_daily_invoice_sats` and
  `max_monthly_invoice_sats` are startup-validated wherever `internal_pilot` is enabled. They
  sit between the per-invoice cap and the wallet and replace neither. The wallet remains the
  bound that holds when the deployment is wrong.
- **Payable decisions are what is counted.** The decision is the deployment's own durable
  write. Payment happens outside it, and the deployment learns of a payment late or not at all.
  Counting decisions therefore never undercounts what the payer was handed.
- **The count only grows.** An expiry, a refund, returned provider credit, a customer debit, a
  resolution and operation retention leave it unchanged. `ADR-0052` gives the reason for
  credit and refunds: spending returned credit "can buy service outside the payer's approval",
  and refunding the payer wallet "would allow it to spend more than its opening balance over
  the pilot."
- **Fixed UTC windows.** A day runs from `00:00:00Z` to the next. The month is the billing
  period of `LDG-68`, so the meter and the ceiling share one boundary and one half-open reading
  of it (`Provisiond.Period.key`).
- **The record is the counter.** Each decision reads both windows from the durable record in a
  transaction serialized per provider account. A restart therefore counts what its predecessor
  counted. A promotion enters the recovery incident even when it is expected to have lost
  nothing, and every invoice is refused while that incident's record is open, because a
  promotion that did lose a payable decision would otherwise undercount it.
- **Loss of the opt-in refuses.** An invoice decided while `internal_pilot` is off is recorded
  as refused. `OVR-20` holds that sentence beside the suspension of payer authorizations.

## Considered options

- **Rely on the wallet alone.** It bounds the total. A full drain inside one day stays within
  it.
- **Count confirmed payments.** A payable invoice not yet paid would count for nothing, so
  several could be outstanding at once, each fitting the ceiling on its own.
- **Net refunds and returned credit against the count.** The window would reopen for money
  that came back by a path the payer did not approve.
- **Rolling 24-hour and 30-day windows.** Fixed windows cost one known weakness, stated under
  consequences. In return the month is the boundary `LDG-68` already defines, and a window's
  count never changes after the window ends.
- **A count held in process memory.** A restart would zero it.

## Consequences

- `00-overview.md` gains `OVR-21`. `OVR-19` registers `max_daily_invoice_sats` and
  `max_monthly_invoice_sats`, and `OVR-20` points at the rule and holds the refusal while the
  opt-in is off. `CNF-381` and `CNF-382` exercise the ceilings.
- Two adjacent windows can each be filled, so up to twice the day ceiling can become payable
  within a few hours on either side of `00:00:00Z`, and likewise for the month. The month
  ceiling limits the first case and the wallet the second.
- The ceilings count invoice amounts. Routing fees stay with the payer's own limit in `OVR-20`.
- After a restart with `allow_orders` false, the invoices that can still become payable belong
  to creates claimed before it, one invoice each, each within the cap its create was admitted
  under.
- `tools/formal/` gains `Provisiond.SpendCap` for the ceilings, `Provisiond.PilotStop` for
  the stop lever and the loss of the opt-in, and `Provisiond.PayFirst` for the pay-first
  create's steps from its claim to its resolution. Each guard has a refused and an admitted
  witness and a row in `.github/workflows/ci.yml`. A theorem is not conformance
  (`ADR-0025`), and the checklist items stay open until a running implementation demonstrates
  them.
