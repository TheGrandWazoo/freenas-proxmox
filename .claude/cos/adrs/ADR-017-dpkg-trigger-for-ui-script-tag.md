# ADR-017: dpkg Trigger to Restore the Web UI Script Tag

**Date**: 2026-12-28
**Status**: Accepted
**Deciders**: Kevin Adams
**Issue**: [#335](https://github.com/TheGrandWazoo/freenas-proxmox/issues/335)
**Release**: v4.2.1

## Context

The web UI panel is loaded by one `<script>` tag that `postinst` adds to
`/usr/share/pve-manager/index.html.tpl`, a file owned by `pve-manager`.
`truenas-proxmox-multipath` adds a second one.

Every `pve-manager` upgrade replaces that file, and the tags are lost. The
panel then disappears from the web UI until the plugin is next installed or
upgraded. This was seen live on 2026-12-27, going from `pve-manager` 9.2.21
to 9.3.1 with plugin 4.2.0-1. Storages, VMs and the CLI are not affected.

v2.x had dpkg triggers, because it patched three PVE files. v3.0 dropped the
patches and the triggers together, and the project then followed a "no dpkg
triggers" rule. The one-line template edit still needed a trigger.

## Decision

Both packages declare a file trigger on the template:

```
interest-noawait /usr/share/pve-manager/index.html.tpl
```

When dpkg calls `postinst triggered`, the script **only puts the tag back**
if it is missing. It does not copy files and does not restart services.

- **No restart.** `pveproxy` reads the template again for every page load
  (checked in `PVE/Service/pveproxy.pm` on PVE 9.3.1), and `pve-manager`
  reloads its own daemons when it is upgraded.
- **`noawait`.** `pve-manager` must not wait for this plugin to finish its
  own configuration.
- **A template we can't edit is a warning, not an error.** If the file is
  gone or has no `pvemanagerlib.js` line, the script logs a warning and
  exits 0. A missing UI panel must never leave a PVE upgrade half
  configured. The same now applies to a normal install.

This replaces the "no dpkg triggers" rule with a narrower one: a trigger may
only restore the script tag.

## Consequences

**Positive**
- The panel survives PVE upgrades with no action from the user.

**Negative**
- The fix has to be installed before the PVE upgrade, or in the same `apt`
  run. A node that already lost the panel gets it back when it installs
  v4.2.1.
- If PVE renames the template or `pvemanagerlib.js`, the panel is lost with
  only a logged warning. Before, the install failed if the file was missing.

## Alternatives considered

1. **Document `apt install --reinstall` after each PVE upgrade.** Users only
   find out after the panel is gone. Rejected.
2. **An apt hook (`DPkg::Post-Invoke`).** Runs after every apt call and is
   skipped when `dpkg` is used directly. Rejected.
3. **A systemd path unit watching the file.** More moving parts for the same
   result. Rejected.
4. **Rely on the dialog PVE 9.3 generates for third-party plugins.** It has
   none of our field layout or help, and we have only seen it on 9.3, not
   checked it on earlier PVE 9 releases. Rejected for now.
