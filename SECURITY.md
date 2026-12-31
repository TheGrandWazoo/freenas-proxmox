# Security Policy

## Supported Versions

| Version | Supported |
|---------|-----------|
| 4.x | Yes — current release series (PVE 9) |
| 3.x | Important fixes only, backported to `release/3.x` |
| 2.x | No — legacy (PVE 7/8, best effort). Please upgrade |
| 1.x | No |

## Reporting a Vulnerability

**Do not open a public GitHub issue for security vulnerabilities.**

Email security reports to: **security@ksatechnologies.com** (or **theprofessor@ksatechnologies.com**)

Include:
- A description of the vulnerability
- Steps to reproduce
- The potential impact
- Any suggested fixes if you have them

You will receive an acknowledgment within 72 hours. We aim to release a fix within 14 days for confirmed vulnerabilities and will credit reporters in the release notes unless anonymity is requested.

## Security Considerations for Operators

- **API tokens are stored in `/etc/pve/priv/truenas-<storeid>.key`** from v4.4.0. Only root can read the file, and `pmxcfs` replicates it across the PVE cluster. Older versions stored the token in `/etc/pve/storage.cfg`, where Proxmox users with access to the storage can read it through the API. [Move existing tokens and replace them](README.md#securing-the-api-token-recommended-for-production).
- **Use a dedicated API key** for Proxmox. It is the only authentication the plugin supports since v3.0, and it can be revoked without changing any TrueNAS user's password.
- **Enable SSL** on the TrueNAS API connection. The plugin accepts self-signed certificates (SSL verification is relaxed) — use a private CA or valid certificate where possible.
- **Scope API tokens** to the minimum required permissions on TrueNAS if your version supports scoped tokens.
- **Restrict network access** to the TrueNAS management interface to only the Proxmox nodes that need it.
