# Two requests may be repeated after a lost reply

**Status:** accepted specification amendment (2026-12-24). `OPS-12` owns the rule. `ADR-0066` adds a third request (2027-01-01).

## Context

`OPS-12` allowed no automatic repeat of a mutation whose outcome is unknown. Two requirements
need an effect that a lost reply leaves in doubt. `LDG-20` requires the deployment to "Cancel
unsettled Lightning invoices on unexpired deposits" during a halt, and a cancellation that never
arrived leaves the invoice payable. `PRV-9` requires `OPS-32`'s sweep to delete an owned key
registration, and a registration that survives blocks the caller's next create with that key.

## Decision

`OPS-12` lists the two requests that may be repeated, each named by its exact identifier. The list
is closed. Neither request can buy or spend, and a repeat leaves the same state as one request. A
cancellation that lost to a settlement still credits the payment under `LDG-20`.

A key deletion that names only a fingerprint is outside the list. A later registration of the same
public key has the same fingerprint, so a repeat could remove another operation's registration.

## Considered and rejected

- **Read the invoice or key state first, and repeat only when it is proven unchanged.** It needs a
  new read on the rail, and a halt would wait longer whenever that read fails.
- **Repeat any goal-state request, machine deletes included.** `ADR-0013` rejects this for a
  machine: if a provider ever reuses an identifier, the repeat destroys a stranger's machine.

## Consequences

- `CNF-32` counts requests by kind and identifier, and fails on any other repeat.
- `ADR-0013`'s remark that `OPS-12` has no exceptions is amended. Its rejection of repeating a
  delete stands.
