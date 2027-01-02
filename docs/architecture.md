# truenas-proxmox v4.x — Architecture & Developer Guide

## Table of Contents

1. [Architecture Overview](#1-architecture-overview)
2. [Per-VM iSCSI Target Model](#2-per-vm-iscsi-target-model)
3. [The `iscsi://` Path Model](#3-the-iscsi-path-model)
4. [API Flow — TrueNAS REST v2.0](#4-api-flow--truenas-rest-v20)
5. [API Flow — TrueNAS WebSocket JSON-RPC 2.0 (v4.0.0+)](#5-api-flow--truenas-websocket-json-rpc-20-v400)
6. [alloc_image Deep Dive](#6-alloc_image-deep-dive)
7. [free_image Deep Dive](#7-free_image-deep-dive)
   - 7a. [rename_volume Deep Dive](#7a-rename_volume-deep-dive-v410-scale-2510-only)
8. [Build Pipeline and Version/Channel Routing](#8-build-pipeline-and-versionchannel-routing)
9. [Debugging Guide](#9-debugging-guide)
10. [Multipath Storage Type (`truenas-multipath`)](#10-multipath-storage-type-truenas-multipath)
11. [Contributing](#11-contributing)

---

## 1. Architecture Overview

### Where This Plugin Sits

Proxmox VE organizes storage backends through a plugin registry. Every storage type — directory, LVM, Ceph, ZFS-over-iSCSI — is a Perl module that subclasses `PVE::Storage::Plugin`. The `pvedaemon` process loads all registered storage plugins at startup and delegates storage operations (create volume, delete volume, list volumes, etc.) to the correct plugin based on the `type` field in `/etc/pve/storage.cfg`.

`PVE::Storage::Custom::TrueNAS` is loaded by PVE's auto-discovery mechanism. Any module installed under `/usr/share/perl5/PVE/Storage/Custom/` is automatically registered as a custom storage type. No patching of PVE's core `ZFSPlugin.pm`, `pvemanagerlib.js`, or `apidoc.js` is required — this is the fundamental architectural change from v2.x.

```
Proxmox VE (pvedaemon)
  └─ PVE::Storage                         # core storage dispatch
       └─ PVE::Storage::Custom::TrueNAS   # this plugin
            └─ TrueNAS API (REST v2.0 or WebSocket, §4–§5)  # all state lives here
                 ├─ /pool/dataset         # zvol create/delete/resize
                 └─ /iscsi/*              # extent, target, targetextent CRUD
```

### What the Plugin Manages

The plugin manages the entire lifecycle of iSCSI-backed block devices on behalf of Proxmox VE:

- **ZFS volumes (zvols)** — the actual block storage, created and destroyed via `POST /pool/dataset` and `DELETE /pool/dataset/id/{id}`
- **iSCSI extents** — TrueNAS's representation of a device to export over iSCSI, one per zvol
- **iSCSI targets** — the access point a client connects to, one per VM (`proxmox-vm-<vmid>`)
- **targetextent mappings** — the join record linking an extent to a target at a specific LUN ID

The plugin does NOT manage the iSCSI initiator side. QEMU's built-in libiscsi opens the `iscsi://` URI returned by `path()` directly, without any host-side session management via `iscsiadm`.

### What the Plugin Does Not Do

- **Pool name auto-discovery**: The user types the TrueNAS pool name directly in the Add Storage dialog. The plugin does not enumerate available pools. Pool capacity is returned via the TrueNAS API (`GET /pool/dataset`), not SSH.
- **TPM state disks**: swtpm (the virtual TPM backend) cannot use `iscsi://` URIs; it requires a local filesystem path. TPM disks must be placed on a different storage type.

### Installed File Locations

| File | Destination on Proxmox host |
|---|---|
| `perl5/PVE/Storage/Custom/TrueNAS.pm` | `/usr/share/perl5/PVE/Storage/Custom/TrueNAS.pm` |
| `ui/truenas-storage.js` | `/usr/share/pve-manager/js/truenas-storage.js` |
| One `<script>` tag | Injected into `/usr/share/pve-manager/index.html.tpl` |

`postinst` copies both files, injects the script tag into `index.html.tpl` (idempotent — skipped if already present), and restarts `pvedaemon` and `pveproxy`.

A `pve-manager` upgrade replaces `index.html.tpl`, which removes the tag. From v4.2.1 on, a dpkg file trigger on that path (`packaging/DEBIAN*/triggers`) runs `postinst triggered`, which adds the tag back without restarting any service. See ADR-017.

PVE 9.3+ groups the Add Storage menu, and types it does not know go under *Other*. `truenas-storage.js` wraps `PVE.dc.StorageView.addActions` to move `truenas` and `truenas-multipath` to *SAN* (#338). This relies on PVE internals, so check it on each new PVE minor release. If the method is gone, the menu stays as PVE built it. `tests/test-add-menu.js` covers it, and can also run against a real `pvemanagerlib.js`.

---

## 2. Per-VM iSCSI Target Model

### Why Per-VM Targets

The v2.x approach used a single shared iSCSI target for all VMs. Every disk from every VM was a different LUN on the same target IQN. This created several problems:

- Deleting one disk required stopping the iSCSI service (`force=true` on extent delete does not work cleanly when multiple active sessions are on the same target)
- Live migration of a single disk while others on the same target are active caused session disruption
- LUN exhaustion — TrueNAS has a practical limit of 256 LUNs per target

In v3.0, each VM gets its own iSCSI target: `proxmox-vm-<vmid>`. Disks belonging to that VM become LUN 0, LUN 1, LUN 2, etc. on that target.

### The TrueNAS Object Graph

For a VM with `vmid=100` and two disks, TrueNAS holds:

```
ZFS pool "tank"
  └── tank/proxmox/vdisks/
       ├── vm-100-disk-0   (zvol, 32 GiB)
       └── vm-100-disk-1   (zvol, 64 GiB)

iSCSI extents
  ├── vm-100-disk-0   (type=DISK, disk=zvol/tank/proxmox/vdisks/vm-100-disk-0)
  └── vm-100-disk-1   (type=DISK, disk=zvol/tank/proxmox/vdisks/vm-100-disk-1)

iSCSI target
  └── proxmox-vm-100   (IQN: iqn.2005-10.org.freenas.ctl:proxmox-vm-100)

targetextent mappings
  ├── target=proxmox-vm-100, extent=vm-100-disk-0, lunid=0
  └── target=proxmox-vm-100, extent=vm-100-disk-1, lunid=1
```

### Target Lifecycle

**Creation**: `_resolve_vm_target($scfg, $vmid)` is called on the first `alloc_image` for a VM. It queries `GET /iscsi/target`, looks for an entry with `name eq "proxmox-vm-$vmid"`, and creates one via `POST /iscsi/target` if it does not exist. The new target is assigned the same portal group and initiator group settings as an existing reference target (the `truenas_target` config value, or any existing target on the configured portal IP, as a fallback).

**Portal group discovery** (`_portal_groups_for_new_target`): Queries `GET /iscsi/portal` and finds all portals listening on the configured `truenas_portal_ip` (or `0.0.0.0`/`::`). Then queries `GET /iscsi/target` and finds the groups from the base target that reference those portal IDs. These groups are cloned for the new per-VM target, preserving `portal`, `initiator`, `authmethod`, and `auth` settings.

**Deletion**: `_maybe_cleanup_vm_target($scfg, $vmid, $target_id)` is called after each disk is removed. It queries `GET /iscsi/targetextent?target=<id>` to check for remaining extents. If the target is now empty, it is deleted via `DELETE /iscsi/target/id/<id>`. This keeps TrueNAS clean — no accumulation of empty targets.

**Runtime caching**: Both the target lookup and the global iSCSI config (`GET /iscsi/global`) are cached in the module-level `$state` hashref, keyed by `truenas_host`. `deactivate_storage` clears the entire cache for a host.

---

## 3. The `iscsi://` Path Model

### How QEMU Connects

The `path()` method returns a URI of the form:

```
iscsi://<portal_ip>/<iqn>/<lun_id>
```

Example:

```
iscsi://192.168.1.50/iqn.2005-10.org.freenas.ctl:proxmox-vm-100/0
```

QEMU implements libiscsi internally. When it receives an `iscsi://` path, it opens an iSCSI session directly from the QEMU process to the TrueNAS portal. No `iscsiadm` command is run, no kernel iSCSI session is created, and no `/dev/sdX` or `/dev/disk/by-path/` device node appears on the Proxmox host.

### How `path()` Works Internally

```perl
sub path {
    my ($class, $scfg, $volname, $storeid, $snapname) = @_;

    my $ext = _find_extent($scfg, $volname);
    my $t      = _api($scfg, 'GET', "/iscsi/target/id/$ext->{target_id}");
    my $iqn    = _basename($scfg) . ":$t->{name}";
    my $portal = _portal($scfg);
    return ("iscsi://$portal/$iqn/$ext->{lun_id}", $vmid, $vtype);
}
```

`_find_extent` calls `GET /iscsi/extent` to locate the extent by name, then `GET /iscsi/targetextent?extent=<id>` to find the LUN ID and target association. The IQN is assembled from the cached global basename (`GET /iscsi/global` → `basename` field) and the target name.

### activate_volume and deactivate_volume

Because QEMU manages the connection itself, `activate_volume` only verifies that the extent exists (catching configuration errors early) and logs readiness. It does not call `iscsiadm login` or any iSCSI session management command. `deactivate_volume` is a no-op.

### Constraints of the iscsi:// Model

- **No multipath**: libiscsi in QEMU does not do multipath. If the portal is unreachable, QEMU retries but does not fail over to a second portal. Multi-portal TrueNAS setups are not effective with this model. **Solved by a separate package**: `truenas-proxmox-multipath` (shipped in v3.2.0, #256) registers a second storage type, `truenas-multipath`, that uses kernel `iscsiadm` + `dm-multipath` instead of `iscsi://` — see [§10](#10-multipath-storage-type-truenas-multipath) below.
- **TPM disks excluded**: `swtpm` cannot use `iscsi://` URIs. Any disk assigned to a VM's TPM must be on a different storage type (e.g., local-lvm, directory).
- **No host-visible device**: Because there is no kernel iSCSI session, tools like `lsscsi`, `iscsiadm --mode session`, or `ls /dev/disk/by-path` will not show the disk on the Proxmox host. This is expected and correct.

---

## 4. API Flow — TrueNAS REST v2.0

This section covers the REST transport (`_api_rest`), used by TrueNAS CORE and
SCALE < 25.04. As of v4.0.0, `_api()` is a thin dispatcher that routes to
either this or the WebSocket transport (§5) based on the detected host
version — every call site in the plugin uses the same `_api($scfg, $method,
$path, $data)` signature shown below regardless of which one actually
handles it.

### Authentication

All requests use `Authorization: Bearer <token>` with the API key from `/etc/pve/priv/truenas-<storeid>.key`. Basic auth was removed in v3.0 (ADR-005). The API key is generated in TrueNAS under:

- SCALE: System Settings → API Keys → Add
- CORE 13: gear icon (top right) → API Keys → Add

`truenas_api_key` is listed in `sensitive-properties`, so PVE never writes it to `storage.cfg`. It passes the key to the plugin's `on_add_hook` and `on_update_hook_full` (`on_update_hook` on storage API 12), which write the file. `on_delete_hook` removes it. A key that is still in `storage.cfg` from before v4.4.0 works, and moves to the file on the next change.

Every entry point calls `_resolve_token`, which reads the file each time and makes that key the current one for the host. WebSocket connections are cached per host and key, so a changed key takes effect without a daemon restart. See [ADR-018](../.claude/cos/adrs/ADR-018-api-key-in-root-only-file.md).

### Transport

The plugin uses `LWP::UserAgent` with a 30-second timeout. A single `LWP::UserAgent` instance is created per `truenas_host` and cached in `$state->{$host}{ua}`. SSL verification is off by default (`truenas_ssl_verify => 0`) to accommodate self-signed certificates. When `truenas_ssl_verify` is false, `ssl_opts(verify_hostname => 0, SSL_verify_mode => 0)` is applied to the UA.

### The `_api` Function

All TrueNAS calls go through `_api($scfg, $method, $path, $data)`:

```perl
sub _api {
    my ($scfg, $method, $path, $data) = @_;

    my $url = "$scheme://$scfg->{truenas_host}/api/v2.0$path";
    my $req = HTTP::Request->new(uc($method) => $url);
    $req->header('Authorization' => "Bearer $token");
    $req->content(encode_json($data)) if defined $data;

    my $res = _ua($scfg)->request($req);
    die "TrueNAS API $method $path: " . $res->status_line unless $res->is_success;
    return decode_json($res->content);
}
```

On HTTP error, the function extracts the `message` field from the JSON response body, logs it via `syslog('err', ...)`, and dies with a descriptive string. HTTP 204 (No Content) responses — returned by most DELETE calls — return `undef` cleanly.

### Endpoints Used

| Operation | Method | Endpoint |
|---|---|---|
| Global iSCSI config | GET | `/iscsi/global` |
| List portals | GET | `/iscsi/portal` |
| List targets | GET | `/iscsi/target` |
| Get target by ID | GET | `/iscsi/target/id/{id}` |
| Create target | POST | `/iscsi/target` |
| Delete target | DELETE | `/iscsi/target/id/{id}` |
| List extents | GET | `/iscsi/extent` |
| Create extent | POST | `/iscsi/extent` |
| Delete extent | DELETE | `/iscsi/extent/id/{id}` |
| List targetextents (by target) | GET | `/iscsi/targetextent?target={id}` |
| List targetextents (by extent) | GET | `/iscsi/targetextent?extent={id}` |
| Create targetextent | POST | `/iscsi/targetextent` |
| Delete targetextent | DELETE | `/iscsi/targetextent/id/{id}` |
| Reload iSCSI service | POST | `/service/reload` |
| Get pool dataset | GET | `/pool/dataset?id={pool}` |
| Get zvol by ID | GET | `/pool/dataset/id/{encoded_path}` |
| List all zvols | GET | `/pool/dataset?type=VOLUME` |
| Create zvol | POST | `/pool/dataset` |
| Delete zvol | DELETE | `/pool/dataset/id/{encoded_path}` |

### URL Encoding for Dataset Paths

TrueNAS uses the full ZFS dataset path as the resource identifier in DELETE and GET by-ID calls. Forward slashes must be URL-encoded. The plugin uses `URI::Escape::uri_escape($path, "^A-Za-z0-9\\-_.~")` which encodes `/` as `%2F`:

```perl
my $enc = uri_escape("tank/proxmox/vdisks/vm-100-disk-0", "^A-Za-z0-9\\-_.~");
# Result: tank%2Fproxmox%2Fvdisks%2Fvm-100-disk-0
_api($scfg, 'DELETE', "/pool/dataset/id/$enc", { recursive => JSON::true });
```

### iSCSI Service Reload

After creating a new extent and targetextent, the plugin calls:

```perl
_api($scfg, 'POST', '/service/reload', { service => 'iscsitarget' });
```

This signals TrueNAS to reload its iSCSI configuration so the new LUN is visible to connecting initiators. The reload is non-fatal — if it fails, a warning is logged but `alloc_image` still succeeds.

---

## 5. API Flow — TrueNAS WebSocket JSON-RPC 2.0 (v4.0.0+)

TrueNAS SCALE 25.04 deprecates the REST API used in §4; SCALE 26.x removes it
entirely. TrueNAS CORE has no such plans — it stays on REST indefinitely. This
section covers the WebSocket JSON-RPC 2.0 transport added in v4.0.0 to keep
the plugin working on SCALE 25.04+, and how it coexists with §4's REST path
for CORE and older SCALE. Full design rationale and live-verification history:
[ADR-012](../.claude/cos/adrs/ADR-012-websocket-transport-v4.md) (Accepted).

### Transport auto-detection

`_api()` is a dispatcher, not an implementation:

```perl
sub _api {
    my ($scfg, $method, $path, $data) = @_;
    return _transport($scfg) eq 'ws'
        ? _api_ws($scfg, $method, $path, $data)
        : _api_rest($scfg, $method, $path, $data);
}
```

`_transport()` makes one REST call (`GET /system/version` — REST remains
available for this purpose on every supported version) and caches the result
per host. It distinguishes CORE from SCALE by version-string **magnitude**,
not the `/system/product_type` endpoint — that field returns the license tier
(`COMMUNITY_EDITION`, etc.), not the product family, and using it was a real
bug caught during implementation (ADR-012). SCALE uses calendar versioning
(`TrueNAS-25.04.2.6`); CORE has only ever used a small integer major
(`TrueNAS-13.0-U6.1`). A parsed major of 24+ is unambiguously SCALE; within
that, `>= 25.04` selects the WebSocket transport.

If the call fails (TrueNAS unreachable or restarting, or a wrong key), REST is
used for now and detection runs again after 60 s, with a warning in the log.
A changed key detects again at once. Before v4.4.2 the failure was cached for
the life of the process, so a long-running `pvestatd` or `pvedaemon` could
stay on REST against SCALE 25.04+ (#352). Detection itself still needs REST,
so it cannot work on a TrueNAS that has removed REST (SCALE 26).

Every call site in the plugin (`alloc_image`, `free_image`, `path`, the
snapshot family, etc.) is unchanged — they all still call `_api($scfg,
$method, $path, $data)` exactly as in §4, regardless of which transport
actually handles it.

### Connection and authentication

`_ws_connect($scfg)` opens (and caches, per host, alongside the REST UA
object) a single `AnyEvent::WebSocket::Client` connection to
`wss://<host>/api/current`, used in blocking style (`->recv` on a condvar) to
match the plugin's per-invocation lifecycle — no persistent event loop, same
as the REST path's one-shot `LWP::UserAgent` calls.

Authentication is `auth.login_with_api_key` — a single positional
`[api_key]` param, no username needed. This is deliberately **not** the
newer `auth.login_ex`, even though that's the more future-proof call:
`login_ex` requires a `username` field the plugin has no way to know for an
arbitrary API key (the storage settings only ever ask for the key itself), and live
testing found it fails unpredictably depending on which account happens to
own a given key (ADR-012 has the full story, including a real TrueNAS
auth-state bug hit while testing `login_ex` retries on one connection).

### The JSON-RPC envelope

No dedicated JSON-RPC library — the envelope is a plain hash, built and
parsed with the same `JSON` module §4's REST path already depends on:

```perl
# Request
{ jsonrpc => '2.0', id => $id, method => $method, params => $params // [] }

# Response
{ id => $id, result => ... }              # success
{ id => $id, error => { code, message, data => { reason, ... } } }  # failure
```

One real Perl gotcha worth knowing before touching this code:
`JSON`'s `decode_json` turns a JSON `true`/`false` into a blessed
`JSON::PP::Boolean` object, not a plain `1`/`0` — `ref()` on it is truthy. A
naive `!ref($x) || ...` truthiness check will try to hash-dereference it and
die. Check `ref($x) eq 'HASH'` explicitly before assuming a non-hash JSON-RPC
result is a plain scalar.

### Method mapping

`_api_ws` translates each REST-style `(method, path, data)` call from §4's
endpoint table onto its JSON-RPC equivalent:

| REST (§4) | JSON-RPC method |
|---|---|
| `GET /iscsi/global` | `iscsi.global.config` |
| `GET /iscsi/portal` | `iscsi.portal.query` |
| `GET`/`POST /iscsi/target` | `iscsi.target.query` / `.create` |
| `GET`/`DELETE /iscsi/target/id/{id}` | `iscsi.target.query` (id-filtered) / `.delete` |
| `GET`/`POST /iscsi/targetextent` | `iscsi.targetextent.query` / `.create` |
| `DELETE /iscsi/targetextent/id/{id}` | `iscsi.targetextent.delete` — **positional** `(id, force)` |
| `GET`/`POST /iscsi/extent` | `iscsi.extent.query` / `.create` |
| `DELETE /iscsi/extent/id/{id}` | `iscsi.extent.delete` — **positional** `(id, remove, force)`, not `(id, {force=>bool})` |
| `POST /service/reload` | `service.reload` |
| `GET`/`POST /pool/dataset` | `pool.dataset.query` / `.create` |
| `GET`/`DELETE /pool/dataset/id/{id}` | `pool.dataset.query` (id-filtered) / `.delete` — `[id, {recursive,force}]` |
| `POST /pool/dataset/id/{id}/rename` | `pool.dataset.rename` — `(id, {new_name, recursive, force})`, SCALE 25.10+ only (§7a) |
| `GET`/`POST /zfs/snapshot` | `zfs.snapshot.query` / `.create` |
| `DELETE /zfs/snapshot/id/{id}` | `zfs.snapshot.delete` |
| `POST /zfs/snapshot/rollback` | `zfs.snapshot.rollback` — positional `(id, options)` |

The two **positional** rows are the ones that actually broke during live
testing — `iscsi.extent.delete` in particular looks like it should take a
REST-style options hash in position 2 (matching `pool.dataset.delete`'s real
shape one row below it), but doesn't. Every row in this table is
live-confirmed against a real TrueNAS SCALE host, both directions
(create-then-delete leaves zero orphans) — see ADR-012 for the full
verification log, including the CORE regression check that confirms this
dispatcher doesn't affect hosts that never touch WebSocket at all.

No job-polling logic is needed for any of the above — every one of these
calls is synchronous on the TrueNAS side, confirmed both by TrueNAS's own API
docs and by live testing.

### Multipath inherits this for free

`TrueNASMultipath.pm` (§10) calls `PVE::Storage::Custom::TrueNAS::_api(...)`
directly — a fully-qualified sub call, not an overridable method — for every
operation except its four multipath-specific overrides, none of which touch
the TrueNAS API. It needed zero code changes to work over WebSocket, and
this has been confirmed live, not just by inspection — see §10.

---

## 6. alloc_image Deep Dive

`alloc_image($class, $storeid, $scfg, $vmid, $fmt, $name, $size_kb)` is called by PVE when a new virtual disk is created.

### Step 1: Name Resolution

If `$name` is not supplied, `find_free_diskname` (base-class method) generates `vm-<vmid>-disk-<N>` where `N` is the lowest unused integer. Only `raw` format is accepted.

### Step 2: Zvol Creation

```perl
_api($scfg, 'POST', '/pool/dataset', {
    name    => "$prefix/$name",   # e.g. tank/proxmox/vdisks/vm-100-disk-0
    type    => 'VOLUME',
    volsize => $size_kb * 1024,   # API takes bytes
    sparse  => JSON::true,
});
```

`$prefix` is assembled by `_zvol_prefix`: `truenas_pool` + optionally `/ truenas_dataset`. Sparse provisioning is always on.

### Step 3: iSCSI Extent Creation

```perl
_api($scfg, 'POST', '/iscsi/extent', {
    name => $name,                        # e.g. vm-100-disk-0
    type => 'DISK',
    disk => "zvol/$prefix/$name",         # zvol/ prefix required by TrueNAS
    ro   => JSON::false,
});
```

The extent name matches the volume name exactly. This 1:1 naming is load-bearing — `_find_extent` searches extents by name.

### Step 4: Per-VM Target Resolution

`_resolve_vm_target($scfg, $vmid)` returns `{ id, iqn }`. If the target does not yet exist, it is created here. LUN ID assignment (`_next_lun_id`): queries `GET /iscsi/targetextent?target=<id>` and returns the lowest unused non-negative integer.

### Step 5: targetextent Creation

```perl
_api($scfg, 'POST', '/iscsi/targetextent', {
    target => $target_id,
    extent => $extent_id,
    lunid  => $lun_id,
});
```

### Step 6: Service Reload and Return

`_reload_iscsi` triggers the TrueNAS iSCSI service reload. The function returns `$name`, which PVE stores in the VM config.

### Rollback on Failure

The current implementation does not explicitly roll back a partially-created extent if targetextent creation fails — the extent and zvol remain on TrueNAS. ADR-004 documents the intended `eval {}` rollback pattern. This is tracked as a known gap in issue #250.

---

## 7. free_image Deep Dive

`free_image($class, $storeid, $scfg, $volname, $isBase)` is called when a disk is deleted. The deletion order is deliberately sequenced to avoid dangling references.

### Step 1: Locate the Extent

`_find_extent($scfg, $volname)` calls `GET /iscsi/extent` (by name) then `GET /iscsi/targetextent?extent=<id>`. Returns `{ extent_id, targetextent_id, lun_id, target_id }`. If no extent exists, a warning is logged and extent removal is skipped.

### Step 2: Unmap the targetextent

```perl
_api($scfg, 'DELETE', "/iscsi/targetextent/id/$ext->{targetextent_id}");
```

This must happen before the extent DELETE. Removing the targetextent severs this LUN's association without affecting the target session or other LUNs on the same target — critical for the live-migration case.

### Step 3: Delete the Extent

```perl
_api($scfg, 'DELETE', "/iscsi/extent/id/$ext->{extent_id}", { force => JSON::true });
```

`force=true` is required to delete an extent that may still have a residual QEMU libiscsi session open (e.g., detached disk on a running VM).

### Step 4: Clean Up the Per-VM Target if Empty

`_maybe_cleanup_vm_target($scfg, $vmid, $target_id)` queries `GET /iscsi/targetextent?target=<id>` after the targetextent was removed. If no mappings remain, `DELETE /iscsi/target/id/<id>` removes the empty target.

### Step 5: Delete the Zvol

```perl
my $enc = uri_escape($zvol, "^A-Za-z0-9\\-_.~");
_api($scfg, 'DELETE', "/pool/dataset/id/$enc", { recursive => JSON::true });
```

`recursive=true` handles any ZFS snapshots under the zvol. Zvol deletion is last — if it fails, the error propagates after extent and targetextent are already cleaned up.

---

## 7a. rename_volume Deep Dive (v4.1.0+, SCALE 25.10+ only)

`rename_volume($class, $scfg, $storeid, $source_volname, $target_vmid, $target_volname)` backs **Disk Action → Reassign Owner** and `qm disk move <vmid> <disk> --target-vmid <N>` ([#327](https://github.com/TheGrandWazoo/freenas-proxmox/issues/327)). PVE calls it under `cluster_lock_storage`, with the source VM stopped or the disk unused (`unusedN`), and only after `volume_has_feature('rename')` returned true.

### Why it is version-gated

Only TrueNAS SCALE 25.10 has a public zvol rename call, `pool.dataset.rename(id, {new_name, recursive, force})`. CORE 13, SCALE 24.10 and 25.04 have none (checked live). `volume_has_feature('rename')` is true only for `vm-<id>-disk-<n>` images (not snapshots, base images, cloud-init or RAM state) on a host where `_has_dataset_rename()` sees 25.10+. Everywhere else PVE refuses before calling the plugin, with *Storage does not support moving of this disk to another VM*.

`pool.dataset.rename` refuses unless `force` is true, and with `force` it does **no** in-use check (middleware 25.10 `plugins/pool_/dataset.py`). So the plugin runs its own checks before changing anything:

- the source zvol exists, and the target zvol name is free;
- no iSCSI extent already has the target name;
- no extent other than the plugin's own points at the source zvol.

### Steps

Each VM has its own target (§2), so a reassign has to move the LUN as well as rename the zvol:

1. **Unmap and delete the source extent.** `DELETE /iscsi/targetextent/id/<id>` (force) for each mapping, then `DELETE /iscsi/extent/id/<id>` (force). The zvol is kept.
2. **Rename the zvol.** `POST /pool/dataset/id/<enc>/rename` → `pool.dataset.rename` with `force: true`, `recursive: false`. ZFS snapshots move with the zvol.
3. **Map it on the target VM.** `POST /iscsi/extent` on `zvol/<new path>`, `_resolve_vm_target($target_vmid)` (creating `proxmox-vm-<N>` if needed), then `POST /iscsi/targetextent` on the next free LUN.
4. **Remove the source VM's target** if that was its last disk (`_maybe_cleanup_vm_target`), then reload iSCSI.

The order is deliberate: by step 2, no extent of ours points at the zvol any more. Updating the extent in place instead (`iscsi.extent.update` with a new `disk`) would keep the NAA, but it would rename a zvol that SCST still has open.

### Rollback on Failure

Every step pushes an undo closure **before** its call. On failure they run in reverse, each in its own `eval`, so one failed undo does not stop the rest, and then the original error is raised.

Writes are never retried, and a write can fail after TrueNAS applied it: the reply was lost to a timeout or a closed WebSocket. So an undo step does not assume whether its call took effect. It checks what TrueNAS has now, and does only what is missing ([#349](https://github.com/TheGrandWazoo/freenas-proxmox/issues/349), v4.4.3):

| Undo for | Checks, then |
|---|---|
| step 1: source unmap and extent delete | finds the extent named for the source; recreates it on the original zvol only if it is gone; maps it again on each original target where it is not mapped (same LUN if still free, else the next free one) |
| step 2: rename | renames the zvol back only if it is under the new name and not the old one; if it is under neither, logs `rollback step failed` and leaves it |
| step 3: new extent and mapping | deletes the extent with the target name, if there is one (`force` also drops its mapping) |

An empty target created for the target VM in step 3 is removed last.

| Failed at | Undone |
|---|---|
| unmapping the source | the extent is mapped again if the unmap took effect |
| deleting the source extent | the extent is recreated if the delete took effect, then mapped again on its target and LUN |
| rename | the zvol is renamed back if the rename took effect; the source extent is restored |
| new extent | the new extent is deleted if it was created; the zvol is renamed back; the source is restored |
| new mapping | new extent deleted, zvol renamed back, source restored |

Before v4.4.3 each undo step was added only after its call returned. A lost rename reply then left the zvol under the new name, while the rollback recreated the source extent on the old name, which no longer existed.

A recreated extent gets a new NAA, so on multipath the disk comes back with a new WWID. That is harmless because the disk is not in use.

### Multipath

`TrueNASMultipath::rename_volume` first flushes this node's `/dev/mapper/<old wwid>` map (`multipath -f`). If the flush fails, the disk is still open on this node, so it stops before any change. It then calls the base class. The disk comes back with a new extent, so a new WWID, and `activate_volume` rescans the target (`iscsiadm -m node -T <iqn> -R`). A reassigned LUN therefore shows up even when the target VM is running and already has a session to its target.

---

## 8. Build Pipeline and Version/Channel Routing

### Single-Repo Architecture (ADR-001)

All build and packaging logic lives in `.github/workflows/build.yml`. The old two-repo dispatch approach (this repo → `freenas-proxmox-packer`) was eliminated. Files are embedded in the `.deb` at build time; no `git clone` or `patch` runs at install time.

### Four-Job Pipeline

```
lint → build → security → publish
```

**Job 1: Lint**
- `perl -c -I/tmp/pve-stub perl5/PVE/Storage/Custom/TrueNAS.pm` — syntax check with PVE module stubs
- `perlcritic --profile .perlcriticrc` — static analysis at severity 4
- `shellcheck --severity=warning packaging/DEBIAN/postinst packaging/DEBIAN/postrm`

**Job 2: Build**
- Reads `our $VERSION` from `TrueNAS.pm` as the base version (ADR-006)
- Resolves version string and target channel based on `$GITHUB_REF`
- Generates `dist/DEBIAN/control` from `packaging/DEBIAN/control.j2` via `sed`
- Runs `dpkg-deb -Zgzip --build dist <deb_file>`
- Uploads the `.deb` as a workflow artifact (30-day retention)

**Job 3: Security**
- Trivy filesystem scan (secrets + misconfig) on the repository
- Trivy scan of extracted `.deb` contents (vuln + secret)
- Both scans use `exit-code: 1` — HIGH or CRITICAL findings fail the pipeline

**Job 4: Publish**
- Skipped for PRs and branches with `channel=none`
- Cloudsmith `deb` push to the resolved repo (parallel channel, transitional)
- GitHub Pages apt repo update: `.deb` added to `pool/v{major}/`, `Packages.gz` and signed `InRelease` regenerated for the relevant dist tracks, committed to `gh-pages` branch
- On tagged releases: creates a draft GitHub Release with the `.deb` attached

### Version String Logic

| Git ref | Debian version string | Channel | Cloudsmith repo | GitHub Pages dist |
|---|---|---|---|---|
| `refs/tags/v3.0.0` | `3.0.0-1` | stable | `truenas-proxmox` | `v3` |
| `refs/heads/main` (current stable major) | `3.0.0~beta+abc1234` | testing | `truenas-proxmox-testing` | — |
| `refs/heads/next` (in-progress next major) | `3.0.0~alpha+abc1234` | development | `truenas-proxmox-snapshots` | — |
| `refs/heads/release/*.x` (archived majors) | `3.0.0~alpha+abc1234` | development | `truenas-proxmox-snapshots` | — |
| feature branches, PRs | `3.0.0~dev+abc1234` | none | not published |

Branch naming is role-based, not version-numbered — see [ADR-013](../.claude/cos/adrs/ADR-013-branching-strategy.md).
`master` was retired (renamed to `archive/v2-legacy`) as part of that change.

The tilde (`~`) in the Debian version sorts below the base version in `dpkg`, guaranteeing pre-release builds never auto-upgrade over a stable release.

### Running the Build Locally

```bash
# Install dependencies
sudo apt-get install -y libperl-critic-perl shellcheck libwww-perl libjson-perl liburi-perl

# Create PVE stubs
mkdir -p /tmp/pve-stub/PVE/Storage
printf 'package PVE::SafeSyslog;\nuse Exporter "import";\nour @EXPORT = qw(syslog);\nsub syslog {}\n1;\n' \
  > /tmp/pve-stub/PVE/SafeSyslog.pm
printf 'package PVE::Tools;\nuse Exporter "import";\nour @EXPORT_OK = qw(run_command);\nsub run_command {}\n1;\n' \
  > /tmp/pve-stub/PVE/Tools.pm
printf 'package PVE::Storage::Plugin;\nsub new {}\nsub register {}\nsub lookup_types { [] }\nsub properties { {} }\nsub options { {} }\n1;\n' \
  > /tmp/pve-stub/PVE/Storage/Plugin.pm

# Syntax check + lint
perl -c -I/tmp/pve-stub perl5/PVE/Storage/Custom/TrueNAS.pm
perlcritic --profile .perlcriticrc perl5/PVE/Storage/Custom/TrueNAS.pm
shellcheck --severity=warning packaging/DEBIAN/postinst packaging/DEBIAN/postrm

# Build the package
VERSION="3.0.0-dev"
mkdir -p dist/DEBIAN dist/usr/share/freenas-proxmox
sed "s/\${VERSION}/$VERSION/" packaging/DEBIAN/control.j2 > dist/DEBIAN/control
cp packaging/DEBIAN/postinst packaging/DEBIAN/postrm dist/DEBIAN/
chmod 0755 dist/DEBIAN/postinst dist/DEBIAN/postrm
cp perl5/PVE/Storage/Custom/TrueNAS.pm dist/usr/share/freenas-proxmox/TrueNAS.pm
cp ui/truenas-storage.js               dist/usr/share/freenas-proxmox/truenas-storage.js
sudo dpkg-deb -Zgzip --build dist freenas-proxmox_${VERSION}_all.deb
```

---

## 9. Debugging Guide

### Layer Model

Errors fall into one of four distinct layers:

```
PVE task / VM operation
  └─ Plugin (TrueNAS.pm) — syslog "TrueNASPlugin: ..."
       └─ TrueNAS REST API — HTTP errors, JSON responses
            └─ iSCSI / QEMU libiscsi — QEMU logs, dmesg
                 └─ ZFS — TrueNAS ZFS pool logs
```

### Plugin Logs (Layer 1)

```bash
# All plugin messages
grep -i 'TrueNASPlugin' /var/log/syslog

# Follow live
tail -f /var/log/syslog | grep -i TrueNAS
```

Log levels: `info` (normal operation), `warning` (non-fatal issues), `err` (fatal — operation dies).

Example sequence for a successful `alloc_image`:

```
TrueNASPlugin: alloc_image: creating zvol tank/proxmox/vdisks/vm-100-disk-0 (34359738368 bytes) for VM 100
TrueNASPlugin: Created per-VM target: iqn.2005-10.org.freenas.ctl:proxmox-vm-100 (id=42)
TrueNASPlugin: alloc_image: vm-100-disk-0 ready at lun 0 on iqn.2005-10.org.freenas.ctl:proxmox-vm-100
```

### PVE Task Logs (Layer 1)

```bash
# Recent storage tasks
pvesh get /nodes/<nodename>/tasks --limit 50 | grep -i storage

# Specific task log
pvesh get /nodes/<nodename>/tasks/<upid>/log

# VM start failures
tail -f /var/log/pve/qemu-server/<vmid>.log
```

### TrueNAS API Errors (Layer 2)

Common errors and causes:

| Error | Likely cause |
|---|---|
| `401 Unauthorized` | API key missing, revoked, or wrong |
| `404 Not Found` on extent DELETE | Extent already deleted or never created |
| `422 Unprocessable Entity` | Payload validation error — check TrueNAS system log for detail |
| `500 Internal Server Error` | TrueNAS-side error — check TrueNAS system log |
| Connection refused / timeout | TrueNAS host unreachable; check `truenas_host` or `truenas_portal_ip` |

**Probe the API manually:**

```bash
# Test connectivity and auth
curl -sk -H "Authorization: Bearer <token>" \
  https://<truenas_host>/api/v2.0/iscsi/global | python3 -m json.tool

# List all extents
curl -sk -H "Authorization: Bearer <token>" \
  https://<truenas_host>/api/v2.0/iscsi/extent | python3 -m json.tool

# List all targetextents
curl -sk -H "Authorization: Bearer <token>" \
  https://<truenas_host>/api/v2.0/iscsi/targetextent | python3 -m json.tool
```

### Dangling Resources (Layer 2)

If `alloc_image` fails partway through, orphaned extents may remain on TrueNAS. Identify unmapped extents:

```bash
# Get all extent IDs
curl -sk -H "Authorization: Bearer $TOKEN" \
  https://<truenas>/api/v2.0/iscsi/extent | python3 -c \
  "import json,sys; [print(e['id'],e['name']) for e in json.load(sys.stdin)]"

# Get all mapped extent IDs
curl -sk -H "Authorization: Bearer $TOKEN" \
  https://<truenas>/api/v2.0/iscsi/targetextent | python3 -c \
  "import json,sys; [print(te['extent']) for te in json.load(sys.stdin)]"
```

Manual cleanup of a dangling extent:

```bash
curl -sk -X DELETE -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"force": true}' \
  https://<truenas>/api/v2.0/iscsi/extent/id/<id>
```

### iSCSI / QEMU Connection Issues (Layer 3)

```bash
tail -f /var/log/pve/qemu-server/<vmid>.log
```

Common libiscsi errors:

| Error | Meaning |
|---|---|
| `Failed to connect to iSCSI portal` | Portal IP wrong, TrueNAS iSCSI service not running, or firewall |
| `Initiator has no access to this target` | Initiator group does not include the Proxmox node's IQN |
| `LUN not found` | Extent not mapped, or iSCSI service not reloaded after extent creation |
| `Target not found` | IQN mismatch — check `_basename()` vs TrueNAS's actual global basename |

Check the Proxmox node's initiator IQN:

```bash
cat /etc/iscsi/initiatorname.iscsi
```

### Plugin Not Loading

```bash
grep -i 'TrueNAS\|Storage::Custom\|Can.t locate' /var/log/syslog

# Verify syntax directly
perl -c /usr/share/perl5/PVE/Storage/Custom/TrueNAS.pm

# Check required Perl modules
dpkg -l libwww-perl libjson-perl liburi-perl libio-socket-ssl-perl
```

### Install / Removal Log

```bash
cat /var/log/freenas-proxmox-install.log
```

---

## 10. Multipath Storage Type (`truenas-multipath`)

Ships as a separate package, `truenas-proxmox-multipath` (v3.2.0+, #256), because it pulls in `open-iscsi` and `multipath-tools` — dependencies the default single-path model in §3 doesn't need. `TrueNASMultipath.pm` extends `TrueNAS.pm` (`use base qw(PVE::Storage::Custom::TrueNAS)`) and registers as PVE storage type `truenas-multipath`, adding one new config field (`truenas_portals`, a comma-separated list of iSCSI portal IPs) on top of everything `TrueNAS.pm` already declares.

### What it overrides vs. inherits

Everything in §6–§7 (`alloc_image`, `free_image`, zvol/extent/target lifecycle) is **inherited unchanged** — `TrueNASMultipath.pm` calls the shared `PVE::Storage::Custom::TrueNAS::_api(...)` helper directly (a fully-qualified sub call, not a virtual method), so any future transport change to that helper (e.g. the WebSocket work in [ADR-012](../.claude/cos/adrs/ADR-012-websocket-transport-v4.md)) applies to multipath automatically with no separate implementation work. **Confirmed live 2026-08-31**, not just by code inspection: a full `alloc_image`/`activate_volume`/`path`/`deactivate_volume`/`free_image` cycle against a WebSocket-transport SCALE host (`.92`, 25.04.2.6) worked with zero code changes to this file — see ADR-012's Consequences section.

When the transport's internals were rewritten for v4.0.1 ([ADR-014](../.claude/cos/adrs/ADR-014-websocket-transport-library-change.md), fixing #290 — `AnyEvent::WebSocket::Client` deadlocked inside `pveproxy`/`pvedaemon`'s own `AnyEvent` reactor), this inheritance claim was re-checked **through the real daemon, not a standalone script** — the #290 root cause was specifically that standalone-script tests can't see daemon-context deadlocks. A real disk was allocated and a real VM started against `.92` via `pveproxy`'s actual HTTP API, producing a genuine 2-path `dm-multipath` device, then torn down cleanly via the same API — all with zero changes to `TrueNASMultipath.pm`. See ADR-014's "Multipath, specifically, through the real daemon" section for the full trace.

Only four methods are overridden, replacing the `iscsi://` model from §3 with a kernel iSCSI + `dm-multipath` model:

- **`path`** — returns `/dev/mapper/<wwid>` instead of an `iscsi://` URI. The WWID is derived from the extent's TrueNAS NAA identifier.
- **`qemu_blockdev_options`** — delegates to `PVE::Storage::Plugin::qemu_blockdev_options` (the `host_device` blockdev type for a real block device), since `TrueNAS.pm`'s override returns an `iscsi://` blockdev that doesn't apply here.
- **`activate_volume`** — logs into *every* configured portal via `iscsiadm -m node -T <iqn> -p <portal>:3260 --login`, signals `multipathd reconfigure`, then polls for `/dev/mapper/<wwid>` to appear before returning. Unlike `TrueNAS.pm`'s no-op `activate_volume` (§3), this one does real session/device work.
- **`deactivate_volume`** — flushes the multipath device (`multipath -f <wwid>`) then logs out of every portal.

### Path failover behavior (confirmed via live testing, 2026-08-29)

`multipath.conf`'s managed stanza (injected by `postinst` between tagged markers) sets `path_grouping_policy multibus` — all portals sit in one priority group, all active simultaneously, rather than active/passive failover groups. Live-tested against a real two-portal TrueNAS SCALE host:

- Both paths show `active ready running` under one group in `multipath -ll`
- Logging out one portal's iSCSI session (simulating a path failure) drops it from the map immediately; the device stays readable on the surviving path with no I/O interruption
- Logging back in, `multipathd` re-adds the path automatically — no manual `multipath -r`/reconfigure needed

### Constraint this does *not* solve

Live multipath failover requires the VM's disk to actually be activated (i.e., the VM running or a disk hotplug in progress) — `activate_volume` is what triggers the `iscsiadm`/`multipathd` work. A storage that's configured but never activated has no kernel sessions or mapper device yet, same as any lazily-activated PVE storage.

---

## 11. Contributing

### Quick Iteration on a Live Proxmox Node

For changes to `TrueNAS.pm` only:

```bash
scp perl5/PVE/Storage/Custom/TrueNAS.pm \
    root@<proxmox-node>:/usr/share/perl5/PVE/Storage/Custom/TrueNAS.pm
ssh root@<proxmox-node> "pvedaemon restart && pveproxy restart"
```

For UI changes (`truenas-storage.js`):

```bash
scp ui/truenas-storage.js \
    root@<proxmox-node>:/usr/share/pve-manager/js/truenas-storage.js
# Hard-refresh browser (Ctrl+Shift+R) — no service restart needed
```

### Coding Standards

**Perl:**
- `use strict` and `use warnings` — no exceptions
- All TrueNAS API calls through `_api()` — never raw `LWP::UserAgent` outside that function
- Multi-step operations must use `eval {}` rollback: if step N fails, undo steps 1 through N-1 in reverse before dying (ADR-004)
- `JSON::true` / `JSON::false` for boolean JSON fields

**Shell (`postinst`/`postrm`):**
- `set -e` at top
- All output via the `log()` function (writes to `$LOG_FILE`)
- Operations must be idempotent — check before acting
- `shellcheck --severity=warning` must pass

### Branch and PR Workflow

1. Open a GitHub issue before writing code
2. Branch from `main` (the current stable major) or `next` (in-progress next major) — see [ADR-013](../.claude/cos/adrs/ADR-013-branching-strategy.md) for the branching model: `git checkout -b feature/short-description`
3. Run lint locally before pushing
4. Open a PR against `main`/`next` as appropriate — CI runs lint → build → security automatically
5. Close the issue with commit SHA and version when the change ships

### Architecture Decision Records

Major design decisions live in `.claude/cos/adrs/`. Check before making changes that affect the plugin's architecture, auth model, build pipeline, or supported platform matrix.

| ADR | Decision |
|---|---|
| ADR-001 | Consolidate build pipeline into this repo; no install-time git clone |
| ADR-002 | Full `PVE::Storage::Custom` plugin; no ZFSPlugin.pm or pvemanagerlib.js patches |
| ADR-003 | Superseded by ADR-010 |
| ADR-004 | `eval {}` rollback pattern for all multi-step TrueNAS operations |
| ADR-005 | Bearer token (API key) as primary auth; basic auth removed in v3.0 |
| ADR-006 | Superseded by ADR-013 (branch-mapping section only) — semver scheme still in effect |
| ADR-007 | v2.x keeps `FreeNAS` naming; v3.x uses `TrueNAS` everywhere |
| ADR-008 | Superseded by ADR-009 |
| ADR-009 | v3.1.x drops PVE 8 (PVE 9+ only); WebSocket transport work reserved for a major version bump (v4.0.0) |
| ADR-010 | GitHub Pages apt repo with per-major-version dist tracks (`v3`, `main`/`v2` for backward compat) |
| ADR-011 | Optional feature packages (e.g. multipath) distributed via apt components, not separate repos |
| ADR-012 | WebSocket JSON-RPC 2.0 transport for v4.0.0 — see §5 above |
| ADR-013 | Role-based branch naming (`main`/`next`, `release/N.x` reserved for archived majors) — see [Branch and PR Workflow](#branch-and-pr-workflow) above |
| ADR-014 | WebSocket transport rewritten on `Protocol::WebSocket` + `IO::Socket::SSL` (no AnyEvent) |
| ADR-015 | Reserved for detaching from the fork network (#322) |
| ADR-016 | `status()` reports the storage's own dataset, not the pool root |
| ADR-017 | dpkg file trigger restores the web UI script tag after a `pve-manager` upgrade |
| ADR-018 | API key kept in `/etc/pve/priv/truenas-<storeid>.key`, not `storage.cfg` |

---

## Key File Reference

| File | Purpose |
|---|---|
| [perl5/PVE/Storage/Custom/TrueNAS.pm](../perl5/PVE/Storage/Custom/TrueNAS.pm) | Main plugin — all storage operations |
| [ui/truenas-storage.js](../ui/truenas-storage.js) | Ext.js UI panel for the `truenas` storage type |
| [packaging/DEBIAN/postinst](../packaging/DEBIAN/postinst) | Install script — copies files, injects script tag, restarts PVE |
| [packaging/DEBIAN/postrm](../packaging/DEBIAN/postrm) | Removal script — reverses postinst changes |
| [packaging/DEBIAN/control.j2](../packaging/DEBIAN/control.j2) | Debian package control file template |
| [.github/workflows/build.yml](../.github/workflows/build.yml) | Full CI/CD pipeline |
| [.claude/cos/adrs/](../.claude/cos/adrs/) | Architecture Decision Records |
