# A dedicated server that is not ready in time was not bought

**Status:** accepted specification amendment (2027-01-01). `OPS-53` owns the rule. Amends `ADR-0035` by one
exception: the customer's wait for an order in progress now has an end that the customer chose. Relates to
`ADR-0066`.

## Context

A virtual server is ready in a minute, a dedicated one in most of an hour, and the provider states no limit
for a delivery. Until now the customer's money stayed committed for as long as an order was in progress.

A customer can have a limit of its own. The first application that buys here gives each server an introduction
that is good for a fixed time. A server that comes up later is running and billed, and the application refuses
it for ever. An older copy of that application does not know dedicated servers at all: it would buy one
with the time it allows a virtual one. It also takes a deposit before it sends the create, so refusing the
create alone comes too late for the person who paid.

## Decision

- **Each create of a dedicated server names the instant until which the customer can use it,** `ready_by`. One
  without it is refused before any money is committed and before the provider is asked.
- **Each dedicated offer states the least time it needs,** and a create that leaves less is refused the same way.
  This covers a request that is sent again late.
- **At that instant an unfinished create ends for the customer:** the whole commitment is released, nothing is
  debited and no machine is ever named. The server that comes late is cancelled at the operator's cost.
- **The operation stays open until that server is gone,** because it is the operator's exposure until then. The
  recorded reason tells the customer at once what the end will be.
- **Dedicated offers are listed only on request.**
- **The installed system starts with a right clock,** because a first-boot text may compare the time with
  such an instant.

## Considered and rejected

- **A limit that the operator sets for everybody.** It does not know how long a customer's own arrangement holds,
  and a caller that is unaware of it is not protected.
- **Only a flag that says "I know dedicated servers".** It keeps old callers out and leaves the late server
  with the customer.
- **Attaching the late server and cancelling it at once, as `OPS-36` has it.** The customer would see a machine, and
  a charge, for something it said it cannot use.
- **Settling the create at the instant and handing the late server to the account sweep.** The order would leave
  the account's limits while it can still cost money.

## Consequences

- The operator carries the cost of slow deliveries. The account's limits on servers and money bound it, and the
  offer's minimum is raised when deliveries are measured to be slower.
- The minimum starts at one hour. It is a choice and not a measurement; no real delivery is claimed.
- An existing client that asks for nothing new sees no dedicated offer and can buy none.
