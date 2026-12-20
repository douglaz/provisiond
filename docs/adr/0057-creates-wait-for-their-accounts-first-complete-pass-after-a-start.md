# After a start, creates wait for their provider account's first complete pass

**Status:** accepted (2026-12-20). `OPS-15` owns the wait and the summary,
and `PRV-41` the authentication stop.

## Context

`OPS-15`'s startup pass settles what the store knows about interrupted work. It does not look at the
provider. `OPS-32`'s sweep does, but on its own interval, so an engine that has just crashed could
claim a new create while a key or machine left by the crash was still unlisted and unqueued.

`OPS-32` said the sweep "MUST NOT delay caller-initiated work". `ADR-0023` had rejected "a complete
`OPS-32` pass before any claim" for a restore, because it "made an unbounded pass a precondition
while every exposure-reducing mechanism was held down".

## Decision

- At startup the engine begins a pass on every configured provider account that is neither recorded
  `terminated` nor under `PRV-41`'s authentication stop. Creates naming an account wait until a pass
  begun by that process completes on it. `OPS-32`'s sentence gains that one exception.
- `ADR-0023`'s reason does not reach this rule. Only creates wait. Cancellations, deletes and the
  periodic components run as their own rules allow, which during a restore means as `STO-54`'s
  freeze allows, and `STO-54`'s procedure gains no step.
- The wait is process memory. A restart must prove convergence again, so a stored flag would be
  wrong at the moment it is read.
- The engine logs one summary per start of what needs a person. It writes nothing.
- A start no longer waits out the sweep interval before those passes, so `PRV-41`'s authentication
  stop is recorded in `provider_account_status`, whose `credentials_rejected` already had that
  meaning. A later start that reads the record sends nothing on the account. An engine that ends
  before the record commits leaves the next start one more attempt. `API-63` lets the operator
  record `healthy` over the stop once the credential is replaced.

## Considered and rejected

- **Wait on every account before any create.** One unreachable provider would stop sales on all.
- **Wait until nothing is in `needs_reconciliation`.** Resolution can take a provider's whole negative
  window or an operator, and `OPS-27` already owns it.
- **End the wait on a timeout.** `OPS-32` says "An interrupted pass MUST record nothing about
  absence". A timeout would buy without the evidence the wait is for.
- **Return the create with a later `available_at`.** It writes a row for a condition that only this
  process holds, and needs a delay to choose.
- **Keep the authentication stop in process memory.** A supervisor's restarts would then present the
  rejected credential until the provider locks out the source address, and healthy accounts with it.
- **Clear the stop when the credential changes, by storing a hash of the rejected one.** Anyone who
  reads the store could check a guess against it.
- **Clear the stop on a timer, or keep it in a new column.** The timer is the scheduled re-attempt
  `PRV-41` forbids, and the column would repeat what `credentials_rejected` says.

## Consequences

- While a provider account stays unreachable, its queued creates stay queued and their commitments
  stay open. `API-58` and `API-63` still end them. No caller verb cancels a queued create.
- `Provisiond.Startup.current` carries the rule as the guard `createsWaitForPass`, and
  `Provisiond.Startup.startup_converges_owned_state` proves it. The witness pair is
  `Provisiond.Witnesses.create_waits_for_the_pass` and
  `Provisiond.Witnesses.create_claimed_before_the_pass`, with one `ci.yml` row. `CNF-388` is the
  conformance item.
