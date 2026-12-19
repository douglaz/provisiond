# Orphan cleanup reads ownership from the store, and only a complete pass deletes

**Status:** accepted (2026-12-19, owner decision), written for milestone M14's orphan cleanup. It
narrows `ADR-0040`'s 2026-10-12 amendment, an earlier owner decision.

## Context

Until 2026-12-19, `PRV-9` let `OPS-32`'s sweep delete a tagged temporary key once its operation
had settled or its record had vanished and no machine that operation produced still read
`provisioning`. `ADR-0040`'s 2026-10-12 amendment decided that "A vanished operation record
counts as settled", and `CNF-303` asked the sweep to "remove a tagged orphan whose operation row
is absent and which produced no recorded machine".

The store cannot tell a vanished row from a row that never existed. A key whose name or tag has
an operation id's shape but that this deployment never registered therefore reads as an
operation whose row has vanished. With no machine linked to that id, nothing holds the
provisioning guard either, and the sweep deletes the key. A sweep that keys on the name alone
deletes keys it does not own. Two such keys are easy to produce:

- a key registered by another deployment or by hand on the same provider account, under a
  name with the same pattern;
- the key of a create whose operation row was lost to a restore. `ADR-0040`'s 2026-10-12
  amendment says "A row removed by retention had an attached machine. Only a row lost to a
  restore has none." If that create's order was accepted, its machine is unrecorded, so no
  `machines` row can show it `provisioning`, and deleting the key is `DEF-6` arriving
  through the sweep. `ADR-0045` names `OPS-32`'s read-based key deletion as a known
  counterexample to its objective that "irreversible external consequences must not depend on
  history a promotion classified as a restart may discard".

A tag is also visible in the provider's console, so a key registered by hand can carry the tag of
an operation the store does hold, and reads as that operation's own. A fingerprint names a public
key, not a registration: once the operation's registration is removed, the same public key can be
registered again under that tag, and has the same fingerprint.

`OPS-32` also says that an interrupted pass "MUST record nothing about absence" and that the sweep
"MUST yield to `rate_limited` rather than retrying into it". It did not say whether a pass that
yielded may still delete keys.

## Decision

- **Ownership comes from the store.** `PRV-9` gains "The sweep reads ownership from the store and
  never from a key's name". A key has a stored owner only where the store binds that registration
  to the operation its tag names: the operation's row records the identifier the provider gave that
  registration, which `request_summary` already keeps among the identifiers an operation created.
  No new column is added. A tag alone binds nothing, and nor does a fingerprint, whether
  `request_summary` or a Robot correlator `correlator_value` records it. A vanished row therefore
  leaves no binding, and on Robot, which names a key only by its fingerprint, no key has a stored
  owner. A key with no stored owner is kept and reported to the operator, and `PRV-9`'s deletion
  sentence names only a key the store binds to its operation. `PRV-9` owns the rule.
- **Only a complete account pass deletes a key.** `OPS-32` gains that sentence: a pass that
  yielded to `rate_limited` deletes nothing and leaves each key to the next complete pass.
- `Provisiond.Cleanup` carries both rules as the dated guards `ownershipFromStore` and
  `completePassDeletes`, fields of `Provisiond.Cleanup.current`. Their witness pairs in
  `Provisiond.Witnesses` show planted keys surviving one pass, and a queued deletion held back by
  an interrupted pass, each with its guard and not without it. The model tells a registration from
  its fingerprint: each key carries both, and `Provisiond.Cleanup.storedOwner` reads only the
  registration, so a later registration of a removed key's public key is reported. `ci.yml` flips
  each guard and expects exactly one red.
- `PRV-9`'s sentence giving every key of an operation the same eligibility now names the keys the
  store binds to it, so a copied tag gains nothing from it.
- `Provisiond.Rescue.Session.keyEligible` gains the binding input, `registrationBound`. A key is
  eligible only where the store binds its registration, so a key is kept once retention removes
  its operation's row.
  `Provisiond.Cleanup.eligibility_agrees_with_rescue` ties the two definitions.

## Considered and rejected

- **Keep the 2026-10-12 orphan deletion.** Rejected: it deletes keys of other parties and a
  restore-lost create's key, and the sweep cannot tell either from a vanished row.
- **Record every registration in a new table that outlives retention.** It would let the sweep
  delete a restore-lost key the store once held. Rejected for now: a restore can lose that row
  too, `ADR-0040`'s 2026-10-12 amendment already rejected a new machine-to-operation column, and
  a reported key costs an operator's look, not money.
- **Match keys on a name prefix or pattern.** This is the shortcut the witness refutes.
- **Trust a tag that names an operation the store holds.** Rejected: anyone who can read the
  provider's console can copy that tag onto another key.
- **Bind a key by its fingerprint**, the Robot correlator fingerprint on a row or a retained
  `machines` row, or a fingerprint `request_summary` records. Rejected: a fingerprint does not tell
  the operation's registration from a later registration of the same public key under a copied
  tag, and Robot refuses a duplicate only while the first registration survives.

## Consequences

- `CNF-303`'s orphan case becomes a key with no stored owner that the sweep keeps and reports.
  `CNF-387` covers the acceptance cases, and `CNF-386` the offline drill that ends with empty
  listings.
- After a restore, a lost create's key stays registered until an operator removes it. A provider
  that refuses duplicate fingerprints keeps refusing that caller's next same-key create on that
  account until then, which `ADR-0040` names as an existing cost.
- Once retention removes a row, no key that operation registered is bound, so each that is still
  listed is reported rather than deleted. No verdict then depends on a producer, and a Robot
  `machines` row's fingerprint `correlator_value` records none, so the provisioning guard decides
  only for a key bound through a present row. A registration whose reply was lost has no recorded
  identifier and is reported too. `CNF-303`'s retention and lost-reply cases follow.
- On Robot, which names a key only by its fingerprint, the sweep deletes no temporary key: each is
  kept and reported, and the caller's next same-key create on that account is refused until an
  operator removes the earlier registration.
- Owner decision (2026-12-19): this narrowing of `ADR-0040`'s 2026-10-12 amendment is accepted,
  including the binding requirement, which also keeps and reports the retention and lost-reply
  keys that amendment's sweep deleted, and every Robot temporary key.
