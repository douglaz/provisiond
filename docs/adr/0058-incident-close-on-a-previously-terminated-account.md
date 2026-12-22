# Incident close on a previously terminated account

**Status:** accepted in this specification amendment. `STO-56` owns the rule.

## Context

`ADR-0057` says the engine begins a pass on accounts that are “neither recorded
`terminated` nor under `PRV-41`'s authentication stop.” A restore can retain a
terminated account for its history. Demanding a second sweep on it could keep an
otherwise finished incident open forever.

`API-63` distinguishes a potentially dispatched create from the work termination
can resolve atomically. It says “A create already dispatched to the provider when
the termination commits is not reachable by any lock.” Its outcome can still
require operator action after termination.

## Decision

Allow the narrow account-pass exception in `STO-56`. An account observed terminated in
the establishment transaction and free of outstanding work at close can be skipped.
Persisting the establishment read prevents a backward clock step from making a
termination recorded during the incident look earlier.
For an older incident without the establishment read, use STO-56's incident-keyed
attestation against retained evidence of the restored history.
Keep the second-pass requirement for recoverable credential stops and do not
treat a skipped pass as evidence of provider absence. Evaluate the exception when
closing, so any work recorded since the termination remains visible.

## Alternatives

- Stamp a skipped pass. This would record an inspection that did not happen.
- Exempt every terminated account. This would let an unresolved purchase or a
  late-attached machine disappear from the incident's close checks.
