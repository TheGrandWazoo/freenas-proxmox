# ADR-016: status() Reports the Storage's Dataset, Not the Pool Root

**Date**: 2026-12-23
**Status**: Accepted
**Deciders**: Kevin Adams
**Issue**: [#318](https://github.com/TheGrandWazoo/freenas-proxmox/issues/318)
**Release**: v4.2.0

## Context

`status()` gives PVE the total, free and used space of a storage. PVE shows
these numbers in the GUI, and PVE uses them for its storage usage graphs. Up
to v4.1.0 the plugin reported the **pool root**:
`(split m{/}, $scfg->{truenas_pool})[0]`. This was true even when
`truenas_pool` names a child dataset, which is the normal setup. All four
lab storages use `StorageTank/Proxmox/vDisks`, for example.

This has two effects:

1. **"Used" counts data that isn't the storage's own.** It includes every
   other dataset on the pool: SMB shares, other storages, snapshots
   elsewhere. Measured read-only on 2026-12-23, on the Scale01 host (SCALE
   25.10), the pool root reported 111.9G used and the storage's dataset
   107.3G. On CORE 13 it was 0.51G for the pool and 0 for the dataset.
2. **A quota or reservation on the storage's dataset is ignored.** With a
   500G quota on the dataset, PVE still shows the whole pool as the total
   and free space. It lets you allocate past the quota, and TrueNAS then
   refuses the write.

How others do it:

- PVE's own `ZFSPoolPlugin` and ZFS-over-iSCSI plugin report the configured
  `$scfg->{pool}` dataset: total = `used` + `available` of that dataset
  (`ZFSPoolPlugin.pm`, `status`).
- The official `truenas/truenas-proxmox-plugin` reports its configured
  dataset (`tn_dataset`).
- External PR #309 (@esaudet, closed) proposed the same change.

### A ZFS fact that keeps this simple

For a child dataset, ZFS's `available` already takes into account any
quota or reservation set on that dataset or on the datasets above it:
it is the smaller of the pool's free space and `quota − used`. So
`total = used + available` comes out right with or without quotas, and the
plugin needs no quota maths of its own. Without quotas, `available` is the
same as the pool root's. That was confirmed on all three lab hosts, which
have no quotas.

## Decision

`status()` reports `used` and `available` of the **dataset the storage's
zvols live in**: `truenas_pool`, plus `/truenas_dataset` when that is set.
This is the same path `_zvol_prefix()` gives, and the same path
`alloc_image` creates zvols under. `total = used + available`.

- There is no new setting, and the pool root is no longer an option. One
  behaviour, matching PVE's own ZFS plugins.
- The transport rules are unchanged. SCALE 25.10+ uses `zfs.resource.query`
  with `paths=[<dataset>]` and `get_children=false` (#316; checked live: it
  returns the full dataset path as `name`). Older versions use
  `GET /pool/dataset/id/<dataset>?extra.retrieve_children=false` (#310),
  and over WebSocket only `used,available` are requested.
- A missing dataset makes `status()` die with a clear message, as a missing
  pool did before, so PVE marks the storage inactive.

It ships as a **minor release (v4.2.0)**. No configuration changes, but the
numbers users see change on upgrade.

## Consequences

**Positive**
- "Used" is this storage's own usage: its zvols, their snapshots and
  reservations.
- Quotas and reservations on the storage's dataset show up in PVE, so PVE
  no longer offers space that TrueNAS will refuse.
- Matches PVE's own ZFS plugins and the official TrueNAS plugin, so
  behaviour is what PVE users expect.
- Slightly cheaper on CORE 13. CORE ignores `retrieve_children=false` on
  `/id/`, so it returns the dataset's children. A storage dataset has fewer
  children than the pool root.

**Negative**
- **Visible change on upgrade.** "Used" drops on any pool that holds other
  data. With a quota, "total" drops from the pool size to the quota. This
  needs a CHANGELOG entry, a release-notes note and a README troubleshooting
  entry.
- Two storages that share one dataset still show the same numbers. That was
  also true before, and it is the same with PVE's ZFS plugin.
- Usage graphs show a step at the upgrade.

## Alternatives considered

1. **Opt-in setting** (e.g. `truenas_status_scope = pool|dataset`, default
   `pool`). It avoids the surprise on upgrade, but adds a config field, a
   UI field and two code paths for a behaviour PVE's own plugins don't make
   optional. Rejected.
2. **Keep the pool root.** Simple and unchanged, but the numbers stay wrong
   whenever quotas are used, or the pool holds other data. Rejected.
3. **Report `truenas_pool` only, ignoring `truenas_dataset`.** This differs
   from the dataset where zvols are actually created whenever
   `truenas_dataset` is set. Rejected in favour of `_zvol_prefix()`.
