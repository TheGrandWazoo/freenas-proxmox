# freenas-proxmox / truenas-proxmox — Roadmap

This file captures release scope, business decisions, and deferred items. It is updated in the same commit as any scope or decision change — not just in issues or memory.

---

## Released — v3.0.0 (TrueNAS Custom Plugin)

**Released:** 2026-05-31  
**Branch:** `release/3.x` (default branch at the time; renamed to `main` 2026-08-30, see ADR-013)  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v3.0.0

Full rewrite as a native `PVE::Storage::Custom` plugin. No patching of PVE files, no SSH, full TrueNAS REST API, bearer token auth only.

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 8.4.x, 9.2.x |
| TrueNAS CORE | 13.0-U6 |
| TrueNAS SCALE | 24.10 Electric Eel, 25.04, 25.10 |

### What shipped

| # | Fix |
|---|-----|
| [#266](https://github.com/TheGrandWazoo/freenas-proxmox/issues/266) | PVE 9: `lun` string vs integer in QEMU blockdev JSON |
| [#269](https://github.com/TheGrandWazoo/freenas-proxmox/issues/269) | SCALE 25.10 strict Pydantic rejects volsize as string |
| [#267](https://github.com/TheGrandWazoo/freenas-proxmox/issues/267) | free_image 422 on targetextent delete when VM is running |
| [#265](https://github.com/TheGrandWazoo/freenas-proxmox/issues/265) | Loop over all targetextent rows in free_image |
| [#264](https://github.com/TheGrandWazoo/freenas-proxmox/issues/264) | SCALE 25.04 integer type coercion + alias uniqueness |
| [#261](https://github.com/TheGrandWazoo/freenas-proxmox/issues/261) | API token keyfile (`/etc/pve/priv/truenas-<id>.key`) |
| [#262](https://github.com/TheGrandWazoo/freenas-proxmox/issues/262) | Package rename: `freenas-proxmox` → `truenas-proxmox` + transitional package |
| [#263](https://github.com/TheGrandWazoo/freenas-proxmox/issues/263) | Fix `truenas_target` full-IQN match |
| [#260](https://github.com/TheGrandWazoo/freenas-proxmox/issues/260) | TPM state disk limitation callout |
| [#250](https://github.com/TheGrandWazoo/freenas-proxmox/issues/250) | Rollback orphaned TrueNAS resources on `alloc_image` partial failure |
| [#228](https://github.com/TheGrandWazoo/freenas-proxmox/issues/228) | Migration docs: beginner, advanced, troubleshooting |

---

## Released — GitHub Pages APT Repository

**Completed:** 2026-06-06  
**Closed:** [#230](https://github.com/TheGrandWazoo/freenas-proxmox/issues/230)  
**URL:** https://thegrandwazoo.github.io/freenas-proxmox

Replaced Cloudsmith as the primary package distribution channel. Per-major-version dist tracks prevent silent cross-version upgrades (ADR-010). Optional feature packages distributed via apt components (ADR-011).

### Dist tracks

| Dist | Content | Sources.list |
|------|---------|--------------|
| `main` | v2.x — backward-compat alias | `... freenas-proxmox main main` |
| `v2` | v2.x — explicit pin | `... freenas-proxmox v2 main` |
| `v3` | v3.x | `... freenas-proxmox v3 main` |
| `v4` (`rivendell`) | v4.x — current stable | `... freenas-proxmox v4 main` |
| `testing` | beta builds from `main` (shipped v3.1.0, [#272](https://github.com/TheGrandWazoo/freenas-proxmox/issues/272)) | `... freenas-proxmox testing main` |

v3→v4 upgrade procedure: [docs/upgrade-paths.md](docs/upgrade-paths.md#v3-to-v4) ([#293](https://github.com/TheGrandWazoo/freenas-proxmox/issues/293), v4.0.2).

### Components (ADR-011)

| Component | Content |
|-----------|---------|
| `main` | Base plugin (all installs) |
| `multipath` | `truenas-proxmox-multipath` — optional add-on, [#256](https://github.com/TheGrandWazoo/freenas-proxmox/issues/256) |

### Cloudsmith transition state (2026-06-06)

| Channel | State |
|---------|-------|
| Stable (`truenas-proxmox`) | v3.x+ no longer published here; v2.x still published |
| Testing (`truenas-proxmox-testing`) | Still active until #272 ships |

### Migration tooling

`scripts/migrate-repo-to-github-pages.sh` — auto-detects installed version, finds Cloudsmith sources by URL content, switches to correct dist track. Run on each Proxmox node as root.

---

## Deferred Business Decisions

### GitHub Repo Rename: `freenas-proxmox` → `truenas-proxmox`

**Status:** Deferred — no timeline set  
**Decision date:** 2026-05-25  
**Tracked in:** [#229](https://github.com/TheGrandWazoo/freenas-proxmox/issues/229)

All code is ready. GitHub auto-redirects old URLs so there is no technical urgency.

```bash
gh repo rename truenas-proxmox --repo TheGrandWazoo/freenas-proxmox
```

**Note:** `FUNDING.yml` is tied to the user account, not the repo name. Rename has no effect on GitHub Sponsors.

---

## Released — v3.1.0 (PVE 9 + Snapshots)

**Released:** 2026-06-07  
**PVE support:** PVE 9.x only — PVE 8 support dropped  
**Decision date:** 2026-05-31 — see ADR-009  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v3.1.0

v3.1 is the first release that requires PVE 9. Dropping PVE 8 allows:
- Bumping `api()` to PVE 9's `APIVER` (silences "older storage API" warning)
- Implementing snapshot-as-volume-chains (PVE 9 feature)
- Removing the `qemu_blockdev_options` override if Proxmox fixes `Plugin.pm` upstream

### Completed in v3.1.0

| # | Title | Commit |
|---|-------|--------|
| [#270](https://github.com/TheGrandWazoo/freenas-proxmox/issues/270) | Bump `api()` to 14 — silences PVE 9 "older storage API" warning | fc74a42 |
| [#272](https://github.com/TheGrandWazoo/freenas-proxmox/issues/272) | GitHub Pages testing dist track (retires Cloudsmith testing) | 03fe20b |
| [#273](https://github.com/TheGrandWazoo/freenas-proxmox/issues/273) | Debian changelog in package (`apt changelog` was failing) | 1c98591 |
| [#274](https://github.com/TheGrandWazoo/freenas-proxmox/issues/274) | Filename: prefix stripped from Packages — packages not downloadable | 19a3ec2 |
| [#275](https://github.com/TheGrandWazoo/freenas-proxmox/issues/275) | README badges pointed to non-existent repo | da0aaff |
| [#276](https://github.com/TheGrandWazoo/freenas-proxmox/issues/276) | parse_volname state volume crash — RAM snapshots left orphans | 80a7889 |
| [#234](https://github.com/TheGrandWazoo/freenas-proxmox/issues/234) | Snapshot interface — ZFS snapshots via TrueNAS REST API | 59d8a81 |

**Snapshot implementation (2026-06-07):** Verified on PVE 9.2.3 against TrueNAS CORE 13.0-U6 and SCALE 24.10. Disk-only and RAM snapshots both confirmed working end-to-end including rollback.

### Carried forward

| # | Title | Notes |
|---|-------|-------|
| [#277](https://github.com/TheGrandWazoo/freenas-proxmox/issues/277) | iSCSI GET_LBA_STATUS error on VM start | Log noise, non-fatal — open |

---

## Released — v3.2.0 (Multipath)

**Released:** 2026-06-20  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v3.2.0

Introduces the `truenas-proxmox-multipath` optional add-on package. Active-active iSCSI multipath via dm-multipath. Separate plugin (`TrueNASMultipath.pm`) in the `multipath` apt component — not part of the base plugin. See ADR-011.

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.x |
| TrueNAS CORE | 13.0-U6 (FreeBSD / ALUA) |
| TrueNAS SCALE | 24.10 Electric Eel, 25.04 |

**Path mode:** Active-active (`multibus` + `service-time 0`) — both paths carry I/O simultaneously. Failover and path recovery confirmed on CORE and SCALE 25.04.

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#256](https://github.com/TheGrandWazoo/freenas-proxmox/issues/256) | Multipath plugin — `truenas-proxmox-multipath` package (ADR-011) | da82356 |
| [#278](https://github.com/TheGrandWazoo/freenas-proxmox/issues/278) | Multipath UI panel (`truenas-multipath` in Datacenter → Storage → Add) | da82356 |
| [#279](https://github.com/TheGrandWazoo/freenas-proxmox/issues/279) | postinst: strip pre-existing unmanaged devices block in multipath.conf | b7acb60 |

### Known differences: CORE vs SCALE multipath

| | TrueNAS CORE (FreeBSD) | TrueNAS SCALE (Linux) |
|---|---|---|
| iSCSI target | `ctld` | Linux LIO |
| ALUA | Yes — `hwhandler='1 alua'`, `prio=50` | No — `hwhandler='0'`, `prio=1` |
| Portal config | `0.0.0.0` (all interfaces) | Per-IP listen addresses required |
| Failover time | ~2s (ALUA state query) | <0.1s |
| SCALE 25.04 note | — | `port` field rejected in `PUT /api/v2.0/iscsi/portal` — omit it ([#280](https://github.com/TheGrandWazoo/freenas-proxmox/issues/280)) |

---

## Released — v4.0.0 (Rivendell, WebSocket API)

**Released:** 2026-08-31  
**Branch:** `main` (promoted from `next` at cutover — `release/3.x` archives the v3.x line, per ADR-013's first-ever major-version cutover)  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.0.0  
**Why major version:** WebSocket JSON-RPC 2.0 is a new transport — genuine architectural change (ADR-009).

WebSocket JSON-RPC 2.0 transport for TrueNAS SCALE 25.04+, auto-detected per host alongside the existing REST v2.0 transport (TrueNAS CORE, SCALE < 25.04) — `storage.cfg` unchanged either way. Full design and live-verification history: [ADR-012](.claude/cos/adrs/ADR-012-websocket-transport-v4.md) (Accepted).

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.3 |
| TrueNAS CORE | 13.x (REST transport regression-checked, real production host) |
| TrueNAS SCALE | 25.10.3.1, 25.10.6, 25.04.2.6 (WebSocket transport) |

### What shipped

| # | Title |
|---|-------|
| [#243](https://github.com/TheGrandWazoo/freenas-proxmox/issues/243) | WebSocket JSON-RPC 2.0 transport, auto-detected per host |

Also verified as part of this release: a full `alloc_image`/`free_image`/snapshot cycle over the new transport (zero orphans), a REST-path regression check against real TrueNAS CORE, and `truenas-proxmox-multipath` working over WebSocket with zero code changes. See [CHANGELOG.md](CHANGELOG.md#400--2026-08-31--rivendell) for the full list, including two real bugs caught and fixed during live testing before ever shipping.

### Ideas under consideration (not committed)

| # | Title | Notes |
|---|-------|-------|
| [#289](https://github.com/TheGrandWazoo/freenas-proxmox/issues/289) | UI: show installed plugin + TrueNAS version per storage | Floated 2026-08-30 alongside #243/ADR-012 work — a per-node plugin version and per-storage TrueNAS version could differ across a cluster, similar to how Ceph's panel surfaces per-node version info. Possible v4.0.0 scope, backported to v3.x if small enough. |
| — | Nice-to-have: friendlier apt `Origin` label | PVE's Repositories panel shows our repo as `truenas-proxmox` with a generic `?` icon. The Debian/Proxmox logos are hard-coded in `proxmox-widget-toolkit` `APTRepositories.js`, so third-party repos can't get one. Optional: set the `Release` file's `Origin:` to something nicer (e.g. `KSA Technologies`) in the repo publish step. Don't override the UI renderer from `truenas-storage.js`, because that would be patching PVE core. Low priority (2026-10-04). |

---

## Released — v4.0.2 (Volume lifecycle fixes)

**Released:** 2026-10-13  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.0.2  
**Backport:** v3.2.6 on `release/3.x` (REST only, multipath included)

Closes the volume-lifecycle gaps found while running real workloads (Terraform cloud-image provisioning, orphan cleanup after the cluster's PVE 9 upgrade): disk resize, cloud-init drives, content-API sizing, deletable orphans, and multipath `qm destroy`. Also adds the first unit-test harness (`t/` + `prove` in CI).

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.21 |
| TrueNAS CORE | 13.0-U6.8 (REST transport) |
| TrueNAS SCALE | 25.04.2.6, 25.10.6 (WebSocket transport); multipath on 25.04.2.6 with two portals |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#292](https://github.com/TheGrandWazoo/freenas-proxmox/issues/292) | `path()` placeholder for extent-less zvols — orphans deletable via PVE | f5e625a |
| [#291](https://github.com/TheGrandWazoo/freenas-proxmox/issues/291) | Multipath `path()` returns owner VMID — `qm destroy` no longer orphans disks | 8c919d1 |
| [#294](https://github.com/TheGrandWazoo/freenas-proxmox/issues/294) | `volume_resize`, cloud-init volnames, list-context `volume_size_info` | 83bda13 |
| [#293](https://github.com/TheGrandWazoo/freenas-proxmox/issues/293) | Docs: real v3→v4 upgrade path; PVE 8 pin to 3.0.0-1 | 615d779 |
| [#299](https://github.com/TheGrandWazoo/freenas-proxmox/issues/299) | Multipath depends on the exact base package version | e40d6d8 |

### Ideas under consideration (not committed)

| # | Title | Notes |
|---|-------|-------|
| — | Multipath: degrade instead of fail when one of N portals is down | Seen in the #294 lab test (2026-10-12): one unreachable portal made `activate_volume` fail outright. Should it log in on the remaining paths and warn? |
| — | Multipath: quieter `deactivate_volume` | `qm stop` prints `iscsiadm: No matching sessions found` / `No records found`. Harmless, but noisy. |

---

## Released — v4.0.3 (WebSocket reliability)

**Released:** 2026-10-14  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.0.3

TrueNAS closes idle WebSockets after 30–60 s, and long-lived PVE daemons reused the dead cached connection. VM creates failed, content listings returned HTTP 500, and SCALE storages flapped to inactive. The CLI never showed it. Found by the slm-saas-poc Terraform session. v3.x is unaffected because it is REST only.

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.21 |
| TrueNAS SCALE | 25.04.2.6, 25.10.6 (WebSocket transport) |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#303](https://github.com/TheGrandWazoo/freenas-proxmox/issues/303) | Check and ping a cached WebSocket before reuse; retry read-only calls once; drop the connection on timeout, write failure or failed login | d4ef4a4 |

---

## Released — v4.0.4 (status() polling efficiency)

**Released:** 2026-12-21  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.0.4

`pvestatd` calls `status()` every ~10 s on every node for every storage, and each call made TrueNAS build the whole dataset tree under the pool. On a ~600-dataset pool with 8 nodes that kept `middlewared` at 300–400 % CPU and timed out `alloc_image` (reported in #309 by @esaudet). The v4.0.4 fix (#313) removes the walk on SCALE 24.10 and 25.04 only. On SCALE 25.10 the middleware's `generic_query` recurses whenever a filter is present, so the walk remains there. That is fixed in **v4.0.5** with `zfs.resource.query` (#316), and `list_images` is limited to the storage's own dataset (#317, v4.0.5). The optional per-node cache (#311) was closed on 2026-12-21: with one cheap query per cycle it adds moving parts for no real gain, and PVE's own ZFS plugin doesn't cache either. Whether `status()` should report the configured dataset instead of the pool root is a separate design question (#318).

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.21 |
| TrueNAS SCALE | 25.04.2.6, 25.10.6 (WebSocket transport) |
| TrueNAS CORE | 13.0-U6.8 (REST transport) |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#310](https://github.com/TheGrandWazoo/freenas-proxmox/issues/310) | `status()` queries only the pool root (`extra.retrieve_children=false`); WebSocket mapping passes query options through | bd8afc3 |
| [#312](https://github.com/TheGrandWazoo/freenas-proxmox/issues/312) | `activate_storage` logs "online" once per process per storage | 3b09d89 |

---

## Released — v4.0.5 (SCALE 25.10 dataset-walk fixes)

**Released:** 2026-12-22  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.0.5

Source reviews after v4.0.4 showed that the #310 fix does not reduce middleware work on SCALE 25.10: `pool.dataset.query` walks every dataset whenever it has a filter. `list_images`, which PVE calls on every disk create, also read every zvol on every pool on all versions. v4.0.5 fixes both, and the WebSocket re-login bug (#319) found while upgrading the lab cluster to 4.0.4. Whether `status()` should report the configured dataset instead of the pool root is still open (#318).

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.21 |
| TrueNAS SCALE | 25.04.2.6, 25.10.6 (WebSocket transport) |
| TrueNAS CORE | 13.0-U6.8 (REST transport) |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#319](https://github.com/TheGrandWazoo/freenas-proxmox/issues/319) | Drop the cached WebSocket, log in again and retry once on `ENOTAUTHENTICATED` | e706f43 |
| [#317](https://github.com/TheGrandWazoo/freenas-proxmox/issues/317) | `list_images` fetches only the storage's zvol parent and its direct children | 63a7e48 |
| [#316](https://github.com/TheGrandWazoo/freenas-proxmox/issues/316) | `status()` uses `zfs.resource.query` on SCALE 25.10+, and only `used`/`available` on 25.04 | 86c15fc |

---

## Released — v4.0.6 (Storage API 16)

**Released:** 2026-12-22  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.0.6

`libpve-storage-perl` 9.1.12 (PVE 9.2.21) moved to storage API 16, and PVE warns on every command about a plugin that declares any other version. The plugin now declares the node's own version within 12–16, so older PVE 9 nodes keep loading it and PVE 8 still refuses it. API 17 exists upstream (new volume types, property isolation). It needs a review before the cap is raised. `rename_volume` (Reassign disk) is still not implemented.

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.21 (`libpve-storage-perl` 9.1.13) |
| TrueNAS SCALE | 25.04.2.6, 25.10.6 (WebSocket transport) |
| TrueNAS CORE | 13.0-U6.8 (REST transport) |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#308](https://github.com/TheGrandWazoo/freenas-proxmox/issues/308) | `api()` returns the node's APIVER within 12–16; API 16 name/format helpers; `volume_snapshot_info` `timestamp` | 25cf1c4 |

---

## Released — v4.0.7 (WebSocket large replies)

**Released:** 2026-12-23  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.0.7

The WebSocket library caps each message at 64 KiB by default, and TrueNAS sends each reply as one message. Once a host has about 140 iSCSI extents, the unfiltered extent list goes past that limit, and every disk lookup on SCALE 25.04+ failed. The limit is now 64 MiB, and a refused message drops the connection. REST hosts were not affected.

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.21 (`libpve-storage-perl` 9.1.13) |
| TrueNAS SCALE | 25.04.2.6, 25.10.6 (WebSocket transport) |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#328](https://github.com/TheGrandWazoo/freenas-proxmox/issues/328) | WebSocket replies up to 64 MiB; drop the connection when a read fails | 3126476 |

---

## Released — v4.1.0 (Reassign disk)

**Released:** 2026-12-23  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.1.0

**Disk Action → Reassign Owner** and `qm disk move --target-vmid` now work without copying data. Each VM has its own iSCSI target, so a reassign deletes the disk's extent, renames the zvol, maps a new extent on the target VM's target, and rolls back in reverse on failure. Only TrueNAS SCALE 25.10+ has a public rename call (`pool.dataset.rename`), so the feature is version-gated. CORE, SCALE 24.10 and 25.04 keep PVE's refusal. That call needs `force` and checks nothing with it, so the plugin does its own checks first. A multipath reassign is covered by unit tests only, because the lab has no 25.10 multipath storage.

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.21 (`libpve-storage-perl` 9.1.13) |
| TrueNAS SCALE | 25.10.6 (reassign), 25.04.2.6 (refused, regression cycle incl. multipath) |
| TrueNAS CORE | 13.0-U6.8 (refused, regression cycle) |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#327](https://github.com/TheGrandWazoo/freenas-proxmox/issues/327) | `rename_volume` (Reassign disk) on SCALE 25.10+; multipath flush before rename and rescan on activate | 740be48 |

---

## Released — v4.2.0 (status() reports the storage dataset)

**Released:** 2026-12-27  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.2.0

Up to v4.1.0 `status()` reported the pool root, so PVE's "used" counted every other dataset on the pool, and a quota on the storage's dataset was ignored. It now reports the dataset the zvols live in (`truenas_pool`, plus `truenas_dataset` when set), like PVE's own ZFS plugins. **Decision (2026-12-23):** always, with no opt-in setting, and as a minor release because the displayed numbers change on upgrade ([ADR-016](.claude/cos/adrs/ADR-016-status-reports-storage-dataset.md)).

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.2.21 (`libpve-storage-perl` 9.1.13) |
| TrueNAS SCALE | 25.10.6 (incl. quota), 25.04.2.6 (incl. multipath) |
| TrueNAS CORE | 13.0-U6.8 |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#318](https://github.com/TheGrandWazoo/freenas-proxmox/issues/318) | `status()` reports the storage's dataset, not the pool root; clear error for a missing dataset | 3059763 |

---

## Released — v4.2.1 (Web UI panel survives PVE upgrades)

**Released:** 2026-12-28  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.2.1

A `pve-manager` upgrade replaces `index.html.tpl` and drops the plugin's script tags, so the storage panel disappeared from the web UI. **Decision (2026-12-28):** both packages use a dpkg file trigger to put the tag back. This ends the "no dpkg triggers" rule, but only for this one purpose ([ADR-017](.claude/cos/adrs/ADR-017-dpkg-trigger-for-ui-script-tag.md)).

PVE 9.3 also groups the Add Storage menu and lists unknown types under *Other*. **Decision (2026-12-28):** our UI script moves both TrueNAS types to *SAN*. PVE has no setting for this, so the script wraps PVE's `addActions` method and leaves the menu alone if that method is missing.

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.3.1 |

The storage plugin code is unchanged from v4.2.0, so its TrueNAS test results still apply.

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#335](https://github.com/TheGrandWazoo/freenas-proxmox/issues/335) | dpkg trigger restores the web UI script tags after a `pve-manager` upgrade | 367812a |
| [#338](https://github.com/TheGrandWazoo/freenas-proxmox/issues/338) | TrueNAS types listed under SAN in the PVE 9.3 Add Storage menu | a26247d |

---

## Released — v4.3.0 (Storage API 17)

**Released:** 2026-12-28  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.3.0

PVE 9.3 ships storage API 17, and the plugin stopped at 16, so PVE printed a warning on every command. Nothing in version 17 breaks the plugin. v4.3.0 declares it and uses the new volume types (`vm-vol`, `vm-state`), content types and dialog metadata, all only on nodes at API 17 or later. **Decisions (2026-12-28):** no `isolate-properties`, because the multipath plugin shares the base plugin's properties; and a minor release, because limiting a storage to disks or saved states is new.

Not in this release: keeping the API key out of `storage.cfg` ([#341](https://github.com/TheGrandWazoo/freenas-proxmox/issues/341)). It changes behaviour for users and needs an ADR first.

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.3.1 (`libpve-storage-perl` 9.1.26) |
| TrueNAS SCALE | 25.10.6, 25.04.2.6 (incl. multipath) |
| TrueNAS CORE | 13.0-U6.8 |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#336](https://github.com/TheGrandWazoo/freenas-proxmox/issues/336) | Storage API 17: volume types, content types and dialog metadata; key file docs corrected | 4817cfb |

---

## Released — v4.4.0 (API key in a root-only file)

**Released:** 2026-12-30  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.4.0

A key entered in the web UI or with `pvesm` was saved in `storage.cfg`, which other Proxmox users can read. The plugin now writes it to the root-only key file it has supported since v3.0. **Decision (2026-12-29):** existing keys move on the next change to the storage or on request, never during a package upgrade, and clearing the key never deletes the file ([ADR-018](.claude/cos/adrs/ADR-018-api-key-in-root-only-file.md)).

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.3.1 (`libpve-storage-perl` 9.1.26) |
| TrueNAS SCALE | 25.04.2.6 |
| TrueNAS CORE | 13.0-U6.8 |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#341](https://github.com/TheGrandWazoo/freenas-proxmox/issues/341) | API key kept in `/etc/pve/priv/truenas-<storeid>.key` instead of `storage.cfg`; changed keys used without a restart | 6517402 |

---

## Released — v4.4.1 (API key fixes)

**Released:** 2026-12-31  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.4.1

A review of the week's releases found two bugs in v4.4.0's key handling: a failed add could delete an existing key file, and activation did not test the key, so the web UI could accept a wrong one. **Decision (2026-12-31):** fix both in a patch release, with an amendment to ADR-018 rule 3. The same review led to a docs and release-template refresh, and four lower-priority issues (#349–#352).

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.3.1 (`libpve-storage-perl` 9.1.26) |
| TrueNAS SCALE | 25.04.2.6 |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#347](https://github.com/TheGrandWazoo/freenas-proxmox/issues/347) | A failed add keeps an existing key file; activation tests the key; key file contents checked | f474b21 |
| [#348](https://github.com/TheGrandWazoo/freenas-proxmox/issues/348) | Docs, release template and runbook brought up to date with v4 | 79a17d3 |

---

## Released — v4.4.2 (transport detection retry)

**Released:** 2027-01-01  
**Branch:** `main`  
**GitHub Release:** https://github.com/TheGrandWazoo/freenas-proxmox/releases/tag/v4.4.2

The v4.4.0 review found that a failed TrueNAS version check left a service on REST until it restarted (#352). **Decision (2027-01-01):** fix it in a patch release: keep using REST while the version is unknown, and check again every 60 seconds. Detection over WebSocket, for TrueNAS without REST (SCALE 26), is left for the SCALE 26 work.

### Confirmed tested

| Component | Versions |
|-----------|---------|
| Proxmox VE | 9.3.1 |
| TrueNAS CORE | 13.0-U6.8 |
| TrueNAS SCALE | 25.04.2.6, 25.10.6 |

### What shipped

| # | Title | Commit |
|---|-------|--------|
| [#352](https://github.com/TheGrandWazoo/freenas-proxmox/issues/352) | Retry TrueNAS version detection after a failure | d522a5e |

---

## Process Rules

- Every business decision (defer, hold, change scope) is recorded here **and** as a comment on the relevant GitHub issue — not only in conversation or AI memory.
- ADRs (in `.claude/cos/adrs/`) capture architectural decisions.
- This file captures timing, business rationale, and deferred actions.
