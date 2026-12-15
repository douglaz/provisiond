# A dedicated payer wallet can bound an LNVPS pilot

**Status:** proposed amendment (2026-12-15). Asked which milestone to do next, the owner chose
“M2 LNVPS pilot, paper (Recommended)”. The cap, use of a real provider account, funding and
individual payments, and the pilot's go-ahead require separate decisions.

## Context

A request-rate limit can slow unintended orders while leaving the total cost dependent on
when the operator notices. The existing constrained-pilot decision is in `ADR-0049`.
Pay-first ordering puts payment outside the engine. The proposed hosted LNVPS profile can
use that separation to bound gross cash outlay if the account and offer meet the assumptions
in [the hosted LNVPS notes](../../08-provider-notes.md#hosted-lnvps-pilot).

## Decision

`OVR-20` owns the wallet option, the remaining admission conditions and the admission record.
`CNF-374` exercises the record and stop procedure. With a fixed initial wallet balance and
no other service funding or post-paid liability, an erroneous create cannot draw more money
than that balance, even if a claim survives a stop or an unresolved order later appears.
Prior payments can become provider credit during cleanup. Spending that credit can buy
service outside the payer's approval. Refunding the payer wallet would allow it to spend
more than its opening balance over the pilot.

A provider can stop service at paid expiry and still retain the resource. A bounded
invoice buys one month while the paid expiry and independent absence establish different
operational facts. The state, commitment, payment and cleanup decisions therefore still
need their own evidence.

## Considered options

- **Use the provider request limit.** It limits the rate of requests and can admit further
  requests as time passes.
- **Use an application spending counter.** It depends on the system that can lose track of an
  order after dispatch, which is the failure the pilot must bound.
- **Use a fixed, separate payer on prepaid terms.** The money available to pay invoices
  remains bounded when order or recovery logic is wrong. The public service evidence
  supports the prepaid premise while leaving account-specific conditions open.

## Consequences

The admission rule supplies a paper route for the stated LNVPS profile. The public reads
did not establish the hosted offer or every assumption required to take it. Items conditional
on a configuration still belong in that configuration's admission record.

## Proposed small-cap amendment (2026-12-15)

The owner chose “A: small-cap pilot rule (Recommended)” as a paper amendment for review.
Acceptance of the rule, the cap, provider-account use, funding and individual payments, and the
pilot's go-ahead are separate decisions.

`ADR-0049` gives the rationale for a single exposure-based admission rule. `OVR-20` owns the
small-cap profile and its reasons for deferral. The admission record names the assertion when
only part of an item can wait. `CNF-374` exercises the record and its safeguards.

Test-funds accounting errors can change a valueless balance or end the machine's paid use early.
The loss is bounded because order and payment approvals and cleanup use independent evidence.

A copied provider credential can place unpaid orders and delete the machine after the deployment
stops. Authority to change settings or remove operator access could also break the funding and
cleanup premises. Keeping credential protection and proving what the credential can do are both
necessary to establish the bound.

Resuming on replaced history can give stale orders or payments fresh authority. Ending through
independent cleanup makes service continuation optional while preserving the stop on lost
standby or unverifiable safe writes. The separate-host rehearsal shows whether the operator can
end with every provider resource and payment accounted for.
