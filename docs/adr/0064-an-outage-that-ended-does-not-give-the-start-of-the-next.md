# An outage that ended does not give the start of the next

**Status:** accepted specification amendment (2026-12-28). `LDG-64` owns the rule and `STO-37` the
field. Amends `ADR-0061`.

## Context

`ADR-0061` counts a machine's outage from its earliest `rate_outage` row with no later `usage_debit`
where the history gives no start. A `usage_debit` posts whole satoshis, so a cheap machine can run
for some time after an outage ended without one. If the history was lost in that time, the row of
the ended outage gave the start of the next, and the machine was cancelled too early.

No stored fact said that a row's outage had ended. A row closes on a qualifying return and also when
the machine stops, and a machine that stops and runs again in the same outage has to keep its start.

## Decision

- **Record the end.** The write that accepts a qualifying return sets `outage_ended_at` on the
  currency's rows, those an exit closed before it included. An ended row never gives the start.
- **Without a row,** the start is the last charged instant as before, or the end of the latest closed
  window where that is later. That window is already absorbed, and the next row starts there too.
- **Not known counts as present.** A row with no recorded end and no later debit still gives the
  start. The return can have been lost with the history, and nothing can then tell the two apart.

## Considered and rejected

- **Read a closed row as ended.** A machine that stopped and started again during an outage would get
  a new start, and a new maximum, at each stop.
- **Count from the last charge when the end is not known.** The customer's machine would live longer.
  The operator would pay for it: each loss of history would start the count again, with no bound on
  the sum for one machine.
- **Keep the returns in a table of their own.** It would be lost by the same restore, and every reader
  would have to join it.

## Consequences

- A restore to a time before the return can still cancel a machine early, by at most the time from the
  old row to the present outage's start. The operator is alerted, as for any outage with no start.
- The write that accepts a return touches every row of the currency with no recorded end.
- Rows from before this field have a null unless the stored history shows their return.
- `CNF-184` carries the cases, and `Provisiond.Rate` the start with its guard
  `endedRowGivesNoStart`.
