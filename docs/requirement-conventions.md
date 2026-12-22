# Requirement conventions

Requirements use RFC 2119 keywords: **MUST**, **MUST NOT**, **SHOULD**, **SHOULD NOT**,
**MAY**. Each is tagged with a stable identifier so it can be cited when inspecting code,
tests, and issue trackers:

| Prefix | Domain |
|---|---|
| `OVR-n` | Overview and scope |
| `DOM-n` | Domain model |
| `PRV-n` | Provider driver contract |
| `OPS-n` | Operation lifecycle |
| `API-n` | HTTP API contract |
| `STO-n` | Persistence |
| `RSC-n` | Rescue and image installation |
| `SEC-n` | Security |
| `DEF-n` | Defect prohibitions |
| `LDG-n` | Billing and the ledger |
| `WIR-n` | Wire contract |
| `CNF-n` | Conformance checklist items |

A conformance item carries no launch tier. From 2026-08-09 to 2026-09-12 each carried one of
**BLOCKING**, **PRE-SCALE** or **DEFERRED** — in prose, and from 2026-09-09 as a tag on the item
line; the tiers were withdrawn whole on 2026-09-12
(`F50`) because an item is a property the system has or does not have, and when to demonstrate
which is a launch plan's question, not this set's. `tools/check_ids.py` refuses a tag on an item. *Amended
2026-12-12 (`ADR-0049`): `OVR-20` answers that question once, for one constrained pilot, without
listing or tagging items.*

### Identifiers are append-only. Text is not.

**AMENDED 2026-08-31.** The rule was doing two jobs and only one was paying for itself.

**Identifiers, absolutely.** An identifier is never reused and never renumbered. This costs nothing
— zero bytes — and it is what makes a citation durable across seventeen documents, commit messages
and future tests. `SEC-46` is cited from six places and `LDG-33` from eight; renumbering silently
repoints every one of them, and a wrong citation in this set is how `SEC-46` shipped an amendment
claiming to have applied while the requirement said the opposite.

**Text, only where a trap sits behind it.** Withdrawn wording is retained when deleting it would let
someone re-lay a trap — something that looked correct, was nearly built, and broke. `PRV-30`'s
`comment` field, `LDG-8`'s posting index, `OPS-36`'s automatic seizure and `PRV-13e`'s failed
versions are all of that kind, and they stay. Withdrawn wording that merely records a fact that
changed is **deleted outright** — no marker, no tombstone paragraph. Nobody re-adds five reserve
columns by accident.

**Deleting the text is not reusing the number.** The gap in the sequence *is* the tombstone. A
published requirement whose text is deleted goes in the [withdrawn-identifier index](../README.md#withdrawn-identifiers) so an old
citation still resolves. `tools/check_ids.py` reads that index. **Amended 2026-10-11 (`pv-ucs.2`; `docs/verification/pv-ucs.2-2026-10-11.md`):** identifiers removed before their revision reached master are a separate, narrow class.
The gate's exact `UNMERGED_RESERVED` registry records them, permits their gaps and historical ADR
mentions, and refuses their reuse in root Markdown or their citation in live Markdown at the root
or directly under `docs/`. They are not withdrawn published requirements and get no withdrawal
markers. All other missing identifiers and dangling citations remain errors.

*The measurement behind the change: 61 of 719 requirements carried an amendment record and 199 lines
carried a marker, about 2% of the set. Retention was never what made this large; 719 requirements
did. But its value is wildly uneven, and the test above is what separates the halves.*

### A decision gets its identifier when it is accepted, not when it is written

**Added 2026-08-31, from a defect this convention would have caught.** One discussion accepted
forty-seven changes. Forty-six were phrased against an identifier — "amend `LDG-38`", "add
`OPS-42`" — and one was phrased as "record this in `07-security-requirements.md`". That one was
never written, and it was the only one that could not be. Checking the other forty-six was a `grep`;
checking the last one required remembering it existed.

So: **when a decision is accepted, name the identifier that will carry it** — the requirement it
amends, or the next free number in the right namespace if it needs a new one. Mint the number at
acceptance. An accepted decision with no identifier has nothing to search for, and the gates cannot
help: nothing dangles, because nothing points at it.

This costs one line at decision time and turns "did we apply everything?" into a command.
