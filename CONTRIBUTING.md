# Contributing to truenas-proxmox

Thank you for your interest in contributing. This document covers how to report bugs, request features, and submit code.

## Table of Contents

- [Code of Conduct](#code-of-conduct)
- [Reporting Bugs](#reporting-bugs)
- [Requesting Features](#requesting-features)
- [Development Setup](#development-setup)
- [Submitting Changes](#submitting-changes)
- [Coding Standards](#coding-standards)
- [Branch Strategy](#branch-strategy)

---

## Code of Conduct

Be respectful. This is a community project maintained in spare time. Constructive criticism is welcome; hostility is not.

---

## Reporting Bugs

Use the [bug report issue template](https://github.com/TheGrandWazoo/truenas-proxmox/issues/new?template=bug_report.md).

Before filing:
- Check existing [open and closed issues](https://github.com/TheGrandWazoo/truenas-proxmox/issues?q=is%3Aissue) for duplicates
- Reproduce the issue on the latest release if possible

**Always include:**
- Proxmox VE version (`proxmox-ve` package version)
- TrueNAS version and type (CORE / SCALE)
- Plugin version (`dpkg -l truenas-proxmox`)
- Relevant log lines (`journalctl -u pvedaemon -u pvestatd | grep TrueNASPlugin`)
- The storage configuration (`/etc/pve/storage.cfg` section; remove any `truenas_api_key` line)

---

## Requesting Features

Use the [feature request issue template](https://github.com/TheGrandWazoo/truenas-proxmox/issues/new?template=feature_request.md).

Feature requests are evaluated against the project roadmap. Large changes should be discussed in an issue before a pull request is opened.

---

## Development Setup

### What You Need

- A Proxmox VE 9 node (physical or VM)
- A TrueNAS instance (CORE or SCALE) accessible from the Proxmox node
- Basic Perl knowledge
- `dpkg-deb` for building packages locally

### Local Build

```bash
git clone https://github.com/TheGrandWazoo/freenas-proxmox.git
cd freenas-proxmox

# Unit tests (no Proxmox or TrueNAS needed)
prove -l t

# Lint, as CI does
perlcritic --profile .perlcriticrc perl5/PVE/Storage/Custom/*.pm
```

CI (`.github/workflows/build.yml`) builds the `.deb` packages for every push
and pull request and attaches them to the workflow run.

### Testing on a Proxmox node

For quick iteration, copy the module to the node and restart the PVE services:

```bash
scp perl5/PVE/Storage/Custom/TrueNAS.pm \
    root@your-proxmox-node:/usr/share/perl5/PVE/Storage/Custom/TrueNAS.pm
ssh root@your-proxmox-node "systemctl restart pvedaemon pveproxy pvestatd"
```

Reinstall the released package afterwards (`apt install --reinstall truenas-proxmox`).

---

## Submitting Changes

1. Fork the repository
2. Create a branch from `main`: `git checkout -b feature/your-description`
3. Make your changes, with unit tests in `t/` — see [Coding Standards](#coding-standards)
4. Test on a real Proxmox + TrueNAS setup if possible
5. Add a CHANGELOG entry under `[Unreleased]`
6. Open a pull request against `main`

Pull requests should:
- Have a clear description of what changed and why
- Reference any related issues (`Fixes #123`)
- Not include unrelated changes

---

## Coding Standards

### Perl

- `use strict` and `use warnings` in all modules
- Log through `_log($level, $msg)`, which prefixes `TrueNASPlugin:`
- Every TrueNAS call goes through `_api()`, which works on both transports
- Multi-step operations roll back the steps already done when a later one fails (ADR-004)
- Never log or `die` with an API key in the message
- perlcritic-clean (`.perlcriticrc`)

### Shell (postinst/postrm)

- `set -e` at the top of all scripts
- Log to a file rather than swallowing output with `&> /dev/null`
- Use shellcheck-clean scripts (`shellcheck packaging/DEBIAN/postinst`)
- Idempotent operations — scripts must be safe to run multiple times

---

## Branch Strategy

See [ADR-013](.claude/cos/adrs/ADR-013-branching-strategy.md).

| Branch | Purpose | Builds to |
|--------|---------|-----------|
| `main` | Current stable major (v4) | Testing channel |
| `next` | Next major in progress | Snapshots channel |
| `release/N.x` | Older majors, important fixes only | Snapshots channel |
| `feature/*`, `fix/*` | Work branches | Not published |
| `vX.Y.Z` tags | Releases | Stable channel |

Tag releases as `vMAJOR.MINOR.PATCH` (e.g., `v3.0.0`).
