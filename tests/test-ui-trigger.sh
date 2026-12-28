#!/bin/bash
# Regression test for #335: a pve-manager upgrade replaces index.html.tpl, and
# our dpkg trigger must put the plugin <script> tags back (ADR-017).
#
# Installs the real .debs with real dpkg next to a fake pve-manager, so run it
# as root in a throwaway container ONLY:
#   docker run --rm -v "$PWD:/src:ro" debian:trixie-slim \
#     bash /src/tests/test-ui-trigger.sh /src/<base>.deb /src/<multipath>.deb
set -euo pipefail

BASE_DEB="$1"
MULTIPATH_DEB="$2"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TPL="/usr/share/pve-manager/index.html.tpl"
LOG="/var/log/truenas-proxmox-install.log"
WORK="$(mktemp -d)"

if [ -e /etc/pve ] || dpkg -s pve-manager >/dev/null 2>&1; then
    echo "Refusing to run: this looks like a real Proxmox VE host" >&2
    exit 1
fi

export PATH="${SCRIPT_DIR}/stubs:${PATH}"

fail() { echo "FAIL: $*" >&2; cat "$TPL" "$LOG" >&2 || true; exit 1; }
pass() { echo "PASS: $*"; }

# fake_pve VERSION ANCHOR — builds a pve-manager whose template loads ANCHOR
fake_pve() {
    local root="${WORK}/pve-$1"
    mkdir -p "${root}/DEBIAN" "${root}/usr/share/pve-manager/js" "${root}/usr/share/pve-docs"
    printf 'Package: pve-manager\nVersion: %s\nArchitecture: all\nMaintainer: test <test@example.com>\nDescription: fake\n' \
        "$1" > "${root}/DEBIAN/control"
    printf '<html>\n<!-- pve %s -->\n    <script type="text/javascript" src="/pve2/js/%s?ver=[%% version %%]"></script>\n</html>\n' \
        "$1" "$2" > "${root}${TPL}"
    dpkg-deb --build "$root" "${WORK}/pve-$1.deb" >/dev/null
}

# dpkg does not process triggers for a package with missing dependencies, so
# stand in for the real ones instead of using --force-depends.
fake_deps() {
    local root="${WORK}/deps"
    mkdir -p "${root}/DEBIAN"
    printf 'Package: fake-deps\nVersion: 1\nArchitecture: all\nMaintainer: test <test@example.com>\nProvides: librest-client-perl, open-iscsi, libprotocol-websocket-perl, libio-socket-ssl-perl, multipath-tools\nDescription: fake\n' \
        > "${root}/DEBIAN/control"
    dpkg-deb --build "$root" "${WORK}/deps.deb" >/dev/null
}

install_debs() { dpkg -i "$@" >"${WORK}/dpkg.log" 2>&1 || { cat "${WORK}/dpkg.log" >&2; fail "dpkg -i $*"; }; }
tags()     { grep -cF "$1" "$TPL" || true; }
restarts() { grep -cF 'Restarting Proxmox VE services' "$LOG" || true; }

expect_tags() {
    local label="$1" storage="$2" multipath="$3"
    [ "$(tags truenas-storage.js)" = "$storage" ]     || fail "${label}: want ${storage} truenas-storage.js tag(s)"
    [ "$(tags truenas-multipath.js)" = "$multipath" ] || fail "${label}: want ${multipath} truenas-multipath.js tag(s)"
    pass "$label"
}

expect_configured() {
    local pkg
    for pkg in "$@"; do
        [ "$(dpkg-query -W -f '${db:Status-Status}' "$pkg")" = installed ] || fail "${pkg} is not fully configured"
    done
}

fake_deps
fake_pve 1.0 pvemanagerlib.js
fake_pve 2.0 pvemanagerlib.js
fake_pve 3.0 renamed.js

install_debs "${WORK}/deps.deb" "${WORK}/pve-1.0.deb"
install_debs "$BASE_DEB"
install_debs "$MULTIPATH_DEB"
expect_tags "install adds both tags" 1 1

before="$(restarts)"
install_debs "${WORK}/pve-2.0.deb"
grep -qF 'pve 2.0' "$TPL" || fail "the upgrade did not replace the template"
expect_tags "pve-manager upgrade keeps both tags" 1 1
[ "$(restarts)" = "$before" ] || fail "the trigger restarted services"
pass "trigger does not restart services"
expect_configured pve-manager truenas-proxmox truenas-proxmox-multipath

install_debs "${WORK}/pve-1.0.deb" "$BASE_DEB" "$MULTIPATH_DEB"
expect_tags "all packages in one dpkg run: no duplicate tags" 1 1

install_debs "${WORK}/pve-3.0.deb"
expect_tags "unknown template is left alone" 0 0
grep -qF 'WARNING: no pvemanagerlib.js line' "$LOG" || fail "no warning logged for an unknown template"
expect_configured pve-manager truenas-proxmox truenas-proxmox-multipath
pass "unknown template warns and does not break dpkg"

install_debs "${WORK}/pve-2.0.deb"
dpkg -r truenas-proxmox-multipath >/dev/null 2>&1
install_debs "${WORK}/pve-1.0.deb"
expect_tags "removed multipath package does not come back" 1 0

dpkg -r pve-manager >/dev/null 2>&1 || fail "removing pve-manager failed"
expect_configured truenas-proxmox
pass "removing pve-manager does not break the plugin"

echo "All UI trigger tests passed."
