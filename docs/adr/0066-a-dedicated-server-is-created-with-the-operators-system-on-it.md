# A dedicated server is created with the operator's system on it

**Status:** accepted specification amendment (2027-01-01). `OPS-52` owns the create and `RSC-47` the
installation. Amends `ADR-0005` and `ADR-0059` by one exception each. Relates to `ADR-0035`, `ADR-0040` and `ADR-0041`, and
changes none of them.

## Context

Hetzner Robot's auction sells machines that start into the rescue system. The published reference shows
`"dist": ["Rescue system"]` for its auction products, and the order has no field for a first-boot text. A
create that ended at delivery would hand over a machine without an operating system, and the `image` and
`user_data` that `WIR-17` accepted would have no effect.

`install` does not fill the gap. It is a request of its own, it brings the caller's image, and it comes
after the machine is the customer's. A customer of a virtual machine sends one request and gets a running
system that read its `user_data`. A customer of a dedicated server should too.

Three facts about the provider's installer, read in its public source on 2027-01-01 (commit `65350f6`):

- It runs one script inside the new system before the first boot.
- It logs a failure of that script and goes on, so its exit does not prove that the script worked.
- It does not mention cloud-init.

## Decision

- **Where the offer says so, the create includes the installation.** It is one operation, and it succeeds
  when the installed system was started, not when the provider delivered the machine.
- **The system is the operator's.** A caller's own image stays with `install`.
- **The path is the rescue path as it stands:** one key for this operation, the pins of `ADR-0041`, and no
  first-use trust.
- **`user_data` reaches the first boot unchanged,** as a local cloud-init seed that our script writes. The
  script installs cloud-init where it is missing, and leaves the network and the login keys to the installer.
- **The engine reads the result and does not believe the exit.** Before the restart it reads back a mark that
  the script writes last, and the digest of the seed.
- **The start is observed from outside:** the rescue activation is consumed, and the SSH port answers with a
  host key that is none of the rescue system's. The engine does not log in to the installed system.
- **An order whose installation is unfinished is an order in progress.** Everything `OPS-33` says of one
  holds. One pass of the engine does the installation, before and after a restart alike, from a recorded
  step.
- **What the installation needs of the request is kept until the create settles.** `ADR-0005` purges a
  request when its operation becomes unresolved, and a dedicated order is unresolved while the provider
  delivers it. This create alone keeps its hostname, its public keys and its `user_data` longer, in a column
  of its own, until it settles or its commitment is released. `STO-9` owns the exception.
- **A failed installation is repeated once, from the start.** Until the create settles nobody but the
  operator had the machine. After the second failure the server is cancelled, and once it is seen gone the
  create resolves `absent`, by the rule that exists for an order that landed and left nothing.
- **A server found after the commitment was released is cancelled and never attached.** It has no system, and
  nobody is paying for it.
- **The customer pays from success.** What the provider bills for delivery, installation and a failed machine
  is the operator's cost, and it counts against the operator's own limits while it lasts.

## Considered and rejected

- **The provider's own Linux installation (`POST /boot/{server-number}/linux`).** It takes a distribution, a
  language and keys. The first-boot text would need a login as root on the finished system, by a key that then
  has to be removed from the customer's machine.
- **Ending the create at delivery and installing with a second operation.** The customer would pay for a
  machine without a system, and a failure could separate the two.
- **Logging in to prove the start.** It would need the operator's key on the customer's machine.
- **Taking the host key that the installer wrote as the expected one.** cloud-init makes new host keys at the
  first boot.
- **Taking a silent machine as started.** A server that does not come back from its restart is the most likely
  hardware fault, and the customer would pay for it.
- **Purging the request as for every other create.** A server that takes more than a moment to deliver, or
  one restart of the engine, would leave a machine that can only be thrown away.
- **Repeating the installation until it works.** Each attempt is billed time, and a broken disk does not mend.

## Consequences

- A `user_data` that closes the SSH port at the first boot can make the create fail. The offer says so before
  the purchase.
- A customer's first-boot text can stay in the store for as long as a delivery takes. The offer's terms say
  so.
- Such a create can take longer than an hour, and the provider states no limit for a delivery.
- The disks go back to the provider with the server. What the provider does with their content is not
  established here; the operator's terms say what is known before the first sale to anyone else.
- A virtual machine showed the script, the seed, the first boot and two later ones
  (`docs/verification/first-boot-seed-2027-01-01.md`). Not shown live: the delivered rescue system, the
  installer's run on real disks, and the start. `CNF-391` and `CNF-392` carry the cases.
