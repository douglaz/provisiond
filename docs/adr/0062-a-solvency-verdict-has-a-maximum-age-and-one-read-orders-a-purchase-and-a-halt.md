# A solvency verdict has a maximum age, and one read orders a purchase and a halt

**Status:** accepted specification amendment (2026-12-27). `LDG-40` owns both rules.

## Context

`LDG-40` stores the solvency verdict, and every purchase and every mint reads it. Nothing said how
old the verdict may be, so a check that had stopped running, or could not read the balances, left
its last pass in force for any length of time (`pv-rkf3`). Nothing said either which comes first
when a halt is recorded while a purchase is being admitted (`pv-gnj6`).

## Decision

- **Maximum age.** `OVR-19` registers it. The time of the last counted check is stored beside the
  verdict. Past that age the deployment refuses to mint a deposit and refuses a bill-increasing
  operation, with a retryable refusal of its own.
- **What counts.** A check that read both balances and evaluated every term it can value, complete
  or not. A missing rate already has its own rule and must not stop every sale.
- **What does not stop.** The refusal is not the solvency halt. Invoices stay payable, and crediting,
  metering, reads and deletion go on. It ends by itself with the next counted check.
- **Order.** The admission reads the verdict and its time once, in the transaction that opens the
  commitment, and that read decides.

The maximum age bounds the time in which a purchase can rely on an old verdict after any event that
raises the required cover: a rate move, a new payable, a released commitment, or one nobody
thought of. No list of events is needed.

## Considered and rejected

- **A new check after each named event, before the next purchase.** Every write of such an event
  would have to touch the one `funding_health` row, which joins unrelated writes on one lock, and
  an event missing from the list would leave the old verdict in force without a sign.
- **Set the solvency halt when the check is too old.** The halt cancels invoices and stays until a
  complete check passes. Not knowing is not a computed shortfall.
- **Only state how often the check runs.** A check that runs on time and cannot read a balance would
  still leave its old verdict in force.
- **Lock the verdict row for each admission.** Every purchase of every tenant would wait on one row.
  A purchase that read just before a halt adds one commitment, which the next check sees.

## Consequences

- A deployment that cannot read a balance for longer than the maximum age sells nothing until it can.
- The maximum age has to be longer than the time between checks plus the time one takes.
- A restored store carries the time its backup held, so sales wait for a fresh check where that time
  is too old.
- `CNF-390` carries the cases, and `Provisiond.Admission` the refusal's scope. Its purchase tail does
  not carry the new entry.
