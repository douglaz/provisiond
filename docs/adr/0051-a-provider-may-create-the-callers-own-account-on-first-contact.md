# A provider may create the caller's own account record on first contact

**Status:** proposed (2026-12-13). The owner decided to amend the specification for this case;
accepting this text is the owner's decision.

## Context

`PRV-12` says "Get machine MUST be read-only and free of side effects", and `PRV-45` and `PRV-50`
hold *list attachments* and *list offers* to that guarantee. The open-source LNVPS API at commit
`4da5d8a2a28a7dd72567e1cc1ecbc0b2c4191d1b` (`https://github.com/LNVPS/api`) creates the caller's
account record on its machine read: `get_user_vm` calls `upsert_user` before looking the machine up
(`lnvps_api/src/api/routes.rs:3280-3283`), and `upsert_user` runs `insert ignore into users`
(`lnvps_db/src/mysql.rs:427-429`). The first request ever made with a new key therefore creates that
key's own account record, even when the machine does not exist; every later request changes
nothing. This is read from the source, not observed in a run.

Read literally, `PRV-12` makes such a provider unusable, although the effect touches nothing the
system or any customer owns.

## Decision

`PRV-52` owns the rule. A provider may create the caller's own account record on its first
authenticated contact, and that creation is not a side effect of a read, where it is idempotent and
creates or changes nothing else. The driver makes that first contact as a request of its own before
any other request on the credential, so no read or order is ever the request that creates the
record. Every other effect of a read stays forbidden.

## Considered options

- **Keep `PRV-12` as written and require an upstream change.** Rejected by the owner's decision to
  amend the specification.
- **Allow the creation on any read.** Rejected: a read made during reconciliation would then be
  the request that writes at the provider. A first contact of the driver's own keeps every read
  free of effects in operation and costs one request.
- **Declare the behaviour in the descriptor.** Not needed: the engine does nothing differently.
  The driver makes the contact, and `CNF-376` checks it.

## Consequences

- No order, machine, payment, attachment or other tenant can be created or changed by a read.
- A driver whose provider does this carries one more request per process per credential.
