# A request that never left settles `failed`

**Status:** accepted specification amendment (2026-12-28). `PRV-5` owns the driver's statement and
`OPS-11` the classification. Amends `ADR-0035` and `ADR-0043`.

## Context

A provider can refuse connections for a few minutes. `OPS-11` read every `network` and `timeout`
failure as ambiguous, so each deletion asked for in that time entered `needs_reconciliation`, which
only evidence or an operator ends. Nothing had been sent and no machine was touched.

`ADR-0035` rejected settling such a failure `failed` as "a behaviour change beyond the question", and
`ADR-0043` kept that for calls from step 9 on. Neither rejected it on its merits. The objection on
record is that "The engine cannot see inside the driver's call". The driver can.

## Decision

- **The driver states it.** `details.never_sent: true` says that no byte of the operation's mutating
  request was sent. A driver states it only where it knows it.
- **The engine believes only the statement.** With it, a `network` or `timeout` failure on the create
  row from step 9 on, or on the last row, settles `failed` and retryable. Without it nothing changes.
- **A create is judged by its order request.** A key uploaded before it is cleaned up as after any
  other settled create. No order exists, so the reserve is released at no charge.
- **Nothing is repeated by the system.** `OPS-12` stands. A new request is a new operation, and a
  system cancellation follows its episode's rules after a failed attempt.

## Considered and rejected

- **Infer it from `details.accepted: false`.** A deletion answered `404` carries that too, and that
  request was sent.
- **Infer it from the error kind or the time spent.** A connection can die after the request reached
  the provider, and a create settled `failed` then invites a second purchase.
- **Extend it to `internal`.** That kind means a defect in this system, which is no basis for trusting
  its account of what it sent.
- **Extend it to installs and rescue.** `OPS-45`'s two markers already settle those, and a machine
  left in rescue is a separate fact.
- **Let the engine repeat the request.** That is a retry loop against a provider that is refusing
  connections, and `OPS-12`'s list is closed.

## Consequences

- A wrong statement can release the reserve of an order that landed. `CNF-322` fails a driver that
  makes the statement after any byte was sent.
- A driver that cannot tell, for example because its client library hides the connection, omits the
  field and keeps today's outcome.
- An episode whose deletion never left is `stalled` and waits for the operator's `retry`, as after any
  failed attempt.
- `Provisiond.Tables.classify` carries the rule with its guard `statedUnsent`; `CNF-31a`, `CNF-31b`,
  `CNF-322` and `CNF-323` carry the cases.
