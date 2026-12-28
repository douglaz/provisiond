# A price ages from its quote, and an outage with no known start counts from the last charge

**Status:** accepted specification amendment (2026-12-27). `LDG-59` owns the age of a price and
`LDG-64` the outage's start and the reach of its bound. Amends `ADR-0029`.

## Context

Three rules of the exchange-rate outage left a gap.

- A price's age was counted from the time the pass read it. A quote that was already almost as old
  as the staleness bound could then be used for almost twice the bound.
- The outage's start is replayed from the stored observations. Where the store holds none that
  shows a rate, as after a restore that lost them, there was no start, so no deadline, and no
  machine was ever cancelled.
- The bound cancelled every machine of the currency, including one whose whole period had already
  been paid to the provider. Cancelling that machine saves the operator nothing.

## Decision

- **Age.** A quote's age counts from the time its source gives for it. The oldest quote the pass
  counted decides how long the observation may be used. The row's stamped bound becomes the time
  that quote had left, so live reads, replay and pruning keep one formula and `observed_at` keeps
  its meaning. A quote with no time, or with one after the pass's reading, is not counted.
- **Start.** Where history gives no start, each machine's outage starts at its last charged
  instant. The meter's mark moves during an outage, so the `rate_outage` row holds the instant the
  first such posting moved it from, and the start does not move with the mark. *Amended 2026-12-28 by
  `ADR-0064`: a row whose outage is recorded as ended no longer gives the start.*
- **Pay-first machines.** The bound does not reach them. They have no deadline and end at their
  paid expiry. This is a default that may be switched later, and `LDG-64` is its only home.

## Considered and rejected

- **Store each quote's time and let every reader compare them.** Every reader would carry a second
  formula, and pruning would have to keep the quotes.
- **Move `observed_at` back to the oldest quote's time.** It would change which observations are in
  the window and which one is the newest.
- **Count from the current mark.** Each posting during the outage would move the deadline later and
  the bound would never be reached.
- **Count from the instant the loss was noticed.** A restart or a second restore would start the
  count again.
- **Store a start for the outage.** `LDG-64` says "compute the outage's deadline from history, and
  store it nowhere", and the row the meter already writes holds the instant needed.

## Consequences

- A rate can end sooner than before. The staleness bound has to leave room for the usual age of a
  source's quote as well as the time between passes; otherwise the rate lapses between passes.
- After a restore, a machine last charged long ago can have a deadline that has already passed. The
  restore grace still holds its cancellation, and the operator is alerted.
- Machines in one currency can have different deadlines while history gives no start.
- A quarantined machine's meter opens no new row, and a row opened before the quarantine still holds
  the start. Only a machine with no such row starts again at its re-entry, when it stops and is
  reported running again during such an outage.
- A pay-first machine keeps running through an outage longer than the bound. If the rate never
  returns, `STO-56`'s closure of a restore record can wait until that machine's paid period ends.
- `max_rate_outage_seconds` and `rate_outage_deadline` are null for pay-first machines.
- `CNF-139` and `CNF-184` carry the cases. `Provisiond.Rate` holds the stamp, the replayed start and
  the per-machine start with their theorems, and `Provisiond.Fence` the reach of the bound.
