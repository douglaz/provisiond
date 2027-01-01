# 00 — Overview

## Problem

Server hosting providers expose wildly different provisioning surfaces. A cloud VPS
API gives you create/rebuild/delete against a catalog of images. A dedicated-server
API gives you an ordering system, a rescue environment, and an out-of-band reset — and
expects you to bring your own operating system. Any control plane that tries to unify
these by reducing them to a common subset ends up unable to do the one thing bare metal
is for: putting an arbitrary, operator-controlled image on a machine.

The system specified here unifies the *lifecycle* — create, refresh, power,
rescue inventory, install, reverse-DNS, delete — while treating provider-specific capability as
first-class rather than as an exception. Rescue mode in particular is a workflow the
control plane orchestrates, not an opaque flag it forwards.

The supported initial deployment profile is recorded in `05-persistence.md` (`ADR-0048`).
Deployment procedures and their values are registered under `OVR-19`.

## Design goals

**OVR-1** The system MUST expose a uniform machine lifecycle across providers without
reducing provider capability to a lowest common denominator.

**OVR-2** Capability MUST be discoverable at runtime (`GET /v1/providers`). Clients
MUST NOT be required to infer support from a provider's name, and the server MUST NOT
accept an operation a provider has not declared support for. See `DOM-10`.

**OVR-3** Rescue-mode image installation MUST be a first-class orchestrated workflow:
the control plane activates rescue, pins the SSH host key, waits for the environment,
verifies the image, writes it, exits rescue, and cleans up credentials.

**OVR-4** Every write that reaches a provider MUST be asynchronous and durable. Provisioning and
reimaging take minutes and involve billable or destructive provider mutations; they
MUST NOT be tied to the lifetime of an HTTP connection. The closed set of synchronous writes is
`API-48`'s.

**OVR-5** **AMENDED.** *Uncertainty is a first-class state, not an error.* When the system
cannot determine whether a provider mutation took effect, the operation MUST enter a distinct
**resolution-pending** state (`OPS-3`) that requires evidence or human inspection to leave. **The mutation MUST NOT be retried automatically, and no timer may clear the state**; automatic
*resolution* by correlator search (`OPS-27`) is expressly permitted and required — it establishes
what happened rather than doing it again, and forbidding it would strand every automatically
resolvable operation on an operator's desk. *"Terminal" was withdrawn 2026-08-13: the state settles to
`succeeded` or `failed` on resolution, and calling it terminal forbade the very transitions
`OPS-27` and `OPS-31` mandate. What was load-bearing about the word survives intact — nothing
automatic and nothing caller-driven moves it.*
This is the single most important requirement in this document. See `03-operation-lifecycle.md`.

**OVR-6** Destructive and billable actions MUST require an explicit per-request
acknowledgement in the request body, independent of authentication and idempotency.

**OVR-7** Provider credentials MUST NOT appear in configuration files. Configuration
names the environment variable; the process reads the secret from the environment.

## System context

```
                    +---------------------------+       +--------------------+
   API client ----->|  HTTP API                 |------>|  Ledger            |
                    |  authn / tenancy /        |       |  entries +         |
                    |  idempotency / validation |       |  commitments +     |
                    +-------------+-------------+       |  the meter + rate  |
                                  |                     +----------+---------+
                                  v                                ^
                    +---------------------------+                  |
                    |  Durable operation log    |                  |
                    |  queue, one engine,       |                  |
                    |  supervised (OPS-47)      |                  |
                    +-------------+-------------+                  |
                                  |                                |
                        restart-safe workers ---------------------->
                                  |     OPS-27's terminal write
                                  |     goes through the ledger
                                  |
             +--------------------+--------------------+
             |                    |                    |
             v                    v                    v
      Provider driver A    Provider driver B    Provider driver C
       (cloud VPS)          (dedicated)          (cloud VPS)
             |                    |                    |
             +--------------------+--------------------+
                                  |
                                  v
                    +---------------------------+
                    |  Generic rescue engine    |
                    |  SSH + host-key pinning   |
                    |  rootfs / raw-disk writer |
                    +---------------------------+
```

### What happens when an agent buys a machine

```mermaid
sequenceDiagram
    autonumber
    participant C as Caller (an agent)
    participant A as api
    participant DB as Store
    participant E as engine
    participant P as Provider

    C->>A: POST /v1/machines
    A->>A: authenticate, then validate<br/>API-7 — in that order, DEF-4
    A->>A: reject a pending tenant, API-35<br/>reject a suspended one at 5b
    A->>DB: fingerprint + idempotency, WIR-3
    Note over A,DB: Same key, same body -> the stored result.<br/>Same key, different body -> 409.
    A->>DB: available >= required_commitment?<br/>LDG-9, the ONLY authorization a create gets
    Note over A,DB: Serialized per tenant, LDG-35.<br/>Without it two creates spend one balance<br/>and neither errors.
    A->>DB: open the commitment AND enqueue<br/>in ONE transaction, LDG-11
    A-->>C: 202 + operation view + poll_after_ms
    Note over C: Every write is 202. The record IS the<br/>completion guarantee, so no webhook<br/>and nothing to miss.

    E->>DB: claim atomically, OPS-5
    E->>E: re-validate, OPS-23
    E->>DB: write provider_account BEFORE<br/>any driver call, OPS-35
    E->>P: List offers read, sale re-test,<br/>price re-check, OPS-43
    E->>DB: write correlator before the order,<br/>API-63, PRV-26
    E->>P: create
    alt reply arrives
        P-->>E: machine
        E->>DB: machine row + setup-fee debit +<br/>terminal write, one transaction, OPS-27
        Note over E,DB: The debit is engine's write through ledger.<br/>Both api and engine depend on that module;<br/>neither depends on the other for money, OVR-9.
    else reply is lost
        Note over E,P: This is the case the whole design exists for.
        E->>DB: needs_reconciliation.<br/>No retry, no timer, no caller action.
    end
```

**Step 6 is the one that decides the architecture.** Authorizing the purchase and opening the
commitment must be a single transaction, and `ADR-0001` chose one deployable because two stores
cannot give you one.

The four layers map to the modules below, with strictly one-way dependencies:

| Module | Responsibility | Depends on |
|---|---|---|
| `core` | Domain model, capability declarations, error taxonomy, provider interface | nothing |
| `providers` | Per-provider HTTP adapters implementing the provider interface | `core` |
| `rescue` | SSH orchestration and image installers, generic across providers | `core` |
| `store` | Migrations — applied through the deployable's `migrate` entry point, run before a release's components start (`STO-13`) — the schema, the connection pool, the transaction handle, and every primitive `05-persistence.md` says the store MUST provide (`STO-1`, `STO-51`, `LDG-35`'s advisory-lock helper). Holds no credential | `core` |
| `ledger` | **The money**: ledger entries, commitments, the meter, rate derivation, solvency, and `LDG-35`'s per-tenant serialization primitive. Holds no provider credential and no payment-rail credential | `core`, `store` |
| `engine` | **The credential-holding lifecycle side**: workers, driver invocation, the durable queue's execution, the exhaustion and account sweeps, and the only code that may reach a provider credential | `core`, `store`, `providers`, `rescue`, `ledger` |
| `api` | **The customer-facing side**: HTTP surface, authentication, tenancy, enrolment, the funding rails and their settlement watcher, abuse | `core`, `store`, `ledger`, `engine` — and `engine` **only through a narrow trait that does not expose a credential** |

**AMENDED 2026-08-31 — `server` is split, because the boundary that matters had no home.**
`ADR-0001` accepted one deployable on the promise that code structure keeps the public surface away
from provider credentials, and calls `OVR-10a` "the only structural defence left". `CNF-71`–`CNF-73`
then test a "customer-facing layer" and a "lifecycle layer" — **neither of which was a module.** Both
lived inside `server`, so `CNF-71`'s compile-fail test had no edge to fail across and `CNF-72`'s
tripwire had no visibility change to watch. A boundary absent from the dependency graph is a comment.

**AMENDED 2026-09-02 — `ledger` is separated out, because that split left the money with no legal
home.** Putting billing in `api` while `OVR-9` forbids `engine → api` made `OPS-27`'s terminal
transaction unbuildable: it requires a **worker** — which lives in `engine` — to commit the machine
row, the setup-fee debit and the commitment decrement together, and no edge existed for it. The
diagram above draws exactly that write, eighteen lines before a table that forbade it. Three readings
were available and all three were wrong: give `engine` an edge to `api` (forbidden, and it inverts
the credential boundary), split the transaction (forbidden by `OPS-27`, and a partial commit is
unrepairable), or move the workers into `api` (which deletes the boundary `ADR-0001` was decided on).

**The fix is a module both sides may depend on.** The money is not the customer-facing *surface* and
it is not the credential-holding *lifecycle*; it is the thing they share, and `ADR-0001` chose one
deployable precisely so that one transaction could span them. `engine → ledger` and `api → ledger`
are both legal, `engine → api` stays forbidden, and `ledger` depends on `core` alone — so the money
code cannot reach a provider credential, a driver, or an HTTP handler. *The credential boundary is
unchanged: it was never between the surface and the ledger, it was between everything and
`providers`/`rescue`.*

**OVR-8** The rescue engine MUST be generic. It receives a provider driver through the
provider interface and MUST NOT contain provider-specific branches. Provider-specific
rescue activation belongs in the driver (`PRV-8`).

**OVR-9** The dependency direction above MUST hold. In particular `core` MUST NOT
depend on an HTTP client, a database, or a web framework.

**`api` MUST NOT depend on `providers` or `rescue` at all, and MUST reach `engine` only through a
trait whose signatures mention no credential type.** `engine` MUST NOT depend on `api`. That single
edge, and its narrowness, is what `OVR-10a` requires and what `CNF-71`–`CNF-74` prove; the
credential-owning type is private to `engine` and reachable through nothing else.

**`store` is the only module that opens a transaction** (2026-09-08); `ledger` and `engine`
write-side functions take one as a parameter. The narrow trait between `api` and `engine` may
mention the transaction type and still no credential type.

**The partition of responsibilities across modules is the current assignment and may change as the
implementation discovers better seams. Two things are not tentative: the credential edge
(`OVR-10a`), and that exactly one module hands out the transaction.**

**`ledger` MUST NOT depend on `providers`, `rescue`, `engine` or `api`** (2026-09-02). Both `api`
and `engine` depend on it, which is what gives `OPS-27`'s money-bearing terminal transaction a legal
home and `LDG-11`'s commit-and-enqueue another. The direction buys one real property: **a module
that cannot name a driver cannot make a provider call from inside `LDG-35`'s serialization** — which
is one clause of `LDG-69` obtained structurally rather than by discipline. *The rest of `LDG-69` is
not obtained this way and MUST NOT be claimed to be: it binds a **worker**, which lives in `engine`,
and `OPS-41`'s funding re-check now genuinely nests the primitive inside a running operation's hold
on its machine (`OPS-8`) from there.
`CNF-217` asserts the whole boundary at runtime because only part of it is a compile-time fact.*

**`ledger` MUST NOT enqueue
an operation** — the queue's record and its enqueue primitive belong to `engine` and are reached
through the same narrow trait `api` uses — so a component that must both read a balance and enqueue
work belongs in **`api` or `engine`**, both of which can do each, and `OVR-17` says which for each
component. *`api` doing exactly that is the ordinary create path: `LDG-11` opens the commitment and
enqueues the operation in one transaction, which is step 6 of the diagram above and the reason
`ADR-0001` chose one deployable.*

## Deployment assumptions

**OVR-10** **SETTLED by `ADR-0001`: one deployable, with a module boundary inside it.**
Customer-facing concerns — enrolment, billing, abuse — are separated from the credential-holding
lifecycle engine by code structure, not by a network hop.

*The separate-service alternative and its comparison table are withdrawn. `ADR-0001` chose against
it and records why; keeping both forms live meant every later requirement had to be written twice
and a family of requirements accumulated around a deployment shape this product does not have
(swept 2026-08-31; see the README's withdrawn-identifier index).* **`OVR-10a` is therefore the only structural credential defence**, which is what
makes it load-bearing rather than belt-and-braces.

**OVR-10a** A deployment choosing the single-component form MUST NOT leave provider credentials
ambient in the process. They MUST be reachable only through `engine`'s narrow trait (`OVR-9`), so
a defect in the public surface cannot read them by accident. The boundary MUST be enforced by
the code's structure — module privacy, a narrow trait, a dedicated type owning the secret — and
not merely documented. This is the compensating control for the blast radius named above;
without it the single-component form has no defence at all.

**OVR-10b** **AMENDED 2026-09-02 — "a payment" meant two things and one of them is the ledger.**
The customer-facing side MUST NOT see a provider credential, and the lifecycle side MUST NOT see a
customer credential or **payment-rail material**: the Lightning and on-chain credentials, the
destinations derived from them, and the settlement stream they produce (`STO-30`–`STO-32`,
`SEC-48`). Shared storage is permitted; shared secrets are not.

*The withdrawn word was "a payment", unqualified, and read literally it forbade `OPS-27` — which
requires a **worker** to commit a setup-fee debit and a commitment decrement in the transaction that
records the machine. A ledger entry is not payment material: it identifies no counterparty
(`LDG-21`), carries no bearer secret, and is the authorization record `ADR-0002` makes the whole
system out of. What must stay away from the credential-holding side is the material that can
**receive or move money** — which is precisely `SEC-48`'s boundary, stated here in dependency terms:
`engine` reaches the money through `ledger`, and `ledger` holds no rail credential either.*

*Amended 2026-12-13 (`ADR-0050`): a provider's invoice for a pay-first order is not rail material
in this sense. It is derived from none of the deployment's credentials and cannot receive money for
it, so `engine` may record it; nothing in the deployment may pay it (`PRV-51`).*

**OVR-10c** **Provider credentials MUST be read from the environment exactly once, at startup, by
the credential-owning module — and then removed from the process environment.** `OVR-7` puts
secrets in the environment to keep them out of configuration files, but an environment variable
is ambient: any code in the process can read it forever, which reduces `OVR-10a`'s carefully
typed boundary to decoration (`F13`). Scrubbing after the single read makes the boundary
structural — after initialization, the only copy lives inside the owning type, and a defect in
the public surface that dumps the environment discloses nothing. The scrub MUST be verified, not
assumed (`CNF-173`), because some runtimes cache the environment at startup and "removed" can
mean "removed from a copy".

**OVR-14** **v1 ships three drivers: Hetzner Cloud, Hetzner Robot and DigitalOcean** (`ADR-0010`)
— both machine shapes across two unrelated companies. **This is a scope statement, not a licence
to specialise.** Nothing in `01`–`07` may make a provider's behaviour *normative* — a requirement
MAY cite a verified provider fact as evidence for a general rule (`PRV-30`, `PRV-32`), which is
what keeps a rule falsifiable rather than asserted — and `PRV-13c` continues to forbid
encoding any provider's commercial terms as constants; the launch set exists so that the
provider-neutral contract is *tested* against difference, not so that it can quietly acquire a
default.

**OVR-15** The three drivers MUST NOT share provider-specific behaviour through `core`. Two of
them face one company's API house style, and the risk this requirement addresses is specific: an
assumption true of both Hetzner products migrating into shared code where it reads as a general
rule. **DigitalOcean's role in the launch set is to make that migration fail visibly** — a
capability, an error shape or a cancellation semantic that only makes sense at Hetzner MUST break
against it rather than being absorbed.

**OVR-16** The **capability matrix MUST be exercised, not asserted.** Three drivers with different
capability sets is the first configuration in which `OVR-2`'s runtime discovery does real work, so
a deployment MUST verify that a caller reading `GET /v1/providers` can distinguish what each
provider can actually do. *(`F10`'s capabilities-without-operations were withdrawn by `DOM-22`,
not merely tested — there are none left to verify.)*

**OVR-17** **Every component that runs without a caller MUST be assigned to a module, and here is
the assignment.** The table above allocates the request path; the periodic and background work was
allocated nowhere, and none of it had a stated home. **Most of the components below write money,
touch a provider, or both** — and the rest still need an assignment, because a component with no
module has no dependency rule, which means it has no credential boundary either. That is the reason
the requirement exists, and it does not depend on what any particular component does. Store access
is assigned like any component: through `store`, which is the only module that opens a transaction
(`OVR-9`).

*This said "every one of the components below writes money, touches a provider, or both" until
2026-09-03, and it was already false when written: `API-34`'s time-to-live sweep is "tenancy records,
no provider and no rail", `STO-14`'s retention job deletes request records, and the solvency check
"Reads balances and held satoshis". The retention row added the same day was one more. **A universal claim used as a
rationale is worth less than the argument underneath it**, which was in the next sentence all along.
The first correction of this note counted the counterexamples and undercounted them — the third time
in one day that a number written into prose in this set turned out wrong, which is why there is no
count in it now.*

| Component | Module | Why there |
|---|---|---|
| The meter (`LDG-37`, `LDG-38`, `LDG-72`) | `ledger` | Posts debits and decrements commitments, and enqueues nothing. **Where `LDG-37`'s stated source of truth is a provider usage API rather than the machine record, the driver call belongs to `engine`** and hands the meter the figures — the same shape as the sweep below |
| Rate derivation and re-derivation (`LDG-58`–`LDG-61`, `PRV-13e`, `LDG-33`) | `ledger` | A pure balance event mints no operation (`OPS-39`), and the source set is fixed at deployment (`LDG-61`) |
| Provider billing recording and derivation (*added 2026-10-04, `pv-gip.39`*) (`API-66`, `API-67`, `LDG-75`) | `ledger`, reached through `api` | Local accounting rows and a read; no provider call or payment execution |
| The solvency check (`LDG-17`, `LDG-20`) | `ledger` | Reads balances and held satoshis. **The two rail balances it needs are pushed in by `api`'s funding side** (`SEC-48`'s scoped read); `ledger` MUST NOT call `api` to fetch them, which `OVR-9` forbids and which would make the money module depend on the surface |
| The exhaustion sweep (`LDG-13`, `LDG-14`) | `engine` | It reads the machine's `runway_until` (`05-persistence.md`), and through `ledger` its commitment and whether its currency has a rate (`LDG-16`), then **enqueues** a cancellation, which is `engine`'s primitive (`OVR-9`) |
| `LDG-64`'s outage-bound canceller | `engine` | Same shape: a balance-adjacent condition — `LDG-64`'s computed deadline, read through `ledger` — whose effect is an enqueued provider mutation with `system_reason: rate_outage_bound` (`OPS-39`) |
| OPS-27's resolution sweep, including PRV-29's non-create evidence dispatch | engine | Provider evidence reads need the provider credential; resolution writes go through store and money effects through ledger |
| `OPS-32`'s account sweep | `engine` | Lists resources at a provider, so it needs a provider credential |
| Offer-listing refresh (`OPS-51`) | `engine`, running in the engine process | See `OPS-50`. |
| The installation pass (`OPS-52`) | `engine`, running in the engine process | It needs the provider credential and a rescue session. See `OPS-50`. |
| `OPS-15`'s startup pass and the worker pool | `engine` | Already implied by the table; stated so the list is complete |
| The settlement watcher (`STO-30`–`STO-32`, `LDG-47`, `LDG-57`) | `api` | It holds the payment-rail material `OVR-10b` keeps away from the lifecycle side, and posts its credits through `ledger` |
| `API-34`'s time-to-live sweep | `api` | Tenancy records, no provider and no rail |
| `STO-14`'s retention job | `api` | It deletes settled operations, which is a **request** record, and never an episode (`STO-52`): an attempt's row aging out leaves the episode it belonged to open, which is the point of the episode being a row of its own (`ADR-0017`) |
| `STO-42`/`STO-43`'s abuse and address retention | `api` | Tenancy-adjacent records, no provider and no rail. **It is not the row above**: `STO-43` says `STO-14` "reaches **settled operations** and nothing else", so closed cases, statement bodies and `machine_addresses` run on ages of their own. Added 2026-09-03 |

**Three of these placements are the ones a builder gets wrong**, so the reasoning is recorded rather
than left to be re-derived. The exhaustion sweep looks like money and is not: it is a machine
mutation triggered by a balance, and `LDG-13` calls cancellation "the only effective remedy", so it
belongs where mutations are enqueued and executed. The settlement watcher looks like the ledger and
is not: it terminates a Lightning subscription and a chain scan, which is rail material, and putting
it in `ledger` would drag a spending-adjacent credential into the module `engine` depends on. And
the retention job looks like a store-maintenance chore that could live anywhere: it deletes rows the
queue depends on, and the one table it must **not** reach is on the machine.

*The list is closed as of 2026-09-03 and MUST be extended when a component is added, which is the
obligation this requirement really carries — an unassigned background job is an unassigned
credential boundary.*

**A module is not a process, and the three `ledger` rows run in the engine process** (added
2026-09-12, decided at `F51`'s landing and recorded there). The table assigns a module, which fixes the dependency rule and the credential
boundary; it did not say which process hosts a periodic component, and `STO-55` sizes the engine's
pool by counting them. The meter, re-derivation and the solvency check run in the one engine
process: each writes on a schedule, and `api` replicas each running them would contend on
`LDG-35`'s primitive for the same subject. The engine calls them through `ledger`'s interface,
which is the dependency direction `OVR-9` already allows.

For the startup-generation check on each engine writer, the `ledger` components included, see
`OPS-50`.

*It was extended once already, the day after it was closed, and by exactly the omission it warns
about: `STO-42` and `STO-43` require a purge of closed cases, statement bodies and address history on
stated ages of their own, and the table carried only `STO-14`'s operation retention. `STO-43` had
even written down why the two are not one job — a citation to `STO-14` "is not a clock" — and this
list still read as though it were. **The obligation is not merely to add a row when a component is
invented; it is to add one when a requirement elsewhere mandates periodic work**, which is the form
this miss actually took. The `machine_addresses` half is the one with a customer-visible
consequence: purging it shortens the horizon `SEC-54` can answer an abuse notice over, so an
unassigned job here silently narrows a control two conformance items depend on.*

**OVR-18** The engine's liveness MUST be alarmed. While the engine is down no exposure-reducing
mechanism runs (`LDG-14`, `OPS-32`, `SEC-45`'s fan-out), and the restart window is the accepted
outage (`ADR-0016`); the supervisor's restart guarantee and the alarm threshold are deployment
parameters (`OVR-19`). **Two more conditions are alarmed on the same model** (added 2026-09-12,
`ADR-0023`): the recovery point exceeding its threshold, and the designated standby being
unavailable (`STO-7`). **Two exits are alarmed on the same model** (added 2026-10-24,
`ADR-0047`): an engine's superseded exit (`OPS-50`), and its startup exit on the generation
advance's timeout (`OPS-15`). `OPS-50` says "the engine MUST log loudly that it was superseded and exit non-zero at once"; `OPS-15` says "On that timeout or any store error, including a lost reply on its commit, the engine MUST log loudly and exit non-zero having claimed nothing". *Amended 2026-10-23 (`pv-s4m`; panel r63,
`docs/research/panels-2026-10/r63/`; owner decisions Q1 “I think we should just suppose
synchronous replication”; S1 “Three servers (Recommended)”; `ADR-0045`): alarmed either named
standby being unavailable.*

Sustained database unavailability and connection exhaustion MUST be alarmed (`STO-55`).
*Amended 2026-10-28 (`pv-oehp`; `ADR-0045`; `STO-55`).*

**OVR-11** The host running the service MUST have an SSH client, an SSH key generator,
and — if any configured provider uses password-based rescue — a non-interactive
password helper for SSH.

**OVR-12** The operation store and the rescue recovery directory MUST be on encrypted
storage. Both contain material that grants access to customer machines: signed image
URLs in the former, recovery private keys in the latter.

**OVR-20** **One constrained pilot MAY touch a real provider account before every conformance item
is demonstrated** (added 2026-12-12, `ADR-0049`). `10-conformance-checklist.md` is otherwise what
an implementation must demonstrate before it touches a real provider account. The pilot is bounded
by what it can lose, not by a count of items. It starts only on the operator's recorded go-ahead,
given after its gate below is met and its admission record reviewed, and it is permitted only while
all five of these conditions hold:

1. **One dedicated provider account.** The pilot uses one provider account at one provider, which
   holds no machine, address or other billable resource the pilot did not create and which no
   other deployment uses. Where the provider may link it to another account (`SEC-44`) that holds
   resources the operator relies on, the operator records that link and accepts in writing that a
   termination of the pilot's provider account may reach them.
2. **One machine.** At most one create is submitted or outstanding, and at most one machine exists
   in that provider account at any time, counting a create whose outcome is not yet resolved and a
   machine whose cancellation the provider has not yet confirmed effective. An order request in the
   provider's test mode counts as a create here and under condition 3 until the provider's record
   shows it bought nothing. In this requirement an outcome is resolved only by the provider's
   record showing that order delivered, cancelled or refused, or by a read under condition 5, made
   once the provider's records would show any pending order, machine or billable attachment the
   request could have produced and after the process that claimed or sent it has stopped, that
   finds neither the order pending nor any machine or attachment from it; an
   operator's abandonment (`OPS-31`) resolves the attempt locally but frees neither the slot nor
   the pilot's end.
3. **A spending cap the operator states** before the first paid create (`DOM-16`), in the provider
   account's billing currency (`OVR-19`). Every paid create, and every order request in the
   provider's test mode, needs the operator's explicit approval of that order, given only when the
   pilot's worst case, plus a reserve of one further provider billing period for every resource
   that is or could be open, stays within the cap. The worst case is
   the spend already incurred, billed or not, plus, for every billable resource that is or could
   be open — each machine, each create whose outcome is not yet resolved, the new order, and each
   address or other attachment that could survive its machine — its setup fee and its charges
   through the later of two dates: `PRV-31`'s declared worst-case cancellation bound, counting the
   provider's delay between a permitted cancellation and an effective one (`PRV-13`); and the end
   of the provider billing period that follows the next read due under condition 5. Charges are
   rounded up to whole provider billing units. A new order is priced at the highest price
   `OPS-43`'s claim re-check would still dispatch — what the create's reserve covers — not at the
   price listed when it was approved. The worst case sets each resource's latest cancellation
   date: the operator cancels each machine and attachment early enough that its cancellation is
   effective no later than the last date its approval's worst case counted. At every read under
   condition 5 the operator recomputes the worst case, counting each resource still open — an
   unresolved order, a machine billing past its effective date, an attachment not yet released —
   again from that read; when the recomputed worst case plus the reserve would exceed the cap, the
   operator cancels or releases everything open at once through the provider, and approves nothing
   until the provider's record shows it gone. A cancellation that is not effective by its counted
   date breaks this condition, and the operator then cancels or releases the resource through the
   provider. A charge the provider makes after its own record shows the resource gone is outside
   what the operator can bound; it breaks condition 5 and stops the pilot.
4. **No customer money.** The API is reachable only from the operator's own hosts, so no customer
   can enrol; the one tenant is the operator's own; and every rail is configured on a test network
   or a test fixture whose units carry no value, so no destination it issues can receive funds of
   value.
5. **Independent evidence, and every resource released.** The operator reads the provider's own
   record of the provider account — its console, order listing or invoice, not the
   implementation's view of it — and records every order, machine and billable attachment it
   holds: before each approval; after each paid create, once the provider's listing can show it;
   once each cancellation is effective; and at least once in every provider billing period while
   the provider account holds anything. A billable resource that the implementation does not
   account for, or that survives its machine, the operator cancels or releases through the
   provider at once; it breaks this condition until the provider's record shows it gone. The
   pilot ends only when every create and cancellation it submitted has a resolved outcome and a
   read made once the provider's records would show any pending order, machine or billable
   attachment those requests could have produced finds the provider account holding no pending
   order, no machine and no billable attachment.

When any condition stops holding, the operator approves no further paid create or test-mode order
request and restarts the
process with the provider account's `allow_orders` false (`OVR-19`), so a create still queued and
unclaimed is refused at its claim (`OPS-43`); the pilot resumes only after the condition holds
again and is recorded. A create already claimed is not stopped by either step and can still send
its order, before or after the restart; it counts under conditions 2 and 3 until its outcome is
resolved, and the pilot does not resume while it is unresolved.

**LNVPS pilot with a dedicated payer wallet** (proposed 2026-12-15, `ADR-0052`). One dedicated
hosted LNVPS provider account MAY use this option for condition 3. Its pay-first channel
is limited to standard one-month, BTC-priced VPS offers with zero setup fee, no billable extras,
and confirmed traffic and cancellation terms, with the offer extension in the small-cap
profile below. Renewal, upgrades and credit-funded orders are outside this option.

- **Fixed funding.** Before starting, the operator MUST state a BTC cap and fund a dedicated
  Lightning payer wallet outside the deployment at most once and at most up to the cap. The
  deployment MUST have no access to that wallet's credentials. The wallet MUST have no pending
  inbound funding, replenishment, borrowing, shared funds or automatic payment. Keep
  external refunds outside that wallet.
  `PRV-51` says the payer "pays only on an external authorization naming that operation and
  hash." The payer MUST check the invoice against the independent provider record and the
  approved price, and limit its total outgoing amount including routing fees to the wallet's
  funds. A pending outgoing payment counts as committed until the payer establishes its result.
- **One funding path.** The dedicated wallet MUST be the provider account's sole funding path.
  The account MUST start with zero credit and have no saved payment method or liability outside
  prepayment throughout the pilot. Keep renewal and credit application disabled. Returned provider
  credit may remain on record only if it came from this pilot's payments and cannot fund service.
- **Approval and worst case.** The independent total limit replaces condition 3's continuing
  charge projection and extra billing-period reserve for this profile. A single order's worst
  case is one month's all-in provider price, including any applicable taxes and processing
  fee, plus the maximum Lightning routing fee authorized for that invoice. `PRV-51` says
  "the driver MUST declare `recurring_period: month` and `billing_unit.seconds: 2678400`, the
  31-day upper bound." Use the highest all-in price the claim-time terms can authorize and
  refuse any larger invoice. For each approval, count prior gross spend once and reserve for
  unresolved payments and the proposed order without overlap. Their sum MUST fit within the
  cap and each new payment MUST fit in the wallet's remaining funds. The operator MUST approve
  the order before dispatch and the matching invoice separately before payment. No projected
  refund, credit return or customer debit reduces gross spend.
- **Provider evidence and stop.** Before pilot authorization, the operator MUST resolve
  the named assumptions in [the hosted LNVPS notes](08-provider-notes.md#hosted-lnvps-pilot)
  with dated evidence for the offer and account. The operator's preliminary reads to establish
  those facts require separate authorization and precede deployment admission. During the
  pilot, use condition 5's reads to reconcile orders, invoices, provider credit, and resources
  with the payer's record. While any remain open, read at least once each UTC month and at
  intervals of no more than 31 days.
- **Loss of admission.** Unexpected credit use, funding or liability outside the verified terms
  breaks admission. Whenever any admission condition fails, the operator MUST suspend every
  unsubmitted payer authorization as well as apply the restart rule above. Retain in-flight and
  uncertain payments until reconciled. The pilot MUST NOT resume or end with any such payment
  unresolved. A suspended authorization requires fresh approval before use.

The wallet bounds gross provider payments and routing fees even if provisiond orders
incorrectly. Conditions 1, 2, 4 and 5 and the gate below still apply.

**Small-cap wallet profile** (proposed 2026-12-15, `ADR-0052`). The operator MAY select this
profile for the dedicated hosted LNVPS wallet option, with one small VPS, no attached volume,
no customers or customer money, and only disposable guest data and valueless tenant funding.
Once a machine is allocated, the operator
MUST approve no further create, including after that machine is gone. The fixed BTC cap MUST
be no more than twice the first intended order's all-in worst case, including its authorized
routing fee. Demonstrate these safeguards before the first deployment call.

- **Wallet bound and payer isolation.** Demonstrate the wallet option above, including the dated
  hosted evidence, exclusive funding, isolation of wallet credentials and separate invoice
  approval. For a BTC-priced offer, demonstrate the conversion for pricing, actual provider
  cost and recovery (`CNF-375`, `pv-7zgx`). `LDG-4` says "The conversion to satoshis is
  `1/1000` with zero conversion haircut and the ordinary `LDG-28` rounding."
- **Opt-in hosted offer and EUR basis** (amended 2026-12-17, `ADR-0053`). To use this
  extension, the operator MUST explicitly enable `internal_pilot` for the dedicated provider
  account and approve a specific standard or custom monthly BTC- or EUR-priced VPS offer
  with the wallet option's other terms. The deployment MUST enforce a configured
  positive whole-satoshi `max_invoice_sats` per invoice in this opt-in, in addition to the
  dedicated wallet's aggregate cap. See `PRV-51` step 3 for the invoice check and `OVR-21`
  for the UTC day and month ceilings on those invoices.
  Only in this operator-only profile, an EUR offer MAY use one provider-observed exchange
  rate (`lnvps_exchange_rate`) for its conversion. Record the source and freshness bound in
  the admission record. For converted quotes and acceptance, require a positive, fresh
  observation. Retain the accepted exact cents-to-satoshis rational with its observation time.
  Use that accepted rate for the create's claim re-check, including across restart.
  See `PRV-51` for the invoice ceiling and `LDG-39` for settlement and deficiency accounting.
  Missing approved evidence or loss of the profile bars an EUR pilot order or new
  payer approval. Disabling `internal_pilot` suspends as loss of admission does (clarified
  2026-12-17, `pv-siil`). The operator MUST immediately suspend every already-approved,
  unsubmitted payer authorization. A payment not yet submitted MUST NOT be submitted while
  `internal_pilot` is off. An invoice decided while `internal_pilot` is off MUST be recorded
  as refused (clarified 2026-12-18, `ADR-0054`). The loss-of-admission rule above governs
  in-flight payments and fresh approval. A pilot observation never enters the customer rate
  window. For customer
  EUR sales, `LDG-58` says "The rate MUST be the median of at least three independent sources."
  It also says "Each accepting pass MUST stamp its computed window rate (or null for a thin
  window) on its `STO-49` row."
- **Stop lever.** Use the exact pilot configuration against a provider fixture. `DOM-16` requires
  that "the descriptor (`PRV-44`) of an account whose flag is false does not declare that capability".
  After restart with `allow_orders` false, demonstrate `CNF-55`'s "refuses it at `OPS-43`'s step 3"
  and `CNF-374`'s separate case for a create already claimed.
- **Cleanup.** Rehearse condition 5's independent inventory and release for the machine and
  surviving billable attachments. `PRV-49` requires "complete automatic discovery and cleanup
  for that path" where a sold path can leave a billable attachment (`CNF-354`).
- **Provider credential protection.** Keep the controls that protect the provider credential.
  Its authority can reach the provider even when the deployment has stopped. Establish that
  misuse of that authority cannot bypass exclusive prepayment or prevent the operator from
  withdrawing deployment access, reading the provider's records and releasing resources.
  Obtain written evidence of provider-account linkage and
  apply condition 1's written acceptance where it applies. Any control needed to prevent a
  loss at a linked provider account stays required.
- **Safe stop and recovery.** Rehearse recovery and cancellation on separate hosts. On loss of the
  designated standby or unverifiable safe writes, stop new admission, suspend unsubmitted
  payments and stop every process that could still mutate the provider. Keep synchronous writes,
  fencing and ordinary restart safety (`CNF-56`, `CNF-294`, `CNF-296`). Keep independent order,
  invoice, payment and cleanup evidence outside the deployment. Restart with `allow_orders`
  false only once safe writes are verified on intact authoritative history with a verified
  standby. Reconcile outstanding work and payments from independent evidence before resuming.
  If continuation needs promotion or replacement of authoritative history, bar both old and
  replacement processes from provider mutations and end through independent reconciliation
  and cleanup.
- **Admission record and review.** Demonstrate `CNF-374` last, with the record and independent
  reviewer below.

The distribution of tenants across provider accounts (`SEC-43`, `API-57`), whose purpose is "so
that an account-level termination takes a fraction of the customer base rather than all of it",
has no customer base to protect in the pilot. It does not apply from the pilot's go-ahead until the
pilot ends or its first customer, whichever comes first.

**The pilot's gate.** Before the deployment's first call to the real provider account, every
applicable item in `10-conformance-checklist.md` except `CNF-374` is demonstrated or accounted for
under the reasons below. Then demonstrate `CNF-374`. Assertions specific to an absent provider
or channel are outside the configuration once the record proves the absence. General assertions
and those about configured providers and channels remain applicable.

For the small-cap profile, an applicable item may have named assertions waiting under (a), (b),
or (d). Give one reason for each omission, demonstrate the remaining assertions before the first
call unless they qualify under (c), and keep the item open until all its assertions are demonstrated.
For other pilots, (a) and (b) apply to whole items. In the list below, evaluate those reasons
against only the named assertions when used for part of an item.

- **(a) unreachable:** no path the item exercises is reachable in the pilot, and the record names
  what makes it so — a driver, rail or offer the deployment does not configure, or an operation
  the configured driver does not declare;
- **(b) customers only:** the item protects only customers, customer money or other tenants, the
  pilot has none, and the record says which of them the item protects;
- **(c) real account:** some assertions of the item cannot be demonstrated without a real provider
  account — a real order, the live provider API, or a provider invoice. Every other assertion of
  the item is demonstrated before the first call, and the record names each assertion that waits
  and why no simulator or fixture can reach it. Those assertions are demonstrated during the
  pilot, each real order under its own approval under condition 3, and the item stays open until
  they are. Until then the pilot uses the item's own
  fall-back where the item states one, such as `CNF-180`'s "Failing that, the driver declares no
  correlator". `CNF-182`'s live test-mode assertion, if it waits, is demonstrated before the first
  paid create;
- **(d) bounded loss, small-cap wallet profile only.** An assertion may wait if it protects only
  valueless tenant funds, disposable data, or continued operation on replaced history after a
  safe stop. Record the property, its worst loss and the demonstrated controls that contain it.
  A wrong test balance or lost history MUST NOT confer authority to order or pay. Loss of
  authoritative history uses the independent end procedure above.

Outside the small-cap profile, no item that bounds provider spend, machine or attachment cleanup,
provider credential protection or crash, restart or failover recovery waits under (a) or (b).
For the small-cap profile, demonstrate the safeguards above and every assertion they depend on
before the first call, including the fault cases. A deferral MUST NOT leave liability outside
prepayment or a resource the operator cannot identify and release. Reason (c) remains available
for other assertions that genuinely need the live provider.

**Admission record.** The record MUST identify the configuration and dedicated provider
account, each waiting item or assertion and its reason, the cap and its evidence, and the first intended
order's worst case. It MUST name the provider records to read, their schedule, the operator's
stop procedure and the evidence of its rehearsal. The LNVPS record also carries the wallet
funding and fee envelope, the dated evidence resolving the hosted assumptions, and how the
operator will verify the invoice and reconcile it with the payer's record. If selecting the
small-cap wallet profile, it also records the offer and cap calculation, the required-first
evidence and the basis for each item waiting under (d). With `internal_pilot`, record the
opt-in, `max_invoice_sats`, the two ceilings of `OVR-21` and the approved conversion basis for
the selected offer.
For each approved order the operator appends its worst case with the evidence at approval.
Someone other than the author MUST record their review before the pilot starts and again before it resumes
after any change to its configuration.

**What the pilot does not change.** A waiting item is not demonstrated, the pilot is not
conformance, and no set of items it leaves waiting is a launch tier (`F50`). Every item, waiting
ones included, is demonstrated before the deployment accepts customer money, admits a customer,
has a second machine in any provider account, or uses a second provider account.

**OVR-21** **The opt-in's payable invoices have a UTC day ceiling and a UTC month ceiling, per
provider account** (added 2026-12-18, `ADR-0054`). For every provider account with
`internal_pilot` enabled, the deployment MUST state a positive whole-satoshi
`max_daily_invoice_sats` and a positive whole-satoshi `max_monthly_invoice_sats` (`OVR-19`) and
MUST enforce both on every payable decision for that provider account (`PRV-51` step 3). They
are in addition to `max_invoice_sats` and the dedicated wallet's aggregate cap (`OVR-20`) and
replace neither.

- **What is counted.** A window's counted spend is the sum, in exact millisatoshis, of the
  decoded amounts of the invoices recorded payable for that provider account whose decision
  instant lies in the window. The decision instant is the UTC transaction time of the
  transaction that records the decision in the restricted record (`STO-61`). A day window
  begins at `00:00:00Z` and ends at the same instant of the next day. The month window is the
  billing period: `LDG-68` says "A period begins at `00:00:00Z` on the first day of a month and
  ends at the same instant of the next". An instant on a boundary belongs to the window it
  opens.
- **The check.** The transaction that records a decision MUST be serialized with every other
  decision for the same provider account. In it the deployment MUST read both windows' counted
  spend from the durable record, never from a count held in process memory, and MUST record
  the invoice payable only where, in each window, the counted spend plus the invoice's decoded
  amount is within the ceiling. Otherwise it MUST record the invoice refused. `PRV-51` says "A
  refused invoice is recorded as refused, and step 4 never pays it." A missing ceiling refuses
  every invoice.
- **Nothing gives spend back.** A payable decision stays counted in both its windows whatever
  follows it. An invoice that expires unpaid or is cancelled, a failed or refunded payment,
  provider credit returned on delete, a customer debit, any resolution and operation retention
  each leave the counted spend where it was. `OVR-20` says "No projected refund, credit return
  or customer debit reduces gross spend." A decision's provider account, instant and decoded
  amount MUST stay readable through its month window and until no in-flight decision
  transaction can still use an instant in that month. A transaction can retain its start
  instant while it waits to read the count, including across month-end.
- **Restart and promotion.** A restarted process counts what its predecessor counted, because
  the count is the record's. A promotion or replacement of authoritative history is not a
  restart. `STO-54` says "Every promotion or replacement of authoritative history MUST enter
  the recovery-incident procedure, including a promotion expected to preserve every
  acknowledged commit." While any recovery incident record is open (`STO-56`), the deployment MUST
  record every invoice for the provider account refused. See `OVR-20` for the pilot's safe stop
  and what follows a promotion.

## Deployment parameters

**OVR-19** **A parameter is on this register or it is not a parameter.** Every value the set
says a deployment MUST state is listed here, with the requirement that mandates it. Startup MUST
validate every startup-validated row and refuse to run on a missing or out-of-range value; the rows
marked human are procedures the deployment records rather than values the process reads.

*Amended 2026-10-08 (`ADR-0034`): refresh freshness is registered below. Amended
2026-10-09 (`ADR-0036`): the order declaration is per account and channel, and the
activation funding minimum is registered. Amended 2026-10-12 (`ADR-0037`, Q28):
refresh freshness has a two-sweep minimum. Amended 2026-10-18 (`pv-tst`; panels r58 and r58b, `docs/research/panels-2026-10/r58/` and `docs/research/panels-2026-10/r58/r58b/`; `ADR-0044`): registered the Stop-record bound. Amended 2026-10-23 (`pv-s4m`; panel r63, `docs/research/panels-2026-10/r63/`; owner decisions Q1 “I think we should just suppose synchronous replication”; S1 “Three servers (Recommended)”; S2′ “A: stop on time (Recommended)”; `ADR-0045`): registered the standby names and pooled-connection keepalives; removed the synchronous-commit concurrency cap. Amended 2026-10-24 (`pv-buc`; panel r66e, `docs/research/panels-2026-10/r66/r66e/`; owner decisions “Yes, R (Recommended)” and “Adopt; one combined Run”; `ADR-0047`): typed the Startup-lock wait bound as a finite, positive duration and named it as the generation advance's two timeouts.*

*Amended 2026-10-28 (`pv-oehp`; `ADR-0045`; `STO-55`).*

*Amended 2026-12-17 (`pv-fb8n`; `ADR-0053`): registered `internal_pilot` and `max_invoice_sats`
as conditional opt-in rows. A deployment that does not opt in states neither, and no other row
or default changes.*

*Amended 2026-12-18 (`ADR-0054`): registered `max_daily_invoice_sats` and
`max_monthly_invoice_sats` as conditional opt-in rows.*

*Amended 2026-12-24 (`ADR-0060`): registered `bitcoin_direct`. A deployment that omits it starts,
and its solvency check stays incomplete.*

*Amended 2026-12-27 (`ADR-0062`): registered the maximum age of the solvency check.*

*Amended 2026-12-28 (`pv-ii2i`): registered the conversion haircut, which `PRV-13b` already applied.*

Exchange-rate parameters apply where a billing currency needs an exchange rate. See
`LDG-4` for BTC unit conversion.

| Parameter | Mandated by | Type | Startup-validated |
|---|---|---|---|
| Rate source set | `LDG-61` | list of sources | yes |
| Rate quorum | `LDG-59` | integer | yes |
| Rate window, per billing currency | `LDG-58`, `LDG-59` | duration | yes |
| Rate pass cadence | `LDG-59` | duration | yes |
| Source staleness bound | `LDG-59` | duration | yes |
| Outlier band | `LDG-60` | basis points | yes |
| Maximum tolerated rate outage | `LDG-64` | duration | yes |
| On-chain confirmation depth | `LDG-48` | integer | yes |
| Per-rail floors | `LDG-52` | satoshis, per rail | yes |
| Deposit expiry | `LDG-54` | duration | yes |
| Channel-balance treatment in solvency | `LDG-53` | rule | yes |
| Maximum age of the solvency check | `LDG-40` | finite, positive duration | yes |
| `bitcoin_direct`, per provider account: the operator declares that the held bitcoin pays this account directly, with no exchange in between | `LDG-76` | boolean; false unless declared | yes, when supplied (omitted means false) |
| Billing period | `LDG-68` | calendar month, UTC | yes |
| Re-derivation interval | `PRV-13e` | duration | yes |
| Account-sweep interval | `OPS-32`, `LDG-74` | duration | yes |
| Worst-case operation hold, per product | `PRV-13b` | duration | yes |
| Refresh freshness window | `DOM-8` | finite, positive duration at least twice the account-sweep interval | yes |
| Offer-listing age | `API-7` | finite, positive duration | yes |
| Offer-listing refresh interval | `OPS-51` | finite, positive duration, shorter than the offer-listing age | yes |
| Provider-call deadline | `OVR-19` | finite, positive duration | yes |
| Resolution-read cadence, per provider account | `OVR-19` | finite, positive duration; maximum wait from a mutation's visibility-window end until its resolution read is issued | yes |
| Margin | `LDG-24` | basis points | yes |
| Conversion haircut, per billing currency that needs an exchange rate | `PRV-13b` | whole basis points, zero or more | yes |
| Runway floor | `PRV-13d` | duration | yes |
| Image host allowlist | `SEC-19` | list of host patterns (`SEC-20`) | yes |
| Raw-disk single- or two-pass mode | `RSC-30` | enum | yes |
| First-use-trust policy, per provider account | `SEC-22`, `SEC-24` | enum | yes |
| Autonomous per-principal ceilings and their interval | `SEC-39` | integers, duration | yes |
| Operator-principal ceilings | `SEC-39` | integers | yes |
| Lightning ceiling | `SEC-49` | satoshis | yes |
| Order budget declaration, per provider account and ordering channel | `PRV-40`, `PRV-44` | `{limit, per}` — positive limit and finite, positive period in each channel descriptor; documentation and the alarm raised on the provider's reported 403, not a local admission counter | yes |
| Activation funding minimum | `API-35`, `LDG-44` | positive integer satoshis | yes |
| Enrolment per-source concurrency | `API-36` | integer | yes |
| Pending-tenant ceiling | `API-41` | integer | yes |
| Rescue timeouts | `RSC-35` | durations | yes |
| Address canonical form | `STO-41` | normalisation rule | yes |
| Retention windows | `STO-14`, `STO-43` | durations | yes |
| `allow_orders`, per provider account with an ordering capability that permits a paid create (`DOM-16`) | `DOM-16` | boolean | yes |
| Negative-resolution window, per provider | `OPS-33` | duration | yes |
| Tenant-to-account assignment policy | `API-57`, `SEC-43` | policy over assignable accounts | yes |
| Startup-lock wait bound | `OPS-47`, `OPS-15` | finite duration expressible exactly as a positive whole number of milliseconds accepted by both `OPS-15` timeout settings, minimum 1 ms; also the generation advance's `statement_timeout` and `lock_timeout` (`OPS-15`) | yes |
| Startup-lock connection keepalives | `OPS-47` | durations | yes |
| Store-retry bound | `OPS-49` | duration | yes |
| Stop-record bound | `OPS-21` | finite, positive duration; `OPS-21` says "The Stop-record bound is measured from the stop, counts every repeat including serialization failures, and never resets." and "The deployment's supervisor MUST wait at least the Stop-record bound after a stop before it kills the engine." | yes |
| Recovery point | `STO-54` | greatest age of a committed write not yet in a separate failure domain | no — outside the process |
| Recovery-point alarm threshold | `STO-54` | duration | yes |
| Restore source/event clock-error evidence | `STO-54` | human — certificates and provenance for any asserted clock-error bounds; no unvalidated finite error assumed | no |
| Restore endpoint capture, validation and retention procedure | `STO-54` | human — possible-loss reporting procedure | no |
| Designated synchronous standby identity/configuration | `STO-7`, `STO-54` | one identifier and configuration | yes |
| Pooled-connection keepalives | `STO-7` | durations | yes |
| Derivation-index gap on restore | `STO-54` | integer | yes |
| Promotion and fencing procedure | `STO-54` | human | no |
| Migration `lock_timeout` and retry count | `STO-13` | duration, integer | no — the migrator's, read at `migrate` |
| Offline release procedure | `STO-13` | human | no |
| Store timeouts: `statement_timeout`, `lock_timeout`, `idle_in_transaction_session_timeout` | `STO-7`, `STO-55` | durations | yes |
| Physical backup method | `STO-7` | human | no |
| Standby rebuild procedure | `STO-7` | human | no |
| Engine worker count | `STO-55` | integer | yes |
| `api` request concurrency per replica, read and write | `STO-55` | integers | yes |
| Pool checkout bound | `STO-55` | duration | yes |
| Connection budget against `max_connections` | `STO-55` | human — phase-appropriate ordinary budget for the fixed deployment; ordinary database/OS resource sizing | no; the engine checks its own share |
| Connection-exhaustion alarm threshold | `STO-55` | duration | no — outside the process |
| Primary shutdown during saturation recovery | `STO-55`, `STO-7` | human | no |
| Metering cadence | `LDG-37` | duration | yes |
| Engine liveness alarm threshold | `OVR-18` | duration | no — outside the process |
| Supervisor restart guarantee, with reconnect and restart limits, backoff and operator intervention during recurrent database failure | `OVR-18`, `STO-55` | statement | no — outside the process |
| Reconciliation rota | `OPS-26` | human | no |
| Recovery directory | `RSC-20` | absolute path | yes |
| Recovery-key inventory procedure | `RSC-21` | human | no |
| Pilot spending cap, in the pilot account's billing currency, only while `OVR-20`'s pilot runs | `OVR-20` | human | no |
| `internal_pilot`, per provider account, only for `OVR-20`'s opt-in hosted offer | `OVR-20` | boolean; false unless the operator opts in | yes, when supplied (omitted means false) |
| `max_invoice_sats`, per provider account with `internal_pilot` enabled | `OVR-20` | positive whole satoshis, per invoice | yes, when `internal_pilot` is enabled (omitted otherwise) |
| `max_daily_invoice_sats`, per provider account with `internal_pilot` enabled | `OVR-21` | positive whole satoshis, per UTC day | yes, when `internal_pilot` is enabled (omitted otherwise) |
| `max_monthly_invoice_sats`, per provider account with `internal_pilot` enabled | `OVR-21` | positive whole satoshis, per UTC calendar month | yes, when `internal_pilot` is enabled (omitted otherwise) |

**The deployment MUST state and enforce a finite, positive provider-call deadline**, measured
from dispatch for each provider call, including a call that never replies. The deployment MUST
state and achieve a finite, positive resolution-read cadence per provider account: for a
resolution-pending mutation, once its effective visibility window ends, its resolution read
MUST be issued within that cadence. A missing, zero, negative, non-finite or malformed cadence
MUST refuse startup as the deadline does. `PRV-13b` owns the sequential wind-down composition.
Deadline expiry
bounds the wait for a reply; it establishes neither the mutation's outcome nor that billing
stopped. Classification and resolution remain with `OPS-11`, `PRV-5` and `PRV-36`; `OPS-12`'s
"MUST NOT automatically retry an ambiguous mutation under any other name" still applies, with the
two exceptions it lists.

**The maximum tolerated rate outage is read at the value in force when `LDG-64`'s deadline is
computed, for an outage already open too.** Lowering it below the elapsed outage makes that
outage's cancellations eligible at the restart loading it, with no further notice. `LDG-58`,
`LDG-59` and `STO-37` own rate verdicts and historical replay. *Amended 2026-10-04
(`pv-gip.28`, `ADR-0029`): the 2026-10-02 rule now applies to the maximum only; the
2026-10-03 current-setting extension to paused grace is withdrawn. `ADR-0029` holds the
rationale and `WIR-30` the offer disclosure.*

## Non-goals

The following are explicitly out of scope. A deployment that needs them MUST obtain
them elsewhere, and the specification does not pretend to provide them:

- end-user identity verification or KYC — deliberately unnecessary, because a prepaid
  balance is the entire spending authority (`ADR-0002`) and an unpaid stranger can do
  nothing;
- automatic reconciliation of duplicated provider resources;
- image signature verification beyond a caller-supplied content digest;
- console proxying or KVM-over-IP;
- network, firewall, or DNS-zone orchestration beyond reverse DNS;
- automatic filesystem expansion after a raw-image write beyond a single optional
  partition-grow step.

**Three entries were withdrawn from this list on 2026-08-10** and are recorded here rather
than deleted, because a reader who remembers them needs to know they were reversed
deliberately.

- **"Customer billing, invoicing, or quota enforcement."** Withdrawn. Self-serve enrolment
  plus prepaid balance (`ADR-0002`) makes a ledger, commitments, and balance enforcement part of
  this system's core. Nothing else can hold the reserve at the instant a create is
  authorized (`API-17b`).
- **"Abuse handling."** Withdrawn. It was defensible when tenants were operator-configured;
  once a stranger's agent can enrol itself it is this system's problem (`SEC-41`, `SEC-42`).
- **"Cancellation of dedicated-server contracts… a business process, not an API call."**
  Withdrawn as both wrong and dangerous. Wrong: Hetzner Robot cancels immediately over its
  API with no minimum term (`PRV-13c`). Dangerous: under prepaid authority, **automated
  cancellation is the enforcement mechanism.** A balance that reaches zero with no way to
  stop the meter converts a customer's exhausted credit into the operator's ongoing loss.

**OVR-13** The list above MUST be kept current. A capability that is modelled but not
implemented MUST return an explicit "unsupported" error rather than failing obscurely
or silently succeeding.
