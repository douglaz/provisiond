# The first boot of an installed system, in a virtual machine (2027-01-01)

Evidence for `ADR-0066` and `RSC-47`. Free and local: no provider was called and no server was ordered.

## What was run

Two virtual machines in turn on one disk. The first stood for the rescue system. The disk held Ubuntu 24.04
from the distributor's minimal image, from which cloud-init, its configuration and the network configuration
had been removed; a fixed network, the customer's key and fresh host keys were written in their place, as the
installer leaves them. The post-install script then ran in a chroot. The second machine booted that disk three
times, with no metadata service and no configuration drive.

The script installed cloud-init from the distribution, wrote `user-data` and `meta-data` (mode 0600, owner
root) in `/var/lib/cloud/seed/nocloud/` (mode 0700), and wrote this configuration:

```yaml
datasource_list: [NoCloud]
network: {config: disabled}
disable_root: false
users: []
```

It then removed its own copy of the text and wrote its mark last. It took 15 seconds.

## What was seen

| Case | Result |
|---|---|
| First boot | Source `DataSourceNoCloud [seed=/var/lib/cloud/seed/nocloud]`; status `done` with no warning; `bootcmd`, `write_files` and `runcmd` took effect once |
| The text | The stored copy had the digest of the text that was sent; it was in no file under `/var/log` |
| Network and login | The installer's network file was unchanged and alone; root's key worked; no other user existed |
| Host keys | cloud-init replaced the installer's host keys at the first boot |
| Later boots, seed deleted, text with `manual_cache_clean: true` | Same instance, same host key; `bootcmd` ran again as it does on every boot, `runcmd` did not. cloud-init reports `degraded done`, because its schema does not list that key |
| Later boots, seed deleted, text without it | cloud-init reports `error`, "No instance datasource found"; `runcmd` did not run again; the host key, the network and the login stayed |

## What this does not show

The provider's rescue system and its installer were not used, nor a real disk, a real network card, or the
time a dedicated server needs to start. The restart out of a rescue session was not exercised.
