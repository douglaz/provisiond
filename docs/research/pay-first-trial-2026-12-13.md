# A pay-first provider, run once end to end (2026-12-13)

The facts `ADR-0050` and `PRV-51` rest on. One journey was run by hand against the open-source
LNVPS API at commit `4da5d8a2a28a7dd72567e1cc1ecbc0b2c4191d1b`
(`https://github.com/LNVPS/api`), unchanged, with libvirt/QEMU as the hypervisor, inside one
disposable virtual machine from which no traffic left during the run. Lightning ran on regtest, so
no unit carried value. No implementation of this set took part: the run tested the provider, not
provisiond.

## Observed

| Step | What the run showed |
|---|---|
| Order before payment | 17:04:22Z: the provider's order row existed with a placeholder MAC address and `desired_running 0`; its subscription was inactive with no expiry; no payment existed; the hypervisor held nothing |
| Automatic renewal | **On by default** for the new subscription. Turned off through the API, read back `false` through the API and `0` in the provider's database, and read again before the one invoice request |
| Invoice | Issued by the renewal call: regtest, 10,000 sat, expiry 600 s, no exchange rate (rate 1), tax 0 |
| Payment | One payment by hash: the payer's node reported it succeeded with a routing fee of 0; the provider's node reported the invoice settled 1 s after creation; the provider's API marked the payment paid at 17:04:29Z |
| Provisioning | The guest was running and answered SSH at 17:04:52Z |
| Delete | 17:04:54Z: guest, disk, seed volume and network port gone; the provider's rows marked deleted. Left behind: the per-machine hypervisor firewall filter (not billable) and the cached OS image (a shared cache) |
| Credit on delete | Unused paid time returned as **account credit** of 9,999,902 msat, not as a refund |
| Request signing | NIP-98 signed requests were accepted without a payload tag or nonce |

## Read from the source at the same commit, not run

- No native idempotency key on the order request.
- The renewal call can itself create a purchase, and a pending payment can be reused, so the call
  is never repeated automatically.
- An order never paid is swept by the provider after about one hour.
- After expiry the provider stops the guest, then deletes it after an age-based grace.

## Not exercised

Lost replies, crashes and restarts, an invoice that expires unpaid, a paid order whose machine is
never delivered, the signing replay window, and anything about a hosted service's prices, terms or
configuration.
