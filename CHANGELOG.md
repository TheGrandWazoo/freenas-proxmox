# Changelog

All notable changes to this project will be documented here.

Format follows [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).
Versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html) independent of Proxmox VE or TrueNAS versions.
See each [GitHub Release](https://github.com/TheGrandWazoo/truenas-proxmox/releases) for the specific Proxmox VE and TrueNAS versions supported.

---

## [Unreleased] — 4.4.3

Milestone: *v4.4.3*.

### Fixed
- **A failed reassign could leave the disk under the wrong name** (#349).
  Reassigning a disk (**Reassign Owner**, SCALE 25.10+) rolls back every step
  when one fails. The rollback assumed that a failed call had no effect. If
  TrueNAS renamed the zvol but the reply was lost, for example to a timeout,
  the zvol stayed under the new name while the source VM still used the old
  one. A lost reply when unmapping the source, or when creating the new
  extent, left the disk unmapped or an extra extent behind. The rollback now
  checks what TrueNAS has and undoes only what took effect.

### Verified
- 261 unit tests. The new lost-reply tests fail on the 4.4.2 code and pass
  with the fix.

---

## [4.4.2] — 2027-01-01

One fix to TrueNAS version detection. Milestone: *v4.4.2*.

### Fixed
- **A service could stay on REST after TrueNAS was briefly unreachable**
  (#352). The plugin detects the TrueNAS version once per service, to choose
  between REST and WebSocket. If that failed, for example because TrueNAS was
  restarting when `pvestatd` started, REST was used until the service
  restarted, even on SCALE 25.04+. That works today, but SCALE 26 removes
  REST. The plugin now tries again after 60 seconds, and logs a warning while
  it can't tell.

### Known limitation
- The version check itself uses REST, so it cannot yet work on a TrueNAS
  without REST (SCALE 26). That comes with SCALE 26 support.

### Verified
- 255 unit tests. The new retry tests fail on the 4.4.1 code and pass with the fix.
- On pve01 (PVE 9.3.1) with the dev build, all four storages stayed active,
  and CORE 13.0-U6.8, SCALE 25.10.6 and SCALE 25.04.2.6 were detected as
  before. Against a host that can't be reached, the plugin used REST, logged
  the warning, made no new request within 60 seconds, and checked again after.

---

## [4.4.1] — 2026-12-31

Fixes for v4.4.0's key handling. Upgrade before you add a storage whose key
file already exists. Milestone: *v4.4.1 — API key fixes*.

### Fixed
- **Adding a storage with a wrong key could delete its existing key file**
  (#347). If `/etc/pve/priv/truenas-<storeid>.key` already existed and the
  storage was added with a different key that did not work, v4.4.0 replaced
  the file and then deleted it when PVE undid the failed add. The old key is
  now put back.
- **A wrong key could be accepted when adding a storage in the web UI**
  (#347). Activation used a response cached per TrueNAS host, so in the
  long-running `pvedaemon` a wrong key passed, and the storage only failed
  later. Activation now checks the key once per key and process.
- A key file with a Windows line ending or leading spaces now works. A file
  that holds anything besides the key gives a clear error.

### Docs
- Links into the upgrade guide now work on github.com, not only on the
  GitHub Pages site. The docs no longer say that v4 runs on PVE 8, and
  `SECURITY.md` lists the supported versions again (#348).

### Verified
- 251 unit tests. The new ones fail on the 4.4.0 code and pass with the fix.
- On pve01 (PVE 9.3.1, SCALE 25.04 over WebSocket), a script called PVE's own
  storage API twice in one process, as `pvedaemon` does. On 4.4.0 it showed
  both bugs: the key file was deleted, and a wrong key was accepted. With the
  fix, every wrong key was refused and the key file was kept.
- Not tested live: CORE 13 over REST and a multipath storage. The unit tests
  cover both.

---

## [4.4.0] — 2026-12-30

API keys are kept in a file that only root can read, not in `storage.cfg`.
Existing storages keep working, but **you have to move their keys yourself**
if you don't want to wait until the next change to the storage: see
[Securing the API Token](README.md#securing-the-api-token-recommended-for-production).
Milestone: *v4.4.0 — API key in a root-only file*.

### Security
- **The API key is no longer saved in `/etc/pve/storage.cfg`** (#341,
  ADR-018). There, the Proxmox API shows it to every user who can audit the
  storage or allocate space on it. The plugin now saves it in
  `/etc/pve/priv/truenas-<storeid>.key`. A key that is still in `storage.cfg`
  moves there the next time the storage is changed, or with
  `pvesm set <storeid> --truenas_api_key ""`. Create a new key in TrueNAS
  afterwards, because others may have seen the old one.

### Changed
- A changed key takes effect on every node right away, without restarting
  services.
- The API key can be left blank when adding a storage if the key file exists.
  Without a key or a file, adding the storage is refused. Reload the web UI
  with Ctrl+Shift+R after upgrading: until then the browser may keep the old
  dialog, which still requires a key.
- Removing a storage also removes its key file.
- Terraform and other tools can no longer read the key back from the Proxmox
  API, and may report a difference.

### Fixed
- Two storages on the same TrueNAS host with different keys both used
  whichever key was read first.

### Verified
- 249 unit tests, 21 of them new. They cover adding, changing, clearing and
  removing a key on both storage types, on storage API 12 and 17.
- On all four lab nodes (PVE 9.3.1) with a dev build, 61 of 61 checks passed
  with temporary storages on SCALE 25.04 (WebSocket) and CORE 13 (REST):
  - the key is kept out of `storage.cfg` and out of `GET /storage`
  - a key still in `storage.cfg` moves to the file on the next change
  - a failed add keeps a key file the user created
  - a changed key is used at once by the services on every node
  - two storages on one host each use their own key
  - mixed versions and a downgrade to 4.3.0 behave as described above
- In the web UI on pve01, adding a storage with a blank key and an existing
  file, refusing one with neither, and editing without retyping the key all
  worked, after a browser reload.
- Not tested live: SCALE 25.10 and a multipath storage. Both use the same
  code as the storages that were tested.

---

## [4.3.0] — 2026-12-28

The "older storage API" warning is gone on PVE 9.3, and a storage can be
limited to VM disks or to saved VM states. No config changes are needed.
Milestone: *v4.3.0 — Storage API 17*.

### Added
- **Support for PVE storage API 17** (PVE 9.3, #336). The "is implementing
  an older storage API" warning is gone on PVE 9.3. Older PVE 9 nodes behave
  as before.
- **A storage can be limited to VM disks or to saved VM states** on PVE 9.3,
  with the content types `vm-vol` and `vm-state`. The default is still
  `images`, which allows both, so existing storages don't change. Upgrade
  every node before using them: a node with an older version skips such a
  storage completely.
- Field names, a display name and a masked API key for the dialog that
  PVE 9.3 generates if our own panel is not loaded.

### Changed
- On PVE 9.3, saved VM states (from a snapshot with RAM, or hibernation) are
  reported as `vm-state` instead of as VM disks. PVE then refuses to attach
  one to a VM as a disk.

### Fixed
- The docs said that key files in `/etc/pve/priv` are not copied between
  cluster nodes. They are, so you only create the file once. The advanced
  migration guide also gave a path that the plugin never reads. The right one
  is `/etc/pve/priv/truenas-<storeid>.key`.

### Verified
- On pve01 (PVE 9.3.1) with a dev build, the warning was gone, and storages
  and volumes were listed the same as with 4.2.1.
- The VM cycle passed 22/22 on each of the four lab storages (SCALE 25.10,
  SCALE 25.04 iSCSI and multipath, CORE 13). It now includes hibernation, and
  checks that a saved state is refused as a disk.
- With a temporary storage on SCALE 25.10, a `vm-vol` limit refused saved
  states and a `vm-state` limit refused disks. The same storage ran with only
  a key file. Nodes still on 4.2.1 skipped it, as described above.

---

## [4.2.1] — 2026-12-28

The TrueNAS panel now stays in the web UI when Proxmox VE is upgraded.
Install this version before, or together with, your next PVE upgrade.
Milestone: *v4.2.1 — Web UI panel survives PVE upgrades*.

### Fixed
- **The TrueNAS storage panel no longer disappears from the web UI after a
  Proxmox VE upgrade** (#335, ADR-017). A `pve-manager` upgrade replaces
  `index.html.tpl`, which removed the script tags both packages add to it. A
  dpkg trigger now puts them back, without restarting any service. If the
  panel is already gone, installing this version restores it.

### Changed
- **On PVE 9.3, both TrueNAS storage types are now listed under SAN in the
  Add Storage menu**, with a description, instead of under Other (#338). On
  earlier versions the menu is unchanged.
- If the plugin can't add its script tag to `index.html.tpl`, the install now
  logs a warning and continues. A missing file used to fail the install.

### Verified
- On pve01 (PVE 9.3.1) with a dev build, reinstalling `pve-manager` removed
  both script tags and the trigger put them back in the same `apt` run. The
  running VMs were not affected, and both storage panels opened in a browser.
- With the new UI script on pve01, both types were listed under SAN.
- CI now installs the built packages with real dpkg next to a fake
  `pve-manager` and upgrades it. It also tests the menu change.
- The VM cycle was not run for this release: the storage plugin code is the
  same as in 4.2.0, apart from the version number.

---

## [4.2.0] — 2026-12-27

PVE now shows the usage of the storage's own dataset, not the whole pool.
No config changes, but the numbers you see can change after upgrading.
Milestone: *v4.2.0 — status() reports the storage dataset*.

### Changed
- **The usage PVE shows for a TrueNAS storage is now the storage's own
  dataset, not the whole pool** (#318, ADR-016). `status()` used to report
  the pool root, so "used" counted every other dataset on the pool, and a
  quota or reservation on the storage's dataset was ignored. PVE then
  offered space that TrueNAS would refuse. It now reports the dataset the
  zvols live in, `truenas_pool` plus `/truenas_dataset` when set, the same
  way PVE's own ZFS plugins do. **What you will see after upgrading:**
  "used" drops if the pool holds other data. With a quota on the dataset,
  the total becomes the quota instead of the pool size. Without a quota,
  free space is the same as before. No configuration changes are needed.
  The error for a missing path is now `Storage dataset '<path>' not found`
  (was `Pool dataset '<pool>' not found`), and the full path must exist,
  not only the pool.

### Verified
- On pve01 with a dev build, `status()` was compared with 4.1.0 on all four
  lab storages (SCALE 25.10, SCALE 25.04 iSCSI and multipath, CORE 13), with
  no quotas set. Free space was identical, and "used" matched the storage's
  dataset.
- With a temporary 5 GiB quota on a test dataset (SCALE 25.10), the total was
  exactly the quota, before and after allocating a 1G volume. 4.1.0 reported
  the whole pool.
- A missing dataset gives the documented error on all three TrueNAS versions.
- The regular VM cycle passed 60/60 on all four lab storages. It ran before
  the last commit, which only changes error handling in `status()`.

---

## [4.1.0] — 2026-12-23

Reassign a disk to another VM, on TrueNAS SCALE 25.10+. No config changes.
Milestone: *v4.1.0 — Reassign disk*.

### Added
- **Reassign a disk to another VM** (#327): **Disk Action → Reassign Owner**
  and `qm disk move <vmid> <disk> --target-vmid <N>` now work on TrueNAS
  SCALE 25.10+, without copying data. The plugin removes the disk's iSCSI
  extent, renames the zvol (`pool.dataset.rename`), then maps a new extent on
  the target VM's target. It removes the source VM's target if that was its
  last disk. A failure at any step is undone in reverse. CORE, SCALE 24.10 and
  25.04 have no public rename call, so PVE keeps refusing there, as before
  ("Storage does not support moving of this disk to another VM"). Applies to
  `truenas-proxmox-multipath` as well: it flushes the disk's old multipath map
  first, because the new extent has a new WWID.

### Fixed
- **Multipath: a disk added to a running VM could stay invisible.** When the
  VM already had a session to its target, `activate_volume` logged in (session
  exists) but did not rescan, so the new LUN never appeared. It now rescans
  the target after login.

### Verified
- On pve01 (PVE 9.2.21) with a dev build, on SCALE 25.10.6, reassign passed
  20/20:
  - between stopped VMs, and onto a running VM, where it was hotplugged;
  - the VM's last disk, after which its target was removed;
  - and back to the first VM.
  Data markers written before each reassign were intact afterwards, and
  nothing was left on TrueNAS after destroy.
- On SCALE 25.04.2.6 and CORE 13.0-U6.8, reassign was refused with PVE's
  usual message, and neither the VM configs nor TrueNAS changed (8/8).
- The regular VM cycle passed 60/60 on all four lab storages, including
  hotplugging a disk into a running VM on multipath (25.04). A multipath
  reassign was not tested live: the lab has no multipath storage on 25.10.

---

## [4.0.7] — 2026-12-23

Fixes WebSocket replies over 64 KiB on SCALE 25.04+. No config changes.
Milestone: *v4.0.7 — WebSocket large replies*.

### Fixed
- **WebSocket replies over 64 KiB failed with "Payload is too big"** (#328).
  The WebSocket library's default limit is 64 KiB per message, and TrueNAS
  sends each reply as one message. The unfiltered iSCSI extent list passes
  that at about 140 extents on one TrueNAS host, after which every call that
  looks up a disk's extent failed on SCALE 25.04+. The limit is now 64 MiB.
  A message that is still refused now also drops the connection, because
  the library's parser is left partway through the stream. REST hosts (CORE,
  SCALE before 25.04) were not affected.

### Verified
- On pve01 (PVE 9.2.21), the branch module was loaded with `-I` against
  SCALE 25.10.6 and 25.04.2.6 over WebSocket. It passed 8/8, including
  `core.get_methods` replies of 3–4.5 MB. The installed 4.0.6-1 failed the
  same calls 4/4 with "Payload is too big".
- A dev build then passed the VM cycle 13/13 on SCALE 25.10 (WebSocket).

---

## [4.0.6] — 2026-12-22

Storage API 16: no more "older storage API" warning on PVE 9.2.21. No config
changes. Milestone: *v4.0.6 — Storage API 16*.

### Fixed
- **PVE warned "implementing an older storage API" on every command**
  (#308). The plugin declared a fixed storage API version 15, and
  `libpve-storage-perl` 9.1.12 (PVE 9.2.21) moved to version 16. `api()` now
  returns the node's own version, capped at 16, the highest one the plugin
  implements. On older PVE 9 nodes it returns their version, so they keep
  loading it. Below 12 (PVE 8) it returns 12, so PVE 8 still refuses the
  plugin, as before. Applies to the multipath package as well.

### Changed
- **Storage API 16 name/format helpers** (#308). `FORMAT_EXTENSION` is
  `{ raw => '' }` and `get_parsed_format()` takes the format from
  `parse_volname()`, as in PVE's own ZFS-over-iSCSI plugin. Our zvol names
  have no file extension. With the base versions, a base-class
  `volname_for_format()` would add `.raw` to them. No current code path is
  affected: the plugin's own `alloc_image` doesn't call it.
- **`volume_snapshot_info()` returns the documented `timestamp` key** (API 15
  documentation). `creation_time` is still returned. `volume_rollback_is_possible()`
  now sorts by `timestamp`.

### Verified
- On pve01 (PVE 9.2.21, `libpve-storage-perl` 9.1.13, APIVER 16), the branch
  module was first loaded against the real `PVE::Storage`. It loaded without
  warnings and `api()` returned 16 for both plugins. PVE's own
  `volname_for_format()` accepted every plugin volume name as raw and
  rejected qcow2 and `.raw` names. `pvesm status` printed no warning.
- A dev build then passed the VM cycle 84/84 on all four lab storages: SCALE
  25.04 (WebSocket, single-path and multipath), SCALE 25.10 (WebSocket) and
  CORE 13.0-U6.8 (REST). The cycle now includes snapshots. Both had
  `timestamp`, rolling back past a newer snapshot was refused, and rollback
  to the newest worked. No "older storage API" lines were logged.

---

## [4.0.5] — 2026-12-22

Lighter dataset queries on SCALE 25.10 and on every disk create, plus a
WebSocket re-login fix. No config changes. Milestone: *v4.0.5 — SCALE 25.10
dataset-walk fixes*.

### Fixed
- **A WebSocket connection that lost its login stayed cached, so every call
  failed until the daemon restarted** (#319). TrueNAS can end a connection's
  login while keeping the socket open. The #303 reuse check kept it:
  `pvestatd` uses the connection every ~10 s, so it is rarely idle long enough
  to be pinged, and on SCALE 25.10 `core.ping` answers even without a login.
  `pvestatd` then failed
  `status()` with `[ENOTAUTHENTICATED] Not authenticated` on every cycle.
  The storage showed as unavailable in the GUI for weeks on the lab
  cluster (about 17,000 log lines per node per day). On an `ENOTAUTHENTICATED`
  response, the plugin now drops the connection, logs in again and retries
  the call once. TrueNAS rejects such a call before running it, so writes
  are retried as well. Affects SCALE 25.04+ (WebSocket) only, including the
  multipath package.
- **Listing a storage's volumes read every zvol on every pool** (#317).
  `list_images` queried `/pool/dataset?type=VOLUME`. PVE calls it on every
  disk create (to pick a free name), as well as for the GUI content view,
  `pvesm list` and vzdump. It now fetches only the storage's zvol parent
  (`truenas_pool[/truenas_dataset]`) and its direct children. Over WebSocket
  it also asks for `volsize` only. The output is the same. Lab timings:
  SCALE 25.04 245 → 22 ms (7 zvols), CORE 13 1018 → 211 ms, SCALE 25.10
  34 → 24 ms. A missing parent dataset still gives an empty list.
- **`status()` still made SCALE 25.10 visit every dataset** (#316). On
  25.10, `pool.dataset.query` walks every dataset in every pool whenever it
  has a filter, even with `retrieve_children=false`, so the v4.0.4 fix (#310)
  only made the response smaller there. On SCALE 25.10+, `status()` now uses
  `zfs.resource.query` for the pool root (`used` and `available` only),
  which opens just that dataset. It falls back to the old query if TrueNAS
  reports that the method does not exist. On SCALE 25.04 it now also asks for
  only those two properties. REST (CORE, SCALE 24.10) is unchanged. The
  numbers are the same. Lab: SCALE 25.10 34 → 12 ms per call.

### Verified
- Each fix was tested as a dev build on pve01 (PVE 9.2.21) against all four
  lab storages: SCALE 25.04 (WebSocket, single-path and multipath), SCALE
  25.10 (WebSocket) and CORE 13.0-U6.8 (REST).
  - #319: after `auth.logout` on the cached connection, the next `status()`
    logged in again and succeeded (12/12, on 25.04 and 25.10).
  - #317: `list_images` output was identical to 4.0.4 on all four storages.
    The VM cycle (create, second disk, offline and online resize, start,
    destroy) passed 40/40.
  - #316: the VM cycle passed 52/52. A 10.5 h soak under normal `pvestatd`
    polling logged no plugin errors and no slow status updates. `pvesm status`
    numbers matched 4.0.4, and `pvestatd` memory matched nodes on 4.0.4.

---

## [4.0.4] — 2026-12-21

Lighter `status()` polling and quieter logs. No config changes. Milestone:
*v4.0.4 — status() polling efficiency*.

### Fixed
- **`status()` made TrueNAS build the whole dataset tree on every poll**
  (#310, reported in #309 by @esaudet). `pvestatd` calls `status()` every
  ~10 s on every node for every storage. Each call queried the pool root
  with all its children, which kept `middlewared` at 300–400 % CPU on a
  ~600-dataset pool with 8 nodes and timed out `alloc_image`. `status()` now
  queries `/pool/dataset/id/<pool>` with `extra.retrieve_children=false`.
  It still reports the pool root, so PVE shows the same numbers.
  - The WebSocket transport (SCALE 25.04+) dropped query options, so the
    option is now mapped onto the JSON-RPC query options. Without that, the
    fix would only have helped REST.
  - CORE 13 ignores the option (no change there). An `?id=` filter combined
    with the option makes CORE return `[]`, so the `/id/` form is the only
    one that is safe on every supported version.
  - Measured on the pool root response (small lab pools): SCALE 25.04 WS
    10.6 KB → 3.4 KB, 25.10 WS 14.2 KB → 3.5 KB. The saving grows with the
    number of datasets.
  - Known limit: on **SCALE 25.10** the middleware's `generic_query` still
    visits every dataset whenever the query filters by id. Only the response
    gets smaller there, not the server-side work. Fixed in v4.0.5 with
    `zfs.resource.query` (#316). `list_images` still lists every zvol on
    every pool (#317).
- **`activate_storage` logged "online" on every `pvestatd` cycle** (#312).
  That came to about 360 lines per storage per hour on every node (1,440/h
  on a node with 4 TrueNAS storages), which buried the plugin's real
  messages. The line is now logged once per process per storage, and again
  after `deactivate_storage`.

### Verified
- Dev builds of both fixes on pve01 (PVE 9.2.21): the full VM cycle
  (create, offline and online resize, start, destroy) passed on all four lab
  storages: SCALE 25.04 (WebSocket, single-path and multipath), SCALE 25.10
  (WebSocket) and CORE 13.0-U6.8 (REST). `pvesm status` numbers were
  unchanged. With the #312 build, each storage logged "online" once, then
  nothing for 5 minutes.

---

## [4.0.3] — 2026-10-14

WebSocket reliability. No config changes. Milestone: *v4.0.3 — WebSocket reliability*.

### Fixed
- **WebSocket calls failed after the connection sat idle in a PVE daemon**
  (#303). TrueNAS closes an idle WebSocket after 30–60 s (measured on SCALE
  25.04 and 25.10). Long-lived `pvedaemon` workers reused their cached
  connection after that and died with `closed unexpectedly during call
  'pool.dataset.query'`. That failed VM creates (once leaving a VM in
  `lock: create`), returned HTTP 500 on content listings, and made `status()`
  report SCALE storages as inactive at random. The CLI was unaffected
  because each `qm`/`pvesm` is a fresh process.
  - Before every reuse, a cached connection must have nothing pending on
    the socket, and if it has been idle for more than 10 s it must answer
    `core.ping` within 5 s. Otherwise the plugin reconnects. A ping takes
    2–4 ms, compared with 1–4 s for a reconnect and login.
  - Read-only calls (`*.query`, `*.config`) that still hit a closed socket
    reconnect and retry once. Writes are never retried.
  - The cached connection is also discarded after a call times out, after
    a failed write (SIGPIPE is ignored, so a reset peer shows up as a
    retryable "closed" error), and after a failed login, so a stale or
    unauthenticated socket is never reused.

### Verified
- Read-only idle probe on pve01: 4.0.2 fails after 60 s and 90 s of idle
  time on SCALE 25.04 and 25.10. A long-lived process with the fix ran
  `status` plus `list_images` every 45 s for 5 minutes against both hosts,
  14/14 OK.
- Retest of the final code (f8c2d4b) with 75 s idle gaps, so TrueNAS closed
  the connection before every round: 14/14 OK on SCALE 25.04.2.6 and 25.10.6.

## [4.0.2] — 2026-10-13

Volume lifecycle fixes. Every change is backward compatible and `storage.cfg` is unchanged.
Milestone: *v4.0.2 — Volume lifecycle fixes*.

### Added
- **Disk resize** (`volume_resize`) for `truenas` and `truenas-multipath` (#294).
  Before this, the base `Plugin.pm` died with `can't resize this image format`.
  That blocked `qm disk resize`, the GUI, and Terraform cloud-image provisioning.
  - The zvol is grown through the pool/dataset update API, aligned to 1 MiB and
    sent as an integer `volsize` (required by SCALE's validation).
  - The WebSocket transport gains the `PUT` → `pool.dataset.update` mapping.
  - Multipath also rescans the target's kernel iSCSI sessions and runs
    `multipathd resize map` when the device is active, so the QMP
    `block_resize` on a running VM can grow past the old dm size.
- First Perl unit-test harness (`t/`, a mock TrueNAS API plus a PVE plugin stub),
  run by `prove` in the CI lint job (#292).

### Fixed
- **Cloud-init drives**: `parse_volname` now accepts `vm-N-cloudinit` and
  `base-N-cloudinit` (#294). `alloc_image` already created them, but every later
  operation, including `qm destroy`, died with
  `unable to parse TrueNAS volume name`.
- **`volume_size_info` in list context** now returns `(size, format, used, parent)`,
  like ZFSPoolPlugin (#294). Before this, the content API, and the `bpg/proxmox`
  Terraform provider that calls it, died with `no format`. A missing zvol now
  dies instead of reporting a size of 0.
- **Orphan zvols couldn't be deleted** (#292). `path()` died on a zvol with no
  iSCSI extent, so `pvesm free`, the GUI Remove and `qm destroy` couldn't clean up
  failed allocations or v2-era leftovers. `path()` now returns a placeholder,
  `iscsi://<portal>/unmapped/<vol>` (multipath:
  `/dev/mapper/truenas-unmapped-<vol>`), together with the real owner and vtype.
  `activate_volume` still refuses it, so no VM can open it.
- **`qm destroy` silently left multipath disks on TrueNAS** (#291). The
  multipath `path()` returned the LUN id as the owner VMID and the storeid as the
  vtype, so PVE skipped every disk while the task still reported `OK`.
  `_naa_to_wwid(undef)` also returned a truthy `"3"`, which pointed at
  `/dev/mapper/3`. It now returns undef.

### Changed
- **`truenas-proxmox-multipath` now depends on the exact same `truenas-proxmox`
  version**, `(= X.Y.Z-1)` instead of `(>= 3.1.0)` (#299). The multipath plugin
  calls the base plugin's private helpers and `SUPER::volume_resize`, so a
  mismatched pair failed at runtime. CI fails the build if the dependency drifts.

### Documentation
- `docs/upgrade-paths.md` now has the real **v3.x → v4.x** in-place procedure
  (pre-checks, track switch, verification, rollback) and the **v2.x → v4.x**
  ordering. The README, getting-started and migrating-from-v2 now install from
  `v4` on PVE 9 (#293).
- PVE 8 guidance corrected: v3.1+ already requires PVE 9 (ADR-009), so on PVE 8
  only `3.0.0-1` loads and it must be pinned with `apt-mark hold`.
- README troubleshooting entries for #291, #292 and #294, with workarounds
  for ≤ 4.0.1.

### Verified (live, PVE 9.2.21, pve01)
- Full cycle on every transport and storage type: create with a cloud-init
  drive, content API `format: raw`, resize +1G while stopped, start, resize
  +1G while running (QEMU sees the new size), `qm cloudinit update`, then
  `qm destroy --purge` with no orphan volumes and no iSCSI sessions left.
  - TrueNAS CORE 13.0-U6.8, REST transport
  - TrueNAS SCALE 25.04.2.6, WebSocket transport
  - TrueNAS SCALE 25.10.6, WebSocket transport
  - `truenas-multipath` on SCALE 25.04.2.6, two portals
- `prove t/` passes, and perlcritic is clean.

## [4.0.1] — 2026-09-01

### Fixed
- **WebSocket transport failed on every real "Add Storage" attempt against a
  TrueNAS SCALE 25.04+ host** — `create storage failed: TrueNAS WebSocket
  connect to ... failed: AnyEvent::CondVar: recursive blocking wait
  attempted` (#290, reported the day after v4.0.0 shipped). Root cause:
  `pveproxy`/`pvedaemon` are themselves built on `AnyEvent` as their core
  reactor, so the plugin's blocking `AnyEvent::WebSocket::Client` `->recv()`
  nested inside the daemon's own already-running event loop, which
  `AnyEvent` refuses by design. Not a race condition — this failed on every
  real WebUI/API use, unconditionally; v4.0.0's testing never caught it
  because every verification script ran standalone, never inside the actual
  daemon process. See [ADR-014](.claude/cos/adrs/ADR-014-websocket-transport-library-change.md).
- Replaced the transport with `Protocol::WebSocket::Client` + `IO::Socket::SSL`
  — a plain synchronous socket client with zero event-loop dependency of any
  kind, so there's no shared reactor state to conflict with. `_api_ws`'s
  method-mapping logic is completely unchanged; only the connection/call
  internals (`_ws_connect`, `_ws_call`) were rewritten.
- Fixed a `perlcritic` `RequireFinalReturn` finding surfaced while rewriting
  `_ws_call` (unrelated to the bug itself, caught during the same pass).

### Changed
- `packaging/DEBIAN/control.j2` dependencies: `libanyevent-perl` and
  `libanyevent-websocket-client-perl` removed; `libprotocol-websocket-perl`
  and `libio-socket-ssl-perl` added (both apt-available on Debian trixie).

### Verified
- Full re-run of every check from v4.0.0's release (read path, write path,
  snapshots, multipath) against the new transport — all pass, zero
  regressions.
- **The actual bug reproduction, re-run against the fix**: the exact
  `POST /api2/json/storage` request that reproduced #290 via the real
  `pveproxy`/`pvedaemon` on a lab node now returns HTTP 200 and a working,
  `active` storage — this is the verification that matters for this release.

## [3.2.7] — 2026-12-28 (v3.x backport)

Released from `release/3.x`; see that branch's CHANGELOG for the full entry.
Backports the v4.2.1 fix that keeps the storage panel in the web UI after a
`pve-manager` upgrade (#335), and the key file doc corrections. Not
backported: the SAN menu group (#338) and storage API 17 (#336).

---

## [3.2.6] — 2026-10-13 (v3.x backport)

Released from `release/3.x`; see that branch's CHANGELOG for the full entry.
Backports the v4.0.2 volume lifecycle fixes (#291, #292, #294, #299) for the
REST transport.

---

## [4.0.0] — 2026-08-31 — Rivendell

See [ADR-012](.claude/cos/adrs/ADR-012-websocket-transport-v4.md) (Accepted)
and [ADR-013](.claude/cos/adrs/ADR-013-branching-strategy.md) for the full
design and live-verification history.

### Added
- WebSocket JSON-RPC 2.0 transport for TrueNAS SCALE 25.04+ (`_api_ws`,
  `_ws_connect`, `_ws_call`, `_transport()`), auto-detected per host —
  `storage.cfg` is unchanged either way. TrueNAS CORE and SCALE < 25.04
  continue to use the existing REST v2.0 transport, unmodified (#243)
- New dependency: `libanyevent-websocket-client-perl` (pulls in
  `libanyevent-perl`), added to `packaging/DEBIAN/control.j2` and CI's lint
  job — only affects the v4 line (`v4`/`rivendell` apt dist), v3.x is
  unaffected (archived at `release/3.x` per ADR-013)

### Verified (live, against real TrueNAS hosts)
- Every read (query) call the plugin makes, across three TrueNAS SCALE
  versions (25.10.3.1, 25.10.6, 25.04.2.6)
- Full `alloc_image`/`path`/`volume_size_info`/`free_image` write cycle —
  target, extent, targetextent, and dataset create+delete, zero orphans
- Full snapshot cycle — `volume_snapshot`/`_info`/`_rollback`/`_delete`
- REST-path regression check against TrueNAS CORE (a real production box) —
  confirms the new `_api()` dispatcher doesn't break hosts that never touch
  WebSocket
- Multipath (`truenas-proxmox-multipath`) over the WebSocket transport —
  zero code changes needed to `TrueNASMultipath.pm`, confirmed via a full
  `activate_volume`/`deactivate_volume` cycle producing a real 2-path
  `dm-multipath` device

### Fixed (caught during the above verification, before ever shipping)
- `_transport()`'s first draft checked `/system/product_type eq 'SCALE'` to
  distinguish CORE from SCALE — that field returns the license tier (e.g.
  `COMMUNITY_EDITION`), not the product family. Fixed to parse
  `/system/version`'s magnitude instead
- `iscsi.target.delete`/`iscsi.targetextent.delete` were passed a
  regex-captured id as a string; Pydantic requires an integer
- `iscsi.extent.delete(id, remove, force)` is positional, not
  `(id, {force=>bool})` — the REST-style options hash was landing in the
  `remove` slot

### Known deferred
- #249 (per-variant `TrueNAS-Core.pm`/`TrueNAS-Scale.pm` dispatch) — explicitly
  out of scope for this release, tracked as possible v4.1/v5.0 work

---

## [3.2.5] — 2026-08-23

### Fixed
- HA-managed VMs on `truenas-multipath` storage could fail to start after installing or upgrading `truenas-proxmox-multipath` — its postinst/postrm had the same gap #179 fixed in the main package: only `pvedaemon`/`pveproxy` were restarted, never `pvestatd`/`pve-ha-lrm`/`pve-ha-crm`. Verified live on pve01/02/03-hq — all five daemons now restart cleanly on install (#287)

### Documentation
- README, getting-started.md, and the in-UI help panel updated for TrueNAS SCALE 25.04's UI changes (API key screen moved, standalone portal/initiator-group screen replaced by the iSCSI Share wizard) and to match the actual v3 storage panel fields, which had drifted from the v2.x field set still described in the docs (#286)
- deb822 (`.sources`) format added as the primary apt install instructions for PVE 9 / Debian trixie, across README, getting-started.md, and upgrade-paths.md; the one-liner `.list` format is kept as a fallback for PVE 8 / bookworm (#285)

---

## [3.2.4] — 2026-08-01

### Fixed
- HA-managed VMs on TrueNAS storage could fail to start after installing or upgrading the plugin — `postinst`/`postrm` only restarted `pvedaemon`/`pveproxy` and never `pve-ha-lrm`/`pve-ha-crm`/`pvestatd`; all are now restarted on install/remove, with a regression test added (#179)

---

## [3.2.3] — 2026-06-27

### Documentation
- Documented the one-time apt codename prompt existing users see when upgrading past v3.2.2 (`apt update --allow-releaseinfo-change`)
- Added a SCALE 25.04 portal PUT port field callout (#280)
- Updated the bug report template to request `pveversion -v` output and a `journalctl` log command

---

## [3.2.2] — 2026-06-23

### Fixed
- `api()` bumped to 15 to match PVE 9's storage APIVER, silencing the "implementing an older storage API" warning seen on PVE 9

---

## [3.2.1] — 2026-06-22

### Added
- Apt dist codenames per major version: `limelight` (v2), `error` (v3), `rivendell` (v4)

### Fixed
- Codename alias directories weren't generated correctly, breaking `error`/`limelight`/`rivendell` entries in `sources.list`
- `cp -r` overwrite bug when creating the `dists/error` codename alias

---

## [3.2.0] — 2026-06-20

### Added
- Multipath iSCSI support, shipped as a separate, independently installable plugin — `truenas-proxmox-multipath` / `TrueNASMultipath.pm` — distributed via its own apt component so it doesn't touch the base plugin (#256)
- UI panel for the `truenas-multipath` storage type (#278)

### Fixed
- `multipath.conf` now managed safely via a tagged `BEGIN`/`END` block; pre-existing unmanaged devices blocks are stripped before injecting the managed stanza
- `qemu_blockdev_options` delegated to `Plugin.pm` for the `host_device` path
- Multipath `activate_volume` and `naa` field lookup in `_find_extent`
- Stale version accumulation in the apt pool/multipath/testing dists before publish

---

## [3.1.0] — 2026-06-07

### Added
- ZFS snapshot interface via the TrueNAS REST API (#234)
- GitHub Pages apt repository as the testing dist track; Cloudsmith testing track retired (#272)
- ADR-010: per-major-version apt dist tracks (supersedes ADR-003)
- ADR-011: apt components for optional feature packages
- Cloudsmith → GitHub Pages migration script and upgrade-paths documentation

### Changed
- `api()` bumped to 14 for PVE 9 compatibility
- Stable v3+ releases no longer published to Cloudsmith

### Fixed
- `parse_volname` now accepts the state-volume naming pattern (#234)
- Debian changelog added to both packages (#273)
- Testing dist channel name and broken README badges (#275)
- `Filename:` prefix restored in CI apt Packages generation (#274)
- gh-pages push now uses `GITHUB_TOKEN` (previous `ACCESS_TOKEN` had expired)
- Apt arch warning in the Cloudsmith migration script

---

## [3.0.0] — 2026-05-31

### Added
- New `PVE::Storage::Custom::TrueNASPlugin` — proper Proxmox VE custom storage type (no more ZFSPlugin.pm patching)
- Standalone `truenas-plugin.js` UI panel — eliminates patching of `pvemanagerlib.js`
- Automatic rollback of TrueNAS API changes when operations partially fail (fixes dangling iSCSI extents)
- Bearer Token authentication as the primary auth method
- Per-host product name tracking (fixes behavior when multiple TrueNAS backends are configured)
- GitHub Pages apt repository as primary distribution channel

### Changed
- Package no longer requires `git` or `patch` at install time
- Package no longer downloads from GitHub at install time (files embedded in `.deb`)
- Replaced `REST::Client` with `LWP::UserAgent` (already present in Proxmox VE)
- Renamed module internally from `FreeNAS` to `TrueNAS` namespace
- License changed from MIT to AGPL-3.0

### Fixed
- Method validation regex in `freenas_api_call` had incorrect Perl operator precedence — validation never fired
- `$runawayprevent` was a module global that could persist incorrectly across multiple connections
- SSL certificate verification was disabled silently without logging a warning
- `eval $value` template substitution replaced with explicit substitution map

### Removed
- `stable-5/`, `stable-6/`, `stable-7/` version-specific patch directories (superseded by new architecture)
- Dependency on `librest-client-perl`
- Dependency on `git`

---

## [2.3.0] — 2024-01-07

### Added
- Bearer Token authentication support (`truenas_token_auth` flag, `truenas_secret` field)
- TrueNAS SCALE version string parsing

### Changed
- Renamed `freenas_password` to `truenas_secret` to represent either a password or token
- Indentation and whitespace cleanup

---

## [2.2.0] — 2023-08-16

### Fixed
- Repository issues (#151, #152, #153)
- PayPal donation link
- `postinst` Windows-style line ending issue (#149)

### Changed
- Added `systemctl restart pvescheduler.service` to post-install

---

## [2.1.x] and Earlier

See the [commit history](https://github.com/TheGrandWazoo/truenas-proxmox/commits/master) for earlier changes.
