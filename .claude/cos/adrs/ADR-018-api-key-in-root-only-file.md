# ADR-018: Store the TrueNAS API Key in a Root-Only File

**Date**: 2026-12-29
**Status**: Accepted
**Deciders**: Kevin Adams
**Issue**: [#341](https://github.com/TheGrandWazoo/freenas-proxmox/issues/341)
**Release**: v4.4.0

## Context

A key entered in the web UI or with `pvesm add` is saved in plain text as
`truenas_api_key` in `/etc/pve/storage.cfg`. That exposes it in two ways:

- The file is readable by the `www-data` group, which `pveproxy` runs as.
- `GET /storage` returns every property of a storage to any user with
  `Datastore.Audit` **or** `Datastore.AllocateSpace` on it (checked in
  `PVE/API2/Storage/Config.pm`, PVE 9.3.1). A user who may only create disks
  can therefore read a key that may give full control of the NAS.

ADR-005 says `storage.cfg` is only readable by root. That is not correct.

Since v3.0 the plugin has preferred `/etc/pve/priv/truenas-<storeid>.key`
(#261), which only root can read, but users have to create it by hand.

PVE has a mechanism for this. A property listed in `sensitive-properties` is
taken out of the request before the configuration is written, and handed to
`on_add_hook` / `on_update_hook_full`. The PBS, CIFS and ESXi plugins use it.
All daemons that run plugin code (`pvedaemon`, `pvestatd`, the HA services,
`pvescheduler`) run as root, so they can read the file.

## Decision

Both plugins declare `truenas_api_key` as sensitive and keep it in the
existing file, `/etc/pve/priv/truenas-<storeid>.key`. The multipath plugin
inherits this. Storage IDs are unique, so two storages never share a file.

### Adding, changing and removing a storage

| Action | Result |
|---|---|
| Add with a key | The key is written to the file. An older file for that storage ID is replaced, with a warning. |
| Add without a key, file exists | The file is used as it is. |
| Add without a key, no file | Refused, with a message naming both options. |
| Change the key | The new key is written to the file, and any copy in `storage.cfg` is removed. |
| Clear the key (`--truenas_api_key ""` or `--delete truenas_api_key`) | Only the `storage.cfg` copy is removed. With no file, that copy is moved to the file first. Refused if no key would be left. |
| Remove the storage | The file is removed. |

Three rules protect a file that the user created:

1. **Clearing the key never deletes the file.** PVE's own plugins do delete
   it. Our documentation has told users to create the file and then run
   `pvesm set <storeid> --truenas_api_key ""`, so following PVE here would
   destroy the only copy of their key.
2. **A submitted key equal to the one in `storage.cfg` is not a new key.**
   Our edit dialog loads the stored key and sends it back on every save. If a
   file exists, it wins, as it does today.
3. **A failed add does not delete a file it did not write.** PVE calls
   `on_delete_hook` to clean up when the first activation fails.

### Existing storages

A key in `storage.cfg` keeps working, with no deadline. It moves to the file
the next time the storage is changed in any way, or on request with
`pvesm set <storeid> --truenas_api_key ""`.

Upgrading the package does not move it, and neither do the background
daemons. The plugin logs one notice per process for a storage whose key is
still in `storage.cfg`.

Moving the key does not undo earlier exposure. The documentation will
recommend creating a new key in TrueNAS afterwards.

### Using a changed key

Today the key is cached per TrueNAS host until the daemon restarts, on every
node. Two storages on one host also share whichever key was read first.

The plugin will read the key each time it is needed (the file is small and
held in memory by the cluster filesystem) and cache connections per host
**and key**. A changed key then takes effect on all nodes without a restart.

### Web UI

The API key field may be left blank when adding a storage, so an existing
file can be used. The server refuses the request if there is no key at all.

## Consequences

**Positive**
- New keys no longer appear in `storage.cfg` or in API responses.
- The key can be changed without restarting PVE services.
- The file name and format stay the same, so existing files keep working.

**Negative**
- Tools that read `truenas_api_key` back from the API, such as Terraform,
  no longer see it and may report a difference.
- PVE 9 nodes at storage API 12 do not have `on_update_hook_full`, so the
  plugin cannot remove the old copy there. It warns, and the user runs
  `pvesm set <storeid> --delete truenas_api_key`.
- Versions before this one read the file too, but save a changed key in
  `storage.cfg`, where the file overrides it. After a downgrade, or while
  nodes run mixed versions, change the key from an upgraded node or edit the
  file. An older node also leaves the file behind when it removes a storage.

## Alternatives considered

1. **Move existing keys during the package upgrade.** It would change cluster
   configuration from a package script, on a cluster that may have no quorum
   or still be half upgraded. Rejected.
2. **Move existing keys from `pvestatd`.** Every node would try to rewrite
   `storage.cfg` from a status check. Rejected.
3. **Only move a key when a new one is entered.** Safe, but most keys would
   stay exposed for years. Rejected.
4. **Use PVE's `/etc/pve/priv/storage/<storeid>.pw`.** Matches CIFS, but
   breaks existing files and downgrades. Rejected.
5. **Keep the file manual and only improve the documentation.** The default
   stays insecure. Rejected.

## Verification needed before release

- Every row in the table and all three rules, as unit tests for both plugins.
- On the lab cluster: add, edit, change the key and remove, through the web
  UI and `pvesm`. Confirm that `GET /storage` no longer returns the key.
- A changed key taking effect on all four nodes without a restart, over REST
  and WebSocket.
- Two storages on one host with different keys.
- A downgrade to 4.3.0, and a cluster with mixed versions.

## Amendment (2026-12-31, v4.4.1, #347)

Rule 3 is extended: a failed add that **replaced** an existing key file puts
the old contents back, instead of deleting the file it wrote. v4.4.0 deleted
it, which lost the only copy of a working key when the new key was mistyped.

`activate_storage` now makes one uncached call with the storage's key, once
per key and process. Before, a cached per-host response let a wrong key pass,
so PVE never rolled back such an add.
