# A provider may create the caller's own account record on first contact

**Status:** landed (2026-12-13, `3e5fb44`).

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

`PRV-52` owns the first-contact exemption and the driver's request and failure behavior.
`CNF-376` exercises it.

## Considered options

- **Keep `PRV-12` as written and require an upstream change.** Rejected by the owner's decision to
  amend the specification.
- **Allow the creation on any read.** Rejected: a read made during reconciliation would then be
  the request that writes at the provider. A first contact of the driver's own keeps every read
  free of effects in operation and costs one request.
- **Declare the behaviour in the descriptor.** Not needed: the engine does nothing differently.
  The driver makes the contact, and `CNF-376` checks it.

## Consequences

- The separate first-contact request adds a round trip and keeps account creation out of
  ordinary reads.
