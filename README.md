# provisiond — specification set

provisiond specifies a multi-provider control plane for VPS and bare-metal machines.
It covers provisioning, rebuilds and reimages, power operations, and deletion. It
defines how a deployment isolates tenants, authorizes spending from prepaid
balances, and resolves operations whose provider outcome is uncertain. This
repository contains the specification and its checking tools.

## How to read this

Start with the [executive summary](executive-summary.md), then read
[00 Overview](00-overview.md), [01 Domain model](01-domain-model.md), and
[03 Operation lifecycle](03-operation-lifecycle.md) for the architecture and
reconciliation model. Use the numbered files in this order for a full read.

| File | Covers |
| --- | --- |
| [00 Overview](00-overview.md) | Scope and deployment assumptions |
| [01 Domain model](01-domain-model.md) | Entities, states and capabilities |
| [02 Provider contract](02-provider-contract.md) | Driver interface and operations |
| [03 Operation lifecycle](03-operation-lifecycle.md) | Queue, claims and reconciliation |
| [04 API contract](04-api-contract.md) | HTTP surface, tenancy and idempotency |
| [05 Persistence](05-persistence.md) | PostgreSQL, durability and recovery |
| [06 Rescue and installation](06-rescue-install.md) | Rescue workflow, host keys and image installation |
| [07 Security requirements](07-security-requirements.md) | Security obligations |
| [08 Provider notes](08-provider-notes.md) | Provider facts and per-item confidence markers |
| [09 Known defects](09-known-defects.md) | Defects the system must avoid |
| [10 Conformance checklist](10-conformance-checklist.md) | Evidence an implementation must produce |
| [11 Open findings](11-open-findings.md) | Findings and their dispositions |
| [12 Billing and ledger](12-billing-and-ledger.md) | Funding, commitments, metering and solvency |
| [13 Wire contract](13-wire-contract.md) | Bodies, headers, bearer authentication and errors |

## Gates

From the checkout root, use Nix to run the same gate script as CI.

```sh
nix develop --command bash tools/check-all.sh
```

Use `nix --offline develop --command bash tools/check-all.sh` when the
development shell is already cached. The gates check Lean proofs and rendered
regions, identifiers, fixtures, obligations, coverage, and citations. See the
[check reference](docs/checks.md) for details and limitations.

## Documentation

- [Glossary](CONTEXT.md) defines the vocabulary.
- [Architecture decision index](docs/architecture-decisions.md) and the
  [decision records](docs/adr/) explain the choices behind the requirements.
- [Specification background](docs/specification-background.md) records the
  supported runtime profile, provider caveats, and limits of the original validation.
- [Research](docs/research/) and [verification records](docs/verification/)
  hold supporting investigations and gate evidence.

## Requirement conventions

Identifiers are append-only. See the [requirement conventions](docs/requirement-conventions.md)
for the namespaces, wording retention, and when to assign an identifier. The
identifier gate reads the withdrawal register below.

### Withdrawn identifiers

Deleted from the documents. Never reused. Listed so an older citation still resolves.

| Identifier | Was | Why it went |
|---|---|---|
| `DOM-12` | A round-trip rule for the rescue-session type | Folded into `DOM-11`, which forbids persisting one at all. `DEF-9` keeps the defect it came from |
| `API-30` | The front service's tenant-override rule | `ADR-0001` chose one deployable; the header it governed does not exist |
| `API-31` | The front service's own audit log | Same shape, same reason. `SEC-32` already names the identity and tenant |
| `PRV-24` | The driver's iPXE shebang check | Swept with the rest of the iPXE surface — `DOM-22` deferred the capability from v1 and no launch driver declares it |
| `SEC-40` | Where per-principal ceilings live | `SEC-39` carries the whole obligation unconditionally |
| `SEC-25` | "Installs and deletions MUST carry a per-request destructive acknowledgement" | A word-for-word restatement of `API-14`, adding no security obligation. Deleted 2026-09-02 under this document's own scope note; `SEC-39` is the requirement that says something about what an acknowledgement is worth against a caller that is a program |
| `SEC-26` | "Orders MUST carry a per-request purchase acknowledgement *and* an account-level opt-in" | Same, for `API-15` and `PRV-10` |
| `CNF-66` | The front service's chosen tenancy option, recorded | Conditional on a deployment shape `ADR-0001` deleted |
| `CNF-67` | The front service's per-tenant signing or allowlist test | Same |
| `CNF-68` | The front service's own audit log, joined by correlation id | Same |
| `CNF-75` | "Recorded which separation form it chose" | The form is a constant, so the item tested nothing |
| `CNF-204` | A duplicate of `CNF-193`'s middle clause | Duplicate |
| `CNF-205` | A duplicate of `CNF-198` | Duplicate; its one distinct assertion moved into `CNF-198` |
| `WIR-6` | The Ed25519 signed byte string | Reversed by `API-39`, which carries the argument in full — elaborate authentication guarding a non-extractable asset, at the cost of the most interop-fragile construct in the set |
| `WIR-7` | Clock-skew tolerance for the signature timestamp | Nothing is signed |
| `WIR-8` | Ed25519 key rotation | Superseded by `WIR-38`, authorized by the recovery credential |
| `OPS-7` | Lease renewal on a heartbeat | `ADR-0016`: one engine; there is no lease to renew |
| `OPS-9` | Atomic machine-lock acquisition and takeover | `ADR-0016`: `OPS-8`'s at-most-one-running rule is a store index, and defer-on-refusal moved into `OPS-8` |
| `OPS-10` | Machine-lock lease renewed with the operation lease | `ADR-0016`: neither lease exists |
| `OPS-14` | The lease sweeper | `ADR-0016`: with one writer, `OPS-15`'s startup pass is the whole sweep |
| `PRV-28` | Adoption as get-machine plus a local row | `ADR-0020`: adopt is withdrawn from v1; no launch driver can price a machine it did not buy |
| `API-18` | Adoption as an operator-only verb with entitlement by assignment | `ADR-0020`; the history stays in place because `DEF-1` is why it was operator-only |
| `WIR-18` | `POST /v1/machines/adopt` | `ADR-0020`; returns synchronous, in `API-48`'s list |
| `LDG-36` | Adopt places a commitment and gets a runway | `ADR-0020`; its reason is why the return is read-first |
| `SEC-7` | Adoption requires entitlement proof | `ADR-0020`; `DEF-1` keeps the defect |
| `CNF-258` | Adopt places a commitment and gets a runway | `ADR-0020` |
| `OPS-17` | Sweep interval tied to lease duration | `ADR-0016`: no lease, no interval |
| `OPS-18` | Requeue restricted by kind | `ADR-0017`: requeue is deleted |
| `OPS-19` | Requeue audit trail | `ADR-0017`: the episode and `WIR-51`'s `reason` carry it |
| `OPS-20` | Requeue places a second order, reuses and re-prices the commitment | `ADR-0014` withdrew it for creates; `ADR-0017` deleted the verb |
| `OPS-34` | Requeue equivalence check | `ADR-0017`: nothing is requeued, so nothing is compared. `F38` holds the `target` history |
| `OPS-46` | The admissible requeue set | `ADR-0017`: reduced to one kind by `F39`, and that kind's recovery is `API-64`'s `retry` on the episode |
| `STO-2` | Conditional upsert for the machine lock | `ADR-0016`: `machine_locks` is deleted; `STO-51` is the index that replaces it |
| `STO-11` | `machine_locks` primary key | Same |
| `STO-20` | `operation_requeues` audit columns | `ADR-0017`: the table is deleted with the verb |
| `API-19` | Requeue is operator-only | `ADR-0017`: `API-64`'s `retry` carries the operator-only rule |
| `WIR-28` | `POST /v1/operations/{id}/actions/requeue` | `ADR-0017`: `WIR-51` is the episode surface. Its fixture carried an acknowledgement its own prose forbade — `F43` |
| `RSC-37` | The operation lease during a long install, renewed by heartbeat | `ADR-0016`: no lease; a long install simply holds the machine (`OPS-8`) |
| `SEC-28` | Requeue operator-only and re-purchase explicit | Both cited rules are deleted by `ADR-0017`; restating `API-64` here would be the second copy the scope note forbids |
| `CNF-28` | A worker whose lease is stolen mid-flight abandons its work | `ADR-0016`: `CNF-290`'s restart clause is the analogue, and `ADR-0019` deleted the stale-epoch one |
| `CNF-48` | A 90-minute install does not lose its lease | `ADR-0016`: nothing to lose |
| `CNF-221` | The requeue equivalence test | `ADR-0017`: it tested `OPS-34` by name |
| `CNF-261` | Two operations racing `machine_locks` | `ADR-0016`: `CNF-290` and `CNF-27` assert `STO-51`'s index instead |
| `CNF-372` | Residual backends covered by durable external connection admission | Withdrawn by `ADR-0048`; the changed saturation/recovery contract is `CNF-373` |

*Swept 2026-08-31. The `machines` table also lost five `reserve_*` columns in the same pass —
written by nothing, read by nothing, and left over from the `holds` model `LDG-30` replaced on
2026-08-12. Columns carry no identifier, so they are recorded here rather than listed above.
`CNF-5` left this table 2026-09-09: it survives in the checklist as a marker bullet under the
[wording retention rule](docs/requirement-conventions.md#identifiers-are-append-only-text-is-not).*

*Amended 2026-10-08 (`ADR-0037`, accepted 2026-10-06): `provider_observations.kind` is dropped
with the billing-stop sample kind. See `STO-53` for the amended table. Columns carry no
requirement identifier.*
