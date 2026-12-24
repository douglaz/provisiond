# The forward stress term covers accounts paid directly in bitcoin

**Status:** accepted specification amendment (2026-12-24). `LDG-76` owns the calculation.

## Context

`LDG-20` requires solvency to be checked with "the provider-currency pair adverse by 15%, an
inaccessible venue for seven days, no new top-ups, and every existing balance consumed with maximum
provider cost through cancellation". `LDG-75` adds the result as `stress_sats`. Neither stated the
calculation, so a funded deployment could not complete the check, and `LDG-40` lets only a complete
passing check lift a halt.

## Decision

- **Scope.** The term covers only the provider accounts the operator declares as paid directly by
  the held bitcoin. With the venue inaccessible, satoshis cannot pay any other account's bill in
  time. An undeclared account keeps the check incomplete.
- **Direction.** The satoshi loses 15% of its value, so a cost of X satoshis becomes X / 0.85.
- **Amount.** The payable's extra cost, plus the excess over the customer balances of the stressed
  provider cost they can buy. That cost follows from the margin and the haircut already in every
  customer price.
- **Declaration.** `OVR-19` registers `bitcoin_direct` for each provider account.

## Considered and rejected

- **X × 1.15.** It asks for less than the cost after a 15% fall: 1.15 is below 1 / 0.85.
- **Treat an undeclared account's stress as zero.** A complete check could then clear a halt while
  an exposure is known and uncounted.
- **Count the open commitments beside the balances.** A commitment is part of its tenant's balance,
  so the same satoshis would count twice.
- **Average the margin over the offers.** A balance can be spent wholly on the offer with the
  lowest margin.

## Consequences

- A setup fee carries no margin, so one offer with a setup fee removes the margin from its account
  and currency. In `LDG-76`'s example the balance part would rise from 18,590 to 120,449 sats. This
  overstates the cost of a balance only partly spent on setup fees.
- A deployment with an account that needs an exchange cannot complete the check in this version, so
  a halt there does not lift.
- `CNF-311`'s fixed stress figures now follow from the calculation, and it gains funded, cleared and
  undeclared cases.
- `Provisiond.Payables` holds the calculation and its theorems.
