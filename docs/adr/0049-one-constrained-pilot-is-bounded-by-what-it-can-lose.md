# One constrained pilot is bounded by what it can lose, not by a count of items

**Status:** accepted (2026-12-12, the owner's decision: "E: limit what it can lose
(Recommended)", shown with "One machine, own account, your spending cap, pretend money. Proves
spending limits, cleanup, credential and crash recovery first. Needs a spec change; offline test
first ($120 cap)."). The spending cap's value, every real order and the pilot's go-ahead stay the
owner's.

## Context

`10-conformance-checklist.md` opened with "What an implementation must demonstrate before it
touches a real provider account." and says "**Every item gates, and there are no tiers**". Some
items have an assertion that cannot be demonstrated without the account that sentence keeps out of
reach:

- `PRV-34`: "`CNF-180`, `CNF-147` and `CNF-281` place real orders, because test mode cannot reach
  the listing."
- `CNF-147`: "Exercise the dedicated path end to end against a real Hetzner Robot machine".
- `CNF-181`'s auction half: the same create "resolves automatically through `CNF-180`'s path",
  which takes a real order.
- `CNF-182`: "Asserted by placing an order with the acknowledgement absent and confirming the API
  returns a `Cancelled` transaction and no server." This is the live provider API in test mode,
  not a purchase.
- `CNF-321`: "run a machine for 61 minutes and delete it; record the invoice showing two hours."

A gate that requires every item before any real account therefore cannot be passed as written.
The rest of the checklist is large, and much of it protects customers and customer money that a
pilot paid for by the operator, with no customers, does not have.

`F50` withdrew launch tiers because "an item is a property the system has or does not have, and
*when* to demonstrate which is a launch plan's question, not this set's". A list of pilot items in
this set would be a tier by another name, and would drift from the items the way the tiers' reasons
did.

## Decision

`OVR-20` permits one constrained pilot against a real provider account before every item is
demonstrated. Its bound is exposure: one dedicated account, one machine, a spending cap the operator
states, no customer money, and independent reads of the provider's own record, with every
surviving or unaccounted resource released through the provider. The cap bounds spend, not only
approvals: an order is priced at the highest price the claim re-check would still dispatch, each
approval's worst case sets the date by which its resources' cancellations must be effective, and
the operator recomputes the worst case at every read, counting whatever is still open again from
that read, and cancels everything open while one billing period of reserve per open resource
still fits under the cap. A test-mode order request counts as an order until the provider shows it
bought nothing, and an outcome counts as resolved only on the provider's evidence, never on a local
abandonment. Leaving any condition stops new paid creates and refuses a queued one at its claim
after a restart; a create already claimed can still send its order and counts until its outcome is
resolved. The pilot starts only on the
operator's recorded go-ahead after its gate is met.

Its gate lists no set of items. Every item is demonstrated first except one the pilot's admission
record shows waiting for a stated reason: the pilot's configuration cannot reach it, it protects only
customers or customer money the pilot does not have, or some of its assertions need a real
provider account. In the last case every other assertion is demonstrated first, and the ones that
wait are demonstrated during the pilot, with the item's own fall-back in use until then where it
states one.
Nothing that bounds the pilot's spend, the cleanup of its machine
and surviving attachments, the provider credential or crash and failover recovery may wait for
either of the first two reasons. Someone other than the record's author reviews it before the
pilot starts and after any change to its configuration. Every item, waiting ones included, still gates customer money, a customer, a second
machine and a second provider account.

## Considered options

- **Keep the gate as written.** Rejected: the items above cannot be demonstrated under it, so it
  ends in a stop, not in a pilot.
- **Name the pilot's items in this set.** Rejected: it restores a tier under another name, and the
  list would drift as the items change.
- **Name only property classes and leave the selection to the pilot's plan, with no reasons
  stated per item.** Rejected: nothing would then require the safeguards a pilot can reach to be
  demonstrated first.
- **Let an item wait only when the pilot cannot reach it.** Rejected by a decision panel's
  majority: an item that protects customers but runs on no switchable path, such as `CNF-111`
  ("Tenants are distributed across more than one provider account"), would then block a pilot that
  has one account and no customers, or push the deployment into ad hoc settings to hide it. The
  minority view, that a customers-only reason asks the reviewer to judge whom a path protects, is
  met by requiring the record to name the protected party.
- **Enforce the one machine and the cap in the implementation.** Rejected by a unanimous decision
  panel: it adds a product feature the pilot would have to build and prove first, and the
  implementation's own view can be wrong exactly when an ambiguous create leaves a machine it has
  not recorded. Its account sweep (`OPS-32`) looks for such a machine; the operator's independent
  read of the provider's record is the check that does not depend on the implementation being
  right.

## Consequences

- The pilot is not conformance. A waiting item is open, and no subset it leaves waiting is a
  launch tier.
- `PRV-49` still accepts, for catalogue orders and provider termination, a residual it calls "an
  accident that no adversary can cause: a stray address costs EUR 1.90 per month until noticed,
  with no operator cap". In the pilot it is noticed by the next read, which the
  once-per-billing-period schedule places less than two billing periods away; the operator
  releases it at once, and the spending cap counts it, with its reserve, again at every read until
  the provider's record shows it gone. A charge the provider makes after its own record shows a
  resource gone is the one this cannot bound, and it stops the pilot. The pilot ends only when every
  create and cancellation it submitted is resolved and the provider's record shows the provider
  account empty.
- `allow_orders` is startup-validated (`OVR-19`), so setting it false takes effect at the next
  start of the process; the immediate stop is the operator withholding approval, and a create
  already claimed can still send its order and counts as the one machine until its outcome is
  resolved.
- The distribution of tenants across provider accounts (`SEC-43`, `API-57`) does not apply to the
  pilot, which has one provider account and no customers, from its go-ahead until it ends or
  admits a first customer. `SEC-55` and the rescue strategies' boundary in `06-rescue-install.md`
  lean on that distribution and carry pointers to the exception. A provider that links accounts (`SEC-44`) can still carry a
  termination of the pilot's provider account to another; the operator records such a link and
  accepts that risk in writing before the pilot.
- Provider behaviour the pilot never triggers stays unobserved, and the items that depend on it
  stay open.
- The spending cap is a register row the operator records (`OVR-19`); this set does not choose its
  value.
