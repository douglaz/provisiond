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
small-cap wallet profile, its required-first safeguards and reason (d). `CNF-374` exercises them.
The existing decision identifier keeps both wallet choices with the evidence that makes the
wallet bound possible. The admission record is where the operator gives the reason for each
item that waits.

An error in the pilot's test-funds accounting can change the test tenant's balance or lead to
early loss of the machine. There is no customer claim on that balance. The separately approved
invoice and fixed wallet still bound actual payments, and independent provider evidence and
cleanup still apply. Disposable data and the ability to continue after loss of authoritative
history have the same limit when the deployment stays stopped and the operator can reconcile
and release every resource without it. Where the only recovery path to complete those duties
depends on the deployment, the failure could leave a real obligation open and the relevant
recovery evidence stays required.

A copied provider credential can exercise authority at the provider after the deployment's
stop. It can delete the pilot's machine or place unpaid orders, and control of provider-account
settings or access can compromise the funding assumptions or obstruct cleanup. The wallet alone
does not contain those effects. The proposal retains provider credential protection and requires
evidence that operator access for cleanup survives withdrawal of the deployment's access.

The earlier stop on lost standby or unverifiable safe writes still applies. Resuming on replaced
history creates a separate risk of stale authority to order or pay. The proposal makes loss of
that continuation acceptable only because independent cleanup can end the pilot without a
deployment running on replacement history. The separate-host rehearsal is where the operator
can show whether those controls actually hold.
