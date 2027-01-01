# 06 — Rescue mode and image installation

The rescue engine is generic (`OVR-8`). It receives a provider driver, drives the
provider through the rescue lifecycle, and installs an image over SSH.

## Sequence

1. Generate a single-use Ed25519 keypair scoped to this one operation.
2. Ask the driver to begin rescue (`PRV-15`), including Robot's pre-activation baseline read, activation and reboot.
3. Poll the driver's session refresh (`PRV-19`) until host-key material is available or
   the caller's policy resolves the question. For Robot,
   only accepted provider pins resolve the wait: `PRV-20` says "An awaiting Robot session
   cannot become eligible for first-use trust, even with the caller's explicit first-use opt-in"
   and "Robot never falls back to first-use trust, including when caller keys are supplied".
4. Establish the host-key trust decision, and refuse to connect if it cannot be made.
5. Wait for rescue SSH to answer, then collect an inventory report (block devices, UEFI
   presence).
6. Download the image *inside the rescue environment*.
7. Verify the caller-supplied digest.
8. Install: run the provider's OS installer against a generated layout config, or stream
   and decompress a raw image onto a named block device.
9. Ask the driver to exit rescue and reset into the installed system (`PRV-21`).
10. Leave registered temporary provider-side credentials for `OPS-32`'s sweep to remove when `PRV-9` permits; the driver cleans up only its own successfully registered key on a pre-acceptance failure (`PRV-9`).

```mermaid
sequenceDiagram
    autonumber
    participant W as Worker
    participant D as Driver
    participant P as Provider
    participant R as Rescue host
    participant I as Image host

    W->>W: Generate a single-use keypair<br/>scoped to this one operation
    W->>D: begin rescue
    opt Robot
        D->>P: read last-rescue boot_time baseline
        Note over D,P: Read failure other than no record aborts before activation.
    end
    D->>P: activate rescue AND reset
    Note over D,P: PRV-15 — activation includes the reboot.<br/>The machine is now down.
    loop until pins arrive, trust policy resolves, or RSC-9's deadline
        W->>D: refresh session
        D-->>W: full keys or fingerprints, if published
    end
    W->>W: Host-key trust decision, RSC-3
    Note over W: Awaiting provider pins at deadline?<br/>ABORT with integrity, even with opt-in.
    W->>R: connect using the chosen host-key trust
    R-->>W: inventory, a stable identifier where a disk has one<br/>+ inventory_fingerprint
    W->>W: Re-read inventory, RSC-26.<br/>Zero or MORE THAN ONE match?<br/>ABORT integrity, no bytes written.
    R->>I: fetch the image
    Note over R,I: RSC-1 — the rescue host fetches it.<br/>The control plane never holds these bytes.
    R->>R: verify digest, then write
    Note over R: rootfs: verified BEFORE the installer runs, RSC-25.<br/>raw_disk: verification completes AFTER<br/>the overwrite has begun, RSC-29.
    W->>D: end rescue
    D->>P: deactivate and reset into the installed system
    Note over W,P: PRV-22 — failure here is ALWAYS ambiguous.<br/>The recovery key is persisted, RSC-19.
```

**Two things in that sequence are where the audits found defects.** The abort before connecting is
`RSC-3`'s, and it is the security-critical decision in the whole workflow. The abort before writing
is `RSC-26`'s, added after the fourth audit found a path to destroying the wrong disk that satisfied
every requirement then in force — and *more than one match* is the dangerous case, not zero.

**RSC-1** **AMENDED 2026-08-31 — scoped to the rescue strategies.** For `rootfs_via_rescue` and
`raw_disk`, the image MUST be downloaded by the rescue host, never by the control plane, and the
control plane never holds image bytes. *The rule was written for a path where the target machine has
its own bandwidth and the control plane has no business in the data path. Catalogue install
(`DOM-28`) has no rescue host to do the fetching, and `RSC-39` states what happens there instead.*

**RSC-2** The engine MUST NOT contain provider conditionals. Everything provider-specific
lives behind the driver interface.

## Host-key trust

This is the security-critical decision in the whole workflow. The rescue environment
holds a credential that grants root on the customer's machine.
*Amended 2026-10-12 (`ADR-0041`): provider fingerprint pins can arrive after boot.*

**RSC-3** The engine MUST NOT connect unless one of these is true:

| Condition | Behaviour |
|---|---|
| Caller supplied expected host keys and the driver published none | Pin exactly those. Strict checking. |
| Driver published host keys and caller supplied none | Pin the driver's. Strict checking. |
| Caller supplied keys *and* driver published keys | They MUST overlap. No overlap is an `integrity` failure, and the engine MUST abort before connecting. On overlap, the engine MUST pin exactly the caller keys whose algorithm and SHA256 digest match a driver pin, MUST offer SSH only their host-key algorithms (for an RSA key, `rsa-sha2-512,rsa-sha2-256`), and MUST refuse before authentication a presented key that matches a driver pin but is not one of the caller's keys. |
| Neither, and the caller explicitly opted into first-use trust | Accept-new. Permitted, but it is a documented downgrade. |
| Neither, and no explicit opt-in | Abort with an `integrity` error. |

**Amended 2026-10-14 (`ADR-0041`, Q33).** Row 1's Condition excludes driver pins; the both-supplied row gained its closing sentence. The first branch-review fixes on 2026-10-14 (`pv-f6g`, `70ce84d`) also changed the 2026-10-12 note's lowercase must to MUST.

**Amended 2026-10-12 (`ADR-0041`).** `PRV-20` says "An awaiting Robot session cannot become eligible for first-use trust"; the first-use row does not apply to that session.
`PRV-20` says "a presented key whose SHA256 fingerprint and algorithm match none of the accepted pins
MUST be refused before authentication" and "The engine MUST pin the matching presented full key for the connection".
If caller full keys
and driver fingerprints both exist, overlap means a caller key's algorithm and SHA256
digest match a provider pin; a nonoverlap aborts before connecting. The actual Robot
connection MUST match an accepted provider pin, even when a caller key is supplied.
`PRV-20` says "Robot never falls back to first-use trust, including when caller keys are supplied".

**RSC-4** Caller-supplied keys and the first-use-trust opt-in MUST be mutually exclusive
in the request (`API-13`).

For `details.field`, see `WIR-9a`.

**RSC-5** A pinned connection MUST NEVER be silently downgraded to first-use trust — not
on retry, not on timeout, not when the driver returns an empty key set later.
`PRV-20` says "Refresh MUST NOT downgrade a session", "The same rule protects fingerprint pins",
and "An awaiting Robot session cannot become eligible for first-use trust".

**RSC-6** Host keys MUST be canonicalized before comparison: parse out the algorithm and
the base64 blob, discard comments and any leading host pattern, and compare the
`algorithm base64` pair. Comparing raw strings makes a formatting difference look like an
attack, and vice versa.
For a fingerprint pin, compare the algorithm and SHA256 digest of the canonical
presented key; a digest is not a complete key (`PRV-16`).

**RSC-7** The known-hosts entry MUST be written with the correct host/port form for
non-default ports and for literal IPv6 addresses.

**RSC-8** The global system known-hosts file MUST be disabled for these connections, and
the per-operation known-hosts file MUST live in a private temporary directory that
survives for the whole operation.

**RSC-9** The deadline for waiting on driver-published host keys MUST be derived from the
boot timeout, not from an unrelated hard-coded constant. Bare metal routinely takes
several minutes to POST and reach a rescue environment, and a provider that only
publishes keys after boot (`PRV-19`) will otherwise fail every pinned install. See
`DEF-5`.
For Robot, `PRV-20` says "If eligible pins have not arrived by `RSC-9`'s deadline … connection fails `integrity`".

## Credentials

**RSC-10** The rescue keypair MUST be generated per operation and MUST NOT be reused.

**RSC-11** A password-based rescue credential MUST be passed to the SSH client through
the environment or a file descriptor, never through the command line, where it is visible
in the process table.

**RSC-12** The installed system MUST NOT inherit the ephemeral rescue credential. Where
the provider's installer offers to copy rescue authorized keys into the target, the
generated configuration MUST explicitly disable that. For Hetzner Robot installimage, the generated config MUST contain `TAKE_OVER_RESCUE_SYSTEM_SSH_PUBLIC_KEYS no`; the directive was observed in installimage e15b5ea on 2026-10-06 and in the deployed script on 2026-10-12 (`docs/research/panels-2026-10/r45/rescue-ssh-session2.txt`); no end-to-end installation or exact upstream commit match was tested.

**RSC-13** A rootfs install MUST require at least one caller-supplied authorized key for
the installed system, precisely because of `RSC-12` — otherwise the result is a machine
nobody can reach. On Hetzner Robot installimage, the generated config MUST set `SSHKEYS_URL` to the caller-key source [observed — installimage e15b5ea, 2026-10-06]; the deployed script was inspected on 2026-10-12 (`docs/research/panels-2026-10/r45/rescue-ssh-session2.txt`); no end-to-end installation was tested.

**RSC-14** A raw-disk install MUST reject caller-supplied authorized keys. The filesystem
layout inside an arbitrary raw image is unknown, so keys cannot be injected generically.
Callers bake access into the image or use a post-install step that mounts it
deliberately. Silently ignoring the keys would be worse.

## Remote command transport

**RSC-15** Every caller-controlled value that reaches the rescue shell — URLs, digests,
hostnames, device paths, key material, post-install scripts, installer configuration —
MUST be transported base64-encoded and decoded on the remote side. No caller value may be
interpolated into shell text directly, even after validation.

**RSC-16** The remote script MUST run with errexit, nounset, and pipefail set, and with a
restrictive umask.

**RSC-17** Remote downloads MUST restrict the allowed protocols, including on redirect,
to exactly the scheme the URL declared. A redirect from `https` to `http`, or to a
non-HTTP protocol handler, MUST be refused by the fetch tool itself and not merely by
prior URL validation.

## Failure handling

**RSC-18** **WITHDRAWN 2026-09-15.** On failure the engine MUST attempt `PRV-21`'s exit, on an
install and on `RSC-38`'s inventory pass alike. *It read: "The caller MUST be able to choose between
exiting rescue on failure and being left in rescue for debugging. The default MUST be to exit."
Nothing in the set gave the caller a way into the session it asked to keep — the only credential is
`RSC-10`'s keypair, and `RSC-13`'s keys go into the installed system — and the branch settled a
known, requested outcome as `needs_reconciliation`, whose verbs have no member for it, with a root
credential on disk and no event to end it (`RSC-21`). Two readers put to the question agreed the
flag served nobody; the route back into a machine is to activate rescue again, `RSC-19`. A tenant
rescue shell, if wanted, is its own operation with its own key, ceiling and exit, not a flag on an
install's failure path.*

**RSC-19** Whenever rescue exit is uncertain — activation failed ambiguously, or the exit failed —
the private key MUST be persisted under the configured recovery directory (`RSC-20`, `OVR-19`) **in
a file named by the operation id**, and the operation's error details MUST carry
`rescue_exit: "unknown"` with the rescue address and port (`WIR-9a`). The record carries neither the
key nor its path: the location is the directory joined to an id every operator surface already
shows. *Until 2026-09-15 the branch also fired when "the caller asked to be left in rescue"
(`RSC-18`, withdrawn) and reported the path in the error details — an operator-internal path on a
tenant-visible field, under a key no document named.* **The key is the only part of the session
that may be written**, and the exception is owned by `DOM-11` (amended 2026-09-02) rather than
claimed here: that requirement forbids persisting a rescue session at all, so until it named this
case the two were a contradiction a builder had to resolve by guessing. A provider-supplied rescue
password is **never** persisted — it is the provider's to reset.

**An engine crash persists nothing, and that is not a gap** (*added 2026-09-15, `pv-x8r`'s panel; amended 2026-10-09, `ADR-0040`, Q16*).
Neither branch runs when the process dies mid-session: `OPS-15` moves the operation to
`needs_reconciliation`, the key dies with the process, and the machine sits in rescue with an
authorized key nobody holds. The route back is to activate rescue again — `RSC-38`'s inventory pass,
with a fresh keypair — which reboots into a fresh rescue and leaves the disk as the crash left it,
since rescue lives in memory; whatever the remote command did after the connection dropped is on
the disk either way, and a fresh inventory pass reads it. Nothing in
the dead session is worth a root credential on disk for the whole of every install, which is what
persisting the key from activation would cost `DOM-11`'s exception. Two things a crash does leave:
the provider-side credential registered for `PRV-21` stays registered until `PRV-9` permits cleanup; its rescue public key is distinct from the recovery private key on disk; and the error's `rescue_exit` is `unknown` with the address and port `OPS-15`'s pass can still
render, since the machine row holds them.

**RSC-20** The recovery directory MUST be absolute, MUST be created with owner-only
permissions, and MUST live on encrypted storage (`STO-15`). Its contents are root
credentials for customer machines.

**RSC-21** Persisted recovery keys MUST be inventoried and MUST be removable by an
operator once recovery is complete. There MUST be a documented cleanup procedure; keys
accumulating in a directory forever is a slow leak of live credentials.

## Rootfs-archive installation

Applies to providers whose rescue environment ships an OS installer that consumes a root
filesystem archive.

**RSC-22** The engine MUST generate the installer's configuration from a structured
layout: drives, software-RAID flag and level, partitions (mountpoint, filesystem, size),
hostname, bootloader, image path, authorized-keys source, and an optional post-install
script. **AMENDED 2026-09-08 — the image path is engine-chosen**: absolute, under a
per-operation directory in the rescue environment, carrying `RSC-24`'s extension, and bounded as
`RSC-27` bounds the target; it is never a caller value.

**RSC-23** Layout validation MUST enforce: at least one drive; at least one partition;
every drive a **stable identifier** resolving to exactly one device (`RSC-26`) rather than a
device path — *the withdrawn "simple path under the device directory" is the unstable naming
`RSC-26` exists to eliminate, and this is the fifth document that stated it*; no
whitespace, CR, LF, or NUL in any config field of the generated installer configuration; a RAID
level from the supported set when software RAID is enabled. Drives appear in that configuration
as resolved paths; `layout.drives[].identifier` is a lookup input
(`SEC-13`, `RSC-26`, `RSC-27`, `RSC-46`).

*Amended 2026-10-22 (`pv-6p8`, panels r61–r61f; owner decision 2026-10-22): scoped the config-field
restriction to the generated installer configuration and added lookup pointers.*

**RSC-24** Supported archive formats and their canonical extensions MUST be declared, and
the downloaded file MUST be given the extension matching the declared format — installers
routinely dispatch on it.

**RSC-25** The digest MUST be verified after download and *before* the installer runs.
This path is safe: nothing has been written to the target disk yet.

## Raw-disk installation

**RSC-26** **AMENDED — naming a device is not enough, because the name is not stable.** The
target block device MUST be named explicitly by the caller and the engine MUST NOT guess one.
**But `/dev/sda` is an ordering artefact that can differ across boots, between the rescue
environment and the installed system, and after any hardware change** — so a caller that reads an
inventory today and installs tomorrow can name a device that has since become a different disk.
On a two-disk machine that is the customer's data, destroyed, with every requirement in this
document satisfied.

**The target MUST therefore be bound to identity, not to a name:**

- **`RSC-38` makes rescue inventory its own operation** returning the block-device
  inventory with **a stable identifier where a disk has one** — serial and WWN — plus an opaque
  `inventory_fingerprint` over the whole device set. Every disk reported by the rescue environment
  MUST remain in the inventory and in the fingerprint, including a disk with no identifier.
- **An install request MUST carry both** the chosen device's stable identifier and the
  `inventory_fingerprint` it was chosen from (`WIR-20`).
- **The worker MUST re-read the inventory immediately before any disk I/O** and abort with
  `integrity` — before writing a single byte — if the fingerprint differs, if the named identifier
  is absent, or if the inventory fails to parse (`RSC-34` keeps the raw capture).

`RSC-27`'s path validation still applies to whatever device path the identifier resolves to at
write time. **The identifier is authoritative; the path is derived.**

**An identifier that does not resolve to exactly one device MUST abort `integrity` before any
write.** Zero matches is the stale-inventory case; **more than one is the dangerous case** —
duplicate or empty serials are real on consumer and virtualised disks, and "pick the first" there
is the same coin-flip over which disk gets destroyed that naming `/dev/sda` was. The driver MUST
prefer WWN where the provider exposes it and MUST omit the `raw_disk` and `rootfs_via_rescue`
strategies from an offer's `install_strategies` where no per-device unique identifier is available
at all for that offer. This is a static per-offer declaration from provider facts; rescue inventory
(`RSC-38`) is available only after purchase, on one machine, and cannot supply it. `WIR-30` says
"`install_strategies` is the offer's subset of `DOM-13`'s strategies, and it gates them".
This omission does not make the offer unsellable. If a machine bought under a listed strategy has rescue inventory that
shows no unique identifier, that machine meets the abort this paragraph opens with.

**This binds every strategy that names a disk, not only `raw_disk`, and the validation is
identical**: resolve each `layout.drives[].identifier` against a freshly re-read inventory, match
exactly one device, and abort `integrity` before any write on zero or multiple matches
(`WIR-20`). `RSC-22`'s installer layout
carries a `drives` list, and those are device names with exactly the same instability — a rootfs
install that partitions `/dev/sda` after the ordering shifted destroys the same customer data, and
scoping the rule to raw-disk would have left the launch product's primary install path on the
unstable identifier. Every caller-supplied disk reference MUST be a stable identifier checked
against the same `inventory_fingerprint`.

*Amended 2026-10-22 (`pv-6p8`, panels r61–r61f; owner decision 2026-10-22): qualified identifier
availability and retained disks without identifiers in the inventory and fingerprint.*

*Amended 2026-10-21 (`pv-pj0`): replaced "declare an offer unsellable" with per-offer
strategy omission, which does not make the offer unsellable.*

**RSC-38** **AMENDED 2026-08-31 — renamed from *preflight*. Rescue inventory is a first-class
operation, read-only about the disk and about nothing else.** It boots rescue, collects the
`RSC-33` report, and returns it without writing anything. It exists because the previous design
gave a caller no way to see the inventory *before* committing to a destructive write — the
information arrived attached to the result of the operation that had already destroyed the disk.
It MUST be free of side effects beyond entering and exiting rescue, and its report MUST carry the
same `inventory_fingerprint` an install will be checked against.

**The old name was the defect.** "Preflight" reads as harmless, and it is read-only about the
*disk* only: entering rescue means rebooting the machine into another operating system (`PRV-15`),
and `PRV-22` makes the exit *always* ambiguous, so a failure can strand a customer's machine there
with nothing serving. `OPS-11` already has to classify it with `install` rather than `refresh` and
say why, four documents away from the name that caused the confusion. `CONTEXT.md` bans the word.
*The same word also means the CORS `OPTIONS` request in `WIR-4a` — it was ambiguous inside a single
document before it was ambiguous about danger.*

**RSC-46** **Identifier normalization and the fingerprint's canonical form.** Here ASCII whitespace means exactly U+0009, U+000A, U+000B, U+000C, U+000D and U+0020;
trimming removes only a maximal prefix and suffix of those code points, never interior
characters or any other code point. This definition applies to normalization and to
trimming the as-read wire values in this requirement.
Before comparison,
an identifier — a caller's `target.identifier`, a `layout.drives[].identifier`, or a value read
from the inventory — is normalized in this order: trim ASCII whitespace, ASCII-lowercase, then
strip exactly one leading `0x`. A value that is empty after normalization is absent and matches
nothing. Matching uses the normalized values and tries the WWN first, then the serial; a WWN
match and a serial match naming different devices aborts `integrity` before any write (`RSC-26`).
Each device on the wire carries `identifier`, `wwn` and `serial`. The `wwn` and `serial` values
are the strings as read, trimmed of ASCII whitespace, or `null` where normalization leaves
nothing. The `identifier` is byte-equal to `wwn` if that is non-null, else `serial`, else `null`.
The `inventory_fingerprint` is SHA-256 over the RFC 8785 canonical JSON of the device list, each
element exactly `{wwn, serial, size_bytes}` using normalized values and `null` where a value is
absent. The list is sorted by each element's RFC 8785 serialization, compared as UTF-8 byte
strings. Identical elements are kept, one per device. Device paths are excluded, because they
are the unstable part. On the wire the fingerprint is 64 lowercase hex characters.
(`WIR-20`, `WIR-10b`)

*Amended 2026-10-22 (`pv-6p8`, panels r61–r61f; owner decision 2026-10-22): made normalization
ordered, excluded empty values from matching, specified the as-read wire fields and sorted
canonical fingerprint elements while preserving multiplicity.*

**RSC-27** The target MUST be validated as a simple path under the device directory, and
the remote script MUST additionally verify at runtime that it is a block device.

**RSC-28** The stream MUST be digested while it is decompressed and written, so the image
is read once. **AMENDED 2026-09-08 — what is digested.** The `sha256` is over the bytes as
fetched from `source.url`, before decompression, for every strategy; `RSC-39` says the same for
the catalogue import.

**RSC-29** **Digest verification for this strategy completes only after data has begun
overwriting the target disk.** This is inherent to single-pass streaming and MUST be
documented in the API. A mismatch leaves the disk partially or wholly overwritten; the
operation MUST fail with an `integrity` error and route to reconciliation (`OPS-11`).

**RSC-30** Because of `RSC-29`, the deployment MUST host custom images on controlled,
immutable storage — defined (`F18`) as storage where the bytes behind a URL cannot change after
the digest is computed: a content-addressed store, or object storage with versioning or object
lock where the URL pins the version. A mutable path behind a signed URL fails this even though
the URL is signed. The caller SHOULD verify the digest independently before
submitting. An implementation MAY offer a two-pass mode (download to scratch, verify,
then write) for hosts with sufficient scratch space, and if it does, that mode SHOULD be
the default.

**RSC-31** **AMENDED.** Optional post-write growth applies to the **final** partition and is
requested by the boolean `grow_partition` (`WIR-20`). *The withdrawn one-based-index form has no
wire representation and never had one; growing anything but the last partition is not a thing the
installer can do.*
It MUST be best-effort and MUST NOT fail the operation if the growth tool is absent.

**RSC-32** After writing, buffers MUST be flushed and the partition table re-read before
any post-install step runs.

## The inventory report

**RSC-33** Before writing anything, the engine MUST collect a machine-readable inventory
report — at minimum the block-device inventory (path, size, type, model, serial, WWN)
and whether the firmware is UEFI — and MUST attach it to the operation result. This is
the record that tells an operator afterwards which disk was actually overwritten.

**This is an obligation of the rescue engine and reaches only the strategies that enter rescue**
(`rootfs_via_rescue`, `raw_disk`, and `RSC-38`'s inventory pass). `provider_native` and
`provider_catalogue` boot nothing and read no disk, so they produce no report and their operation
result is empty (`WIR-10b`). *Scoped explicitly 2026-09-02: read unscoped it made a result field
mandatory on two strategies that cannot produce one, which `WIR-10b` had duly copied.*

*Amended 2026-10-22 (`pv-6p8`, panels r61–r61f; owner decision 2026-10-22): replaced the minimum
(name, path, size, type, model, serial) with (path, size, type, model, serial, WWN).*

**RSC-34** An inventory report that fails to parse MUST be captured raw rather than
discarded.

## Timeouts

**RSC-35** Three timeouts MUST be configurable and MUST be validated at startup: boot
(waiting for rescue SSH), command (a single remote command), and poll interval. They are
deployment parameters (`OVR-19`). Sensible defaults: 10 minutes, 90 minutes, 5 seconds.

**RSC-36** The command timeout must accommodate a full image write over the provider's
network. It is normal for it to be an order of magnitude larger than the boot timeout.

## Catalogue installation

`DOM-28`'s second install feature. No rescue system is entered and the rescue engine above is not
involved: the caller's image is imported into the operator's private catalogue at the provider, and
the provider builds the machine from its own converted copy. `ADR-0013` records the decision and
what was rejected.

**RSC-39** **The operator re-hosts the image and verifies it in transit.** The provider fetches from
a URL rather than accepting an upload, so something must serve the bytes. provisiond MUST fetch the
caller's image, verify its `sha256` **as it streams** — over the bytes as fetched from
`source.url`, before any decompression (`RSC-28`) — store it in operator-controlled immutable
storage (`RSC-30`), and give the provider a URL to that copy. The caller's own URL MUST NOT be
passed to the provider.

**This fetch is bounded by `RSC-44`**, which validates every address the caller's URL resolves to,
and by `SEC-19`'s allowlist, which is a **MUST** on this path with an empty list meaning *no
catalogue install* rather than *any host* — that requirement's fail-open default was written when
every image fetch happened on the rescue host, and this path reverses who the client is.

Two reasons, and only one of them is about the provider. A caller's signed URL is a credential
(`SEC-21`), and handing it to a third party with no documented retention behaviour discloses it.
And **without the re-host this path verifies nothing at all** — the provider fetches and converts
the bytes and exposes no checksum field, so "integrity" would mean only that the provider fetched
something.

*The cost is real and is accepted: the control plane is in the data path for the size of the image,
which `RSC-1` was written to prevent. That prohibition is narrowed rather than broken.*

**RSC-44** **Where *provisiond itself* fetches a caller-supplied URL — today exactly `RSC-39`'s
catalogue re-host, and any fetch a later requirement adds inside this process — every address that
URL resolves to MUST be validated before a byte is sent to it, and again after every redirect.**
`RSC-39` makes provisiond fetch an anonymous
stranger's URL, inside the process that holds every provider credential and root on every customer
machine — which is a server-side request forgery primitive in the worst place this system has.
`RSC-40` puts hostile-input handling there deliberately and bounds it by refusing to *parse* the
bytes; nothing bounded where they are fetched **from**. `SEC-19`'s host allowlist is the only other
control and **was** optional and fail-open until `SEC-19`'s amendment of the same day made it a MUST
on this path, so on the default deployment as it stood `https://169.254.169.254/…`
or `https://127.0.0.1:8080/…` was a legal image URL.

- **Resolve first, then check every resolved address** — both families, every A and AAAA record.
  The fetch MUST be refused where any of them is loopback, link-local (`169.254.0.0/16`,
  `fe80::/10`), private (`10/8`, `172.16/12`, `192.168/16`, `fc00::/7`), carrier-grade NAT
  (`100.64/10`), multicast, broadcast, unspecified, or an IPv4-mapped or IPv4-compatible IPv6
  address wrapping any of those. A deployment MUST be able to add ranges — its own metadata service,
  its own management network — and MUST NOT be able to remove the list.
- **Connect to the address that was validated**, pinning it for the connection, or re-validate at
  connect time. Otherwise the name is resolved twice and the second answer is the attacker's: DNS
  rebinding defeats a check performed only on the first lookup.
- **Re-validate after every redirect, and cap the redirect count.** A redirect to a public host that
  then answers `302` to `http://169.254.169.254/` satisfies every rule this set had before today.
- **Re-check `SEC-19`'s host allowlist on every hop, against the redirect target's own name.**
  *Added 2026-09-04, and it is a different control from the bullets above rather than a restatement
  of them.* Those validate resolved **addresses**; an allowlisted `images.example.com` answering
  `302` to `https://images.attacker.example/` sends provisiond to a name nobody allowed, at an
  address that is public, routable and entirely ordinary — so every address class passes, the scheme
  is held, and the fetch proceeds. The allowlist was checked once, at request time, against a URL
  the attacker was free to abandon on the first hop. A redirect whose target is outside the list
  MUST be refused, exactly as the original URL would have been.
- **Hold the scheme across every hop**: `https` only, or `http` where a deployment has explicitly
  enabled it (`SEC-18`), refused on redirect as well as on the original URL. *`RSC-17` states that
  rule for the **rescue host's** fetch tool and binds nothing here — it sits under remote command
  transport and governs a shell running on the customer's machine — so this path had no
  scheme rule across hops at all, and citing `RSC-17` for it was citing a requirement about a
  different program.*
- **Refuse with `invalid_request`** (`DOM-17`), and **never report why in a way that describes the
  target**. The response body MUST
  NOT reach the caller and the error MUST NOT carry the resolved address, the status or the response
  size — those turn a refused fetch into a port scanner with an oracle. *The kind is named because
  `API-24` forbids a handler choosing one, and a refusal with no kind is the defect this same review
  fixed for `SEC-39` by minting `ceiling_exceeded`. `invalid_request` rather than a new kind: the
  URL genuinely is one the caller may not supply, the caller's remedy is to send a different one,
  and `retryable` is `false`.*

**This is a bounded fetch, so bounding it is cheap.** The alternative considered was isolating the
fetcher in a process with no credential — which is stronger and is what a deployment SHOULD do where
it can, since it also bounds the parser-shaped hazards `RSC-40` refuses to create. It is not
mandated because `ADR-0001` chose one deployable and a second process is a second deployment shape
the rest of this set does not model; the address validation is required unconditionally either way.

**The rescue strategies are outside this requirement, and the reason is narrower than "it is the
customer's own machine".** `RSC-1` has the **rescue host** fetch the image, so the client is a
machine the caller has already paid for and is already root on — but that machine sits in the
*operator's* provider account (`DOM-3`), where `169.254.169.254` is the operator's metadata service
and the neighbours are other tenants' servers. **That is `07-security-requirements.md`'s primary
threat, not a bystander**, and it is bounded by different controls than this one: the rescue host
runs the caller's chosen OS moments later and can reach whatever that OS can reach, so an
address filter on its `curl` protects nothing an install does not immediately undo. What actually
bounds it is `SEC-41`'s account-level segregation and `SEC-43`'s distribution across accounts.
*Amended 2026-12-12 (`ADR-0049`): in `OVR-20`'s pilot there are no other tenants' servers to
reach, and `SEC-43`'s distribution does not apply while its exception lasts.*
*Recorded rather than asserted, because the obvious sentence — "it only reaches the customer's own
machine" — is false, and a reviewer who believes it will not go looking for the control that is
really doing the work.*

**RSC-40** **provisiond measures a caller's image and MUST NOT interpret it.** It counts the bytes
and hashes them. It MUST NOT parse the content — not the partition table, not the image format, not
the filesystem — and whatever the caller declares about the bytes is taken on trust exactly as
`WIR-20` already takes it on every other path. *On the catalogue variant that is `compression`
alone: `format` belongs to the `rootfs_tarball` source, and this path's source is `raw_disk`
(`DOM-13`, `WIR-20`). Naming a field the body cannot carry is how a conformance item ends up
testing a value no request can supply.*

**A maximum image size MUST be declared per offer and enforced against the stream**, aborting the
transfer when exceeded. That is the one check available without interpretation, and it doubles as a
bound: without it an unauthenticated-adjacent caller can make the operator stream arbitrary bytes.

**The prohibition is the load-bearing half, so the reason is recorded.** A parser for
caller-supplied binary is a parser for hostile input from an anonymous stranger, and it would run
inside the process that holds every provider credential and root on every customer machine —
`OVR-10a` calls that process's boundary the only structural defence left. Image-format parsers have
a long history of exactly this class of vulnerability. *Written down because the next reviewer will
propose a cheap magic-byte check, and this is why it was refused.*

**RSC-41** **The import happens with the operation yielded, and is bounded.** The import touches
no machine; only the switch-over does. So the operation MUST import and poll the provider to a
usable state while **yielded** (`OPS-8`'s `yielded_at`), and hold the machine only for the rebuild
and the cleanup — the one exception `OPS-8` admits, and it is admitted *there* (amended
2026-09-02) rather than asserted here. *Naming itself a narrowing did not make it one: `OPS-8`
said "for its duration" without qualification, so the two requirements were a straight
contradiction and the winner was whichever a builder read second.* On re-acquiring the machine
the operation MUST re-validate before the rebuild (`OPS-23`): an exposure-reducing cancellation
holding the machine during the import is the behaviour this narrowing exists to permit, so the
machine may be gone by the time the import finishes.

**A maximum import wait MUST be stated**, past which the operation aborts and the imported image is
deleted.

Three things go wrong without this, and the third is the expensive one. The caller's existing
machine is held and idle while still billing. An exposure-reducing cancellation queues behind it
(`OPS-8` defers with a short delay rather than waits, so it simply does not run). And `PRV-13b`
puts the deployment's worst-case operation hold inside `wind_down_cost`, which sizes the reserve
on **every machine in the fleet** — so an unbounded provider queue on one driver would raise the
commitment every customer must post before buying anything.

**RSC-42** **Both copies of the image are purged when the operation stops being live** — the
operator's re-hosted copy and the provider's imported one — on entry to any settled state **and on
entry to `needs_reconciliation`**, exactly as `OPS-2` purges the request payload. This is
`ADR-0005` applied to a new object rather than a new rule invented for one, which is the move
`STO-42` made for abuse statements.

A fresh copy arrives only by the caller sending a fresh install. **The provider-side copy is
deleted by a call that may fail or be lost**, so the import MUST carry the operation's correlator as a
provider-side tag and `OPS-32`'s account sweep MUST delete any image whose operation has settled or
vanished. An orphan is not merely a storage charge: it is a copy of a customer's operating system
left in the operator's account after the deployment undertook to destroy it.

**RSC-43** **A catalogue install settles on the provider's report, and provisiond makes no claim
about the machine.** `succeeded` means the provider completed the build. It does **not** mean the
machine booted, is reachable, or works.

**provisiond MUST NOT probe the machine to decide.** A caller's image may legitimately ship no SSH
daemon at all — a database appliance, a game server, a mesh node — so requiring one in order to call
an install successful would be the lowest-common-denominator reduction `OVR-1` forbids. Verifying
the machine is the customer's check.

**What the deployment owes instead is disclosure.** The offer MUST carry the provider's guest-image
requirements as prose the caller can relay to whoever built the image (`WIR-30`), and the machine
MUST record that provisiond did not verify these bytes (`DOM-29`). An image that fails those
requirements produces a machine that is running, billing, draining runway and unreachable, with no
rescue path on this provider to fix it — and the customer's only remedy is delete. *That is a
residual disclosed rather than solved, in the manner of `RSC-29`.*

## The installation inside a create

**RSC-47** **The installation that a create includes (`OPS-52`) uses the rescue path, and the caller has no
part in its trust** (*added 2027-01-01, `ADR-0066`*). The system MUST be the one the offer declared when the
create was accepted. A create whose `image` is neither null nor that identifier MUST be refused at
admission with `invalid_request` naming `/image`, before any commitment (`API-13`). The session follows `RSC-10`, and only keys or fingerprints that the driver published pin it: a create
carries no `trust` object, so without them `RSC-3`'s last row applies, "Abort with an `integrity` error".
`RSC-12` and `RSC-13` hold, with the create's `ssh_public_keys` as the installed keys.

**The create's `user_data` MUST reach the first boot byte for byte**, as a local cloud-init seed in the
installed system, readable by root alone, with an instance identifier that stays the same over restarts.
cloud-init MUST be present, MUST read no other source, and MUST leave the installer's network
configuration alone. The text may hold a secret: it MUST travel on the connection's standard input, and
MUST NOT appear in a command line, a log, an error or evidence. The copy outside the seed MUST be removed
before the restart.

**The installer's exit is not evidence that the seed is there.** Before the restart the engine MUST read
back, from the installed disk, a mark written by the last step of the work and the digest of the seed. A
missing mark or another digest is a failed attempt.

**The start is observed from outside, and the engine MUST NOT log in to the installed system.** It is
observed when the provider reports the rescue activation consumed or ended and the SSH port then answers
with a host key that is none of the rescue session's. The key that the installer wrote MUST NOT be expected: the
first boot may replace it. No such answer within the boot timeout (`RSC-35`) is a failed attempt.

**The installed system MUST start with a right clock.** The engine compares the rescue system's clock with
the database's, which decides `ready_by` (`OPS-53`) and which the operator MUST keep synchronised with a
public time source; a difference of more than ten seconds is a failed attempt. The clock so checked MUST be written to the hardware clock in UTC before the restart,
whatever the installer did, because a first-boot text may act on the time before any
synchronisation (*added 2027-01-01, `ADR-0067`*).

A `user_data` that closes the SSH port can make the create fail, if it does so before the answer is seen.
The offer's `guest_requirements` MUST say so (`WIR-30`).

## Reaching the machine at all

**RSC-45** **A driver MUST NOT assume a newly ordered machine has an IPv4 address, and MUST declare
which address family its rescue path uses.** A Hetzner Robot order carries **no IPv4 address unless
one is bought**: the API states that "If you do not specify the parameter, the server will be
ordered without an IPv4 address by default", and `addon[]=primary_ipv4` is separately priced. Two
auction orders placed on 2026-09-04 were delivered with `server_ip: null`. **[observed 2026-09-04]**

Everything in this document reaches the machine over SSH and pins its host key, and nothing in it
states which address family that connection uses. A deployment whose control plane has no IPv6 path
cannot reach a default-ordered Robot machine **at all** — and it discovers this after the money is
spent, on a machine that exists, bills, and drains runway exactly as `RSC-43`'s unreachable case
does, for a different reason and with the same remedy.

A driver MUST therefore either order the address addon and carry its cost into the offer's price, or
declare that its rescue path is IPv6-capable and that the deployment running it must be too. The
choice is declared in the descriptor's `rescue_address_family` (`PRV-44`); what MUST NOT happen is
a machine bought before anyone established it could be reached.
