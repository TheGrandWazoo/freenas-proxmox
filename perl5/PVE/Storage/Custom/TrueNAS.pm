package PVE::Storage::Custom::TrueNAS;

# TrueNAS Custom Storage Plugin for Proxmox VE
#
# Manages ZFS volumes over iSCSI via the TrueNAS API — REST v2.0 (TrueNAS
# CORE, TrueNAS SCALE < 25.04) or WebSocket JSON-RPC 2.0 (TrueNAS SCALE >=
# 25.04, where REST is deprecated and is removed entirely in SCALE 26.x).
# Transport is auto-detected per host (see _transport()) — storage.cfg is
# unchanged either way. Discovered automatically by PVE — no patches to
# system files required. See ADR-012 for the WebSocket transport design.
#
# Supports: TrueNAS CORE 13.x, TrueNAS SCALE 24.10+ (both transports)
# Auth:     Bearer token (API key) only — basic auth removed in v3.0.
#           WebSocket auth uses auth.login_with_api_key specifically, not the
#           newer auth.login_ex — the latter requires a username field this
#           plugin has no way to know for an arbitrary API key (ADR-012).
# iSCSI:    QEMU libiscsi (iscsi:// paths) — no iscsiadm session management
#
# NOTE: every API call this plugin makes over the WebSocket transport
# (_api_ws, _ws_connect, _ws_call) has been live-verified against a real
# TrueNAS SCALE host (.92, 25.04.2.6) — see ADR-012 for the full history.
# Covered: every read (query) call, a complete
# alloc_image/path/volume_size_info/free_image cycle (target/extent/
# targetextent/dataset create+delete, zero orphans left behind), and a full
# snapshot cycle (volume_snapshot/_info/_rollback/_delete). Several real bugs
# were caught and fixed along the way (see ADR-012 and ADR-014): missing
# int() on regex-captured ids, iscsi.extent.delete's positional
# (id, remove, force) signature (NOT (id, {force=>bool})), and — the big
# one — the transport itself was rewritten from AnyEvent::WebSocket::Client
# to Protocol::WebSocket + IO::Socket::SSL after a real user hit
# "AnyEvent::CondVar: recursive blocking wait attempted" in production
# (#290). Root cause: pveproxy/pvedaemon are themselves built on AnyEvent as
# their core reactor, so any blocking AnyEvent ->recv() call from a plugin
# running inside that daemon nests inside its already-running loop, which
# AnyEvent refuses by design. See ADR-014 for the full story — this is why
# the transport below is a plain synchronous socket client with zero
# event-loop dependency, not a style preference.
#
# Per-VM target architecture:
#   Each VM gets its own iSCSI target (proxmox-vm-<vmid>).
#   path() returns iscsi://portal/iqn:proxmox-vm-<vmid>/lun — QEMU connects via
#   libiscsi.  Deleting a disk from a running VM (e.g. removing an unused disk)
#   requires force=true on both the targetextent and extent DELETEs — TrueNAS
#   sees the target session as active even when the specific LUN is not in use.

use strict;
use warnings;

use JSON                         qw(encode_json decode_json);
use LWP::UserAgent               ();
use HTTP::Request                ();
use URI::Escape                  qw(uri_escape uri_unescape);
use Sys::Syslog                  qw(syslog);
use IO::Socket::SSL              qw(SSL_VERIFY_NONE SSL_VERIFY_PEER);
use Scalar::Util                 qw(refaddr weaken);
use Protocol::WebSocket::Client  ();

use PVE::Storage::Plugin;

use base qw(PVE::Storage::Plugin);

our $VERSION = '4.4.2';

# Per-host runtime state cache
my $state = {};

# The state of $host, created if needed.
sub _host_state { my ($host) = @_; return $state->{$host} //= {}; }

# Where the per-storage API key files live (ADR-018). Only the tests change it.
our $KEY_DIR = '/etc/pve/priv';

# ── Plugin identity ───────────────────────────────────────────────────────────

# Highest PVE storage API this plugin implements and has been checked against
# (ApiChangeLog). Raise it only after reviewing the new version's changes.
sub MAX_STORAGE_API { return 17; }

# Lowest API this plugin can run on: 12 added qemu_blockdev_options(), which
# PVE 9 uses for every disk. PVE 8 is at 11 and must keep refusing the plugin.
sub MIN_STORAGE_API { return 12; }

# PVE rejects a plugin whose api() is above the node's APIVER and warns on
# anything other than APIVER itself (#308). So claim the node's own version,
# capped at the highest one we implement: no warning on current nodes, and
# still loadable on older PVE 9 nodes. Every version from 12 to 17 is a
# backward compatible bump. Below 12 (PVE 8), claim 12 so PVE refuses to load
# the plugin, as it did with the old fixed value. PVE::Storage is always
# loaded when it calls api(); the fallback only applies off-host (unit tests).
sub api {
    my $apiver = PVE::Storage->can('APIVER') ? PVE::Storage::APIVER() : MAX_STORAGE_API();
    return MIN_STORAGE_API() if $apiver < MIN_STORAGE_API();
    return $apiver < MAX_STORAGE_API() ? $apiver : MAX_STORAGE_API();
}

sub type { return 'truenas'; }

# Storage API 16 name/format helpers. Our volumes are always raw zvols named
# without a file extension (vm-N-disk-M, vm-N-cloudinit, vm-N-state-*), like
# PVE's own ZFS-over-iSCSI plugin. The base Plugin versions assume file names
# with an extension; these overrides keep a base-class volname_for_format()
# from appending ".raw" or treating our names as invalid.
sub FORMAT_EXTENSION { return { raw => '' }; }

sub get_parsed_format {
    my ($class, $name) = @_;
    return ($class->parse_volname($name))[6];    # dies for names we don't own
}

# API 17 (PVE 9.3) tells VM disks from saved VM states, and lets a storage be
# limited to one of them. Older nodes know neither the types nor the content
# values, so everything that depends on them checks this first (#336).
sub _has_volume_types { my ($class) = @_; return $class->api() >= 17; }

# Volume type for parse_volname(): vm-state for vm-N-state-*, vm-vol for every
# other volume, and the generic 'images' before API 17.
sub _guest_vtype {
    my ($class, $volname) = @_;
    return 'images' unless $class->_has_volume_types();
    return $class->guest_volume_vtype('raw', $volname);
}

# 'meta' and 'advanced-properties' only shape the dialog PVE 9.3 generates when
# our own UI panel is not loaded. Older versions ignore them.
sub plugindata {
    my ($class) = @_;
    my $content = { images => 1 };
    $content = { %$content, 'vm-vol' => 1, 'vm-state' => 1 } if $class->_has_volume_types();
    return {
        content => [ $content, { images => 1 } ],
        format  => [ { raw => 1 }, 'raw' ],
        meta    => { 'display-name' => 'TrueNAS (ZFS/iSCSI)' },
        # PVE keeps this out of storage.cfg and hands it to the on_*_hook
        # methods, which store it in the key file (ADR-018).
        'sensitive-properties' => { truenas_api_key => 1 },
        'advanced-properties' => {
            truenas_dataset   => 1,
            truenas_portal_ip => 1,
            truenas_target    => 1,
        },
    };
}

sub properties {
    return {
        truenas_host => {
            title       => 'TrueNAS Host',
            description => "TrueNAS hostname or IP address",
            type        => 'string',
        },
        truenas_api_key => {
            title       => 'API Key',
            description => "TrueNAS API key (Bearer token). "
                         . "Saved in /etc/pve/priv/truenas-<storeid>.key, which only root can "
                         . "read. Leave blank to use an existing key file.",
            type        => 'string',
        },
        truenas_ssl => {
            title       => 'Use SSL',
            description => "Use HTTPS for TrueNAS API (recommended)",
            type        => 'boolean',
            default     => 1,
        },
        truenas_ssl_verify => {
            title       => 'Verify SSL Certificate',
            description => "Verify TrueNAS SSL certificate (disable for self-signed certs)",
            type        => 'boolean',
            default     => 0,
        },
        truenas_pool => {
            title       => 'Pool / Dataset Path',
            description => "ZFS pool or dataset path where PVE volumes are created "
                         . "(e.g. 'tank' or 'tank/proxmox/vdisks'). "
                         . "Matches the 'pool' field from the v2.x plugin.",
            type        => 'string',
        },
        truenas_dataset => {
            title       => 'Sub-dataset',
            description => "Optional additional sub-dataset appended to Pool path. "
                         . "Leave blank and put the full path in Pool instead.",
            type        => 'string',
        },
        truenas_portal_ip => {
            title       => 'Portal IP',
            description => "iSCSI portal IP address. Defaults to truenas_host if not set.",
            type        => 'string',
        },
        truenas_target => {
            title       => 'Target IQN',
            description => "Base iSCSI target name (used to look up portal and initiator "
                         . "group settings for auto-created per-VM targets). "
                         . "Leave blank to auto-discover from the portal IP.",
            type        => 'string',
        },
    };
}

sub options {
    return {
        nodes              => { optional => 1 },
        disable            => { optional => 1 },
        content            => { optional => 1 },
        bwlimit            => { optional => 1 },
        shared             => { optional => 1 },
        truenas_host       => { fixed    => 1 },
        truenas_api_key    => { optional => 1 },
        truenas_ssl        => { optional => 1 },
        truenas_ssl_verify => { optional => 1 },
        truenas_pool       => { fixed    => 1 },
        truenas_dataset    => { optional => 1 },
        truenas_portal_ip  => { optional => 1 },
        truenas_target     => { optional => 1 },
    };
}

# ── Private: logging ──────────────────────────────────────────────────────────

sub _log {
    my ($level, $msg) = @_;
    syslog($level, "TrueNASPlugin: $msg");
    return;
}

# ── Private: HTTP/API helpers ─────────────────────────────────────────────────

sub _ua {
    my ($scfg) = @_;
    my $host = $scfg->{truenas_host};
    unless ($state->{$host}{ua}) {
        my $ua = LWP::UserAgent->new(timeout => 30);
        if ($scfg->{truenas_ssl} // 1) {
            unless ($scfg->{truenas_ssl_verify} // 0) {
                $ua->ssl_opts(verify_hostname => 0, SSL_verify_mode => 0);
            }
        }
        $state->{$host}{ua} = $ua;
    }
    return $state->{$host}{ua};
}

sub _key_file { my ($storeid) = @_; return "$KEY_DIR/truenas-$storeid.key"; }

# Returns the key in $storeid's key file: undef if there is no file, '' if the
# file is empty.
sub _read_key_file {
    my ($storeid) = @_;
    my $keyfile = _key_file($storeid);
    open(my $fh, '<', $keyfile) or do {
        return if $!{ENOENT};
        die "Cannot read TrueNAS token file '$keyfile': $!\n";
    };
    my $token = do { local $/; <$fh> } // '';
    close $fh;
    $token =~ s/\A\s+|\s+\z//g;    # also a CRLF line end (#347)
    return $token;
}

# Makes the API token for $storeid the current one for its host. It comes from
# the key file or, for storages from before v4.4.0, from storage.cfg. The file
# is read every time so that a changed key works on every node without a daemon
# restart; it is small and pmxcfs keeps it in memory. Every entry point calls
# this before its first API call, so two storages on one host each use their
# own key.
sub _resolve_token {
    my ($storeid, $scfg) = @_;
    my $keyfile = _key_file($storeid);
    my $stored  = $scfg->{truenas_api_key} // '';

    my $token = _read_key_file($storeid);
    die "TrueNAS token file '$keyfile' is empty\n" if defined $token && !length $token;
    # Anything else would break the Authorization header (#347).
    die "TrueNAS token file '$keyfile' must hold only the key, without spaces, "
      . "line breaks or non-ASCII characters\n"
        if defined $token && $token =~ /[^\x21-\x7e]/;
    $token //= $stored;
    die "TrueNAS API token not configured for storage '$storeid'. "
      . "Set it with: pvesm set $storeid --truenas_api_key <key>\n"
        unless length $token;

    _notice_stored_key($storeid) if length $stored;

    my $host_state = _host_state($scfg->{truenas_host});
    if (($host_state->{api_token} // '') ne $token) {
        # Version detection may have failed because of the previous key.
        delete $host_state->{transport} unless length($host_state->{version} // '');
        $host_state->{api_token} = $token;
    }
    return;
}

# ── Private: API key storage (ADR-018) ───────────────────────────────────────

# The command that removes the copy of the key from storage.cfg. Before API 13
# the plugin cannot remove it itself, so PVE has to be told to delete it.
sub _clear_key_command {
    my ($storeid) = @_;
    return "pvesm set $storeid "
         . (__PACKAGE__->api() >= 13 ? '--truenas_api_key ""' : '--delete truenas_api_key');
}

# Logs once per process that a storage still has its key in storage.cfg.
my %stored_key_noticed;
sub _notice_stored_key {
    my ($storeid) = @_;
    return if $stored_key_noticed{$storeid}++;
    _log('notice', "$storeid: the API key is still in /etc/pve/storage.cfg, where other users may "
                 . "be able to read it. To move it to " . _key_file($storeid) . ", run: "
                 . _clear_key_command($storeid));
    return;
}

# Trims a key the user entered. Refuses one that can't be a key, since it would
# break the file or the HTTP header it is sent in.
sub _clean_key {
    my ($key) = @_;
    $key //= '';
    $key =~ s/\A\s+|\s+\z//g;
    die "truenas_api_key must not contain spaces, line breaks or non-ASCII characters\n"
        if $key =~ /[^\x21-\x7e]/;
    return $key;
}

sub _write_key_file {
    my ($storeid, $key) = @_;
    PVE::Tools::file_set_contents(_key_file($storeid), "$key\n", oct('0600'));
    _log('info', "$storeid: API key saved in " . _key_file($storeid));
    return;
}

# Brings the key file up to date when a storage is changed. $stored is the key
# in storage.cfg, if any. The file is never deleted here: users were told to
# create it and then clear truenas_api_key, so it may be the only copy.
sub _update_key_file {
    my ($storeid, $stored, $sensitive) = @_;
    $stored //= '';
    my $new = _clean_key($sensitive->{truenas_api_key});

    # Our edit dialog sends the stored key back on every save, so that one is
    # not a new key and must not replace the one in the file.
    if (length $new && $new ne $stored) {
        _write_key_file($storeid, $new);
    } elsif (!length(_read_key_file($storeid) // '')) {
        if (length $stored) {
            _write_key_file($storeid, $stored);
        } elsif (exists $sensitive->{truenas_api_key}) {
            die "storage '$storeid' would have no API key: there is no key in "
              . _key_file($storeid) . "\n";
        }
    }
    return;
}

# ── Configuration hooks (ADR-018) ─────────────────────────────────────────────
# PVE calls these with the storage configuration locked.

# For each storage being added: a weak reference to its configuration, and what
# its key file held before the add ('' if there was none). If the first
# activation fails, PVE passes that same reference to on_delete_hook, which
# then puts the old file back instead of deleting a file the user created
# (#347). A later removal passes a newly read configuration.
my %pending_add;

sub on_add_hook {
    my ($class, $storeid, $scfg, %sensitive) = @_;
    my $new      = _clean_key($sensitive{truenas_api_key});
    my $existing = _read_key_file($storeid) // '';
    my $keyfile  = _key_file($storeid);

    die "an API key is required: set truenas_api_key or create $keyfile\n"
        unless length $new || length $existing;

    $pending_add{$storeid} = { old => $existing };
    weaken($pending_add{$storeid}{scfg} = $scfg);
    return if !length $new || $new eq $existing;

    warn "replacing the API key in the existing file $keyfile\n" if length $existing;
    _write_key_file($storeid, $new);
    return;
}

# Storage API 13 and newer. $scfg is the configuration that PVE writes
# afterwards, so deleting the key here removes it from storage.cfg.
sub on_update_hook_full {
    my ($class, $storeid, $scfg, $update, $delete, $sensitive) = @_;
    _update_key_file($storeid, $scfg->{truenas_api_key}, $sensitive // {});
    delete $scfg->{truenas_api_key};
    return;
}

# Storage API 12, which does not pass the current configuration. The copy in
# storage.cfg can only be read, and goes away only if the user deletes it.
sub on_update_hook {
    my ($class, $storeid, $update, %sensitive) = @_;
    return unless exists $sensitive{truenas_api_key};

    my $scfg   = PVE::Storage::config()->{ids}{$storeid} // {};
    my $stored = $scfg->{truenas_api_key} // '';
    _update_key_file($storeid, $stored, \%sensitive);
    warn "the old API key is still in /etc/pve/storage.cfg, to remove it run: "
       . _clear_key_command($storeid) . "\n"
        if length $stored && defined $sensitive{truenas_api_key};
    return;
}

sub on_delete_hook {
    my ($class, $storeid, $scfg) = @_;
    my $keyfile = _key_file($storeid);
    my $added   = delete $pending_add{$storeid};
    # A failed add that found a key file: put back what was there (#347).
    # Without a file before the add, remove the one it wrote, as below.
    if ($added && $added->{scfg} && ref $scfg && refaddr($added->{scfg}) == refaddr($scfg)
        && length $added->{old}) {
        if ((_read_key_file($storeid) // '') ne $added->{old}) {
            _write_key_file($storeid, $added->{old});
            warn "restored the previous API key in $keyfile\n";
        }
        return;
    }

    unlink($keyfile) or $!{ENOENT}
        or warn "could not remove the API key file $keyfile: $!\n";
    return;
}

# Dispatches to the REST or WebSocket transport based on the detected
# TrueNAS variant/version (see _transport). Every call site in this file
# uses the REST-style (method, path, data) signature regardless of which
# transport actually ends up handling it — _api_ws() translates that
# signature onto the equivalent JSON-RPC 2.0 method. See ADR-012.
sub _api {
    my ($scfg, $method, $path, $data) = @_;
    return _transport($scfg) eq 'ws'
        ? _api_ws($scfg, $method, $path, $data)
        : _api_rest($scfg, $method, $path, $data);
}

# Detects which transport to use for $scfg->{truenas_host}: REST v2.0 for
# TrueNAS CORE and SCALE < 25.04, WebSocket JSON-RPC 2.0 for SCALE >= 25.04
# (where REST is deprecated, and removed entirely in SCALE 26.x). Detection
# itself always uses REST — it remains available for this purpose on every
# currently-supported version — and is cached per host. If it fails (host
# unreachable, TrueNAS restarting, wrong key), REST is used for now and
# detection runs again after $transport_retry_after seconds. Caching that
# failure for good left long-running daemons on REST for the life of the
# process (#352).
#
# Distinguishes CORE from SCALE by version-string magnitude, not the
# /system/product_type endpoint — that field returns the license tier
# (e.g. "COMMUNITY_EDITION"), not the product family, so it can't be used
# for this. SCALE uses calendar versioning (YY.MM[.patch], e.g. 25.04.2.6);
# CORE has only ever used a small integer major (11.x-13.x) and is now
# maintenance-only, so a YY-style major of 24+ is unambiguously SCALE.
my $transport_retry_after = 60;

sub _transport {
    my ($scfg) = @_;
    my $host = $scfg->{truenas_host};
    my $hs   = _host_state($host);
    if (my $known = $hs->{transport}) {
        return $known if length($hs->{version} // '') || time() < ($hs->{transport_retry_at} // 0);
    }

    my $version = eval { _api_rest($scfg, 'GET', '/system/version') } // '';

    my $transport = 'rest';
    if ($version =~ /^TrueNAS-(\d+)\.(\d+)/ && $1 >= 24) {
        my ($maj, $min) = ($1, $2);
        $transport = 'ws' if $maj > 25 || ($maj == 25 && $min >= 4);
    }

    $hs->{transport} = $transport;
    $hs->{version}   = $version;
    if (length $version) {
        delete $hs->{transport_retry_at};
        _log('info', "$host: detected version=$version -> $transport transport");
    } else {
        $hs->{transport_retry_at} = time() + $transport_retry_after;
        _log('warning', "$host: could not detect the TrueNAS version, using REST; "
                      . "trying again in $transport_retry_after s");
    }
    return $transport;
}

# True if $scfg's host is TrueNAS SCALE 25.10 or newer (WebSocket transport).
# Uses the version _transport detected.
sub _scale_2510_or_newer {
    my ($scfg) = @_;
    return 0 unless _transport($scfg) eq 'ws';
    my ($maj, $min) = ($state->{ $scfg->{truenas_host} }{version} // '') =~ /^TrueNAS-(\d+)\.(\d+)/
        or return 0;
    return ($maj > 25 || ($maj == 25 && $min >= 10)) ? 1 : 0;
}

# zfs.resource.query exists from SCALE 25.10 (#316).
sub _has_zfs_resource_query { my ($scfg) = @_; return _scale_2510_or_newer($scfg); }

# pool.dataset.rename exists from SCALE 25.10 (#327). CORE 13, SCALE 24.10
# and 25.04 have no public rename call (checked live 2026-12-22).
sub _has_dataset_rename { my ($scfg) = @_; return _scale_2510_or_newer($scfg); }

# Make a TrueNAS REST API v2.0 call.
# Dies with a descriptive message on HTTP error.
# Returns decoded JSON hashref/arrayref, or undef for empty 204 responses.
sub _api_rest {
    my ($scfg, $method, $path, $data) = @_;

    my $host  = $scfg->{truenas_host};
    my $token = $state->{$host}{api_token}
        or die "TrueNAS API token not resolved for '$host'\n";

    my $scheme = ($scfg->{truenas_ssl} // 1) ? 'https' : 'http';
    my $url    = "$scheme://$host/api/v2.0$path";

    my $req = HTTP::Request->new(uc($method) => $url);
    $req->header('Content-Type'  => 'application/json');
    $req->header('Accept'        => 'application/json');
    $req->header('Authorization' => "Bearer $token");
    $req->content(encode_json($data)) if defined $data;

    my $res = _ua($scfg)->request($req);

    unless ($res->is_success) {
        my $detail = '';
        eval {
            my $body = decode_json($res->content);
            if (ref $body eq 'HASH' && $body->{message}) {
                $detail = " — $body->{message}";
            } elsif (ref $body eq 'ARRAY' && @$body) {
                # SCALE 25.04+ returns Pydantic validation errors as an array
                my @msgs = map { $_->{message} // $_->{msg} // '' } @$body;
                $detail = " — " . join('; ', grep { length } @msgs);
            } elsif (ref $body eq 'HASH') {
                # SCALE 25.10+ returns field-keyed validation errors: { "field": [{message}...] }
                my @msgs;
                for my $field (sort keys %$body) {
                    my $errs = $body->{$field};
                    next unless ref $errs eq 'ARRAY';
                    push @msgs, map { "$field: " . ($_->{message} // '') } @$errs;
                }
                $detail = " — " . join('; ', grep { length } @msgs) if @msgs;
            }
        };
        my $msg = "TrueNAS API $method $path: " . $res->status_line . $detail;
        _log('err', $msg);
        die "$msg\n";
    }

    my $content = $res->content // '';
    return unless length($content);
    return decode_json($content);
}

# ── Private: WebSocket JSON-RPC 2.0 transport (TrueNAS SCALE 25.04+) ─────────
#
# See ADR-012 for the original design and ADR-014 for why the transport
# below is a plain synchronous socket client, not an AnyEvent-based one.
# Summary:
# - Protocol::WebSocket::Client is I/O-agnostic — it only encodes/decodes
#   handshake and frame bytes via callbacks (write/read/connect/error); WE
#   own a plain blocking IO::Socket::SSL and feed bytes in/out ourselves.
#   No event loop of any kind, so no risk of nesting inside pveproxy's own
#   AnyEvent reactor (#290 — the reason this isn't AnyEvent::WebSocket::Client
#   anymore).
# - Auth is auth.login_with_api_key (single positional [api_key] param) —
#   NOT auth.login_ex, which requires a username field this plugin has no
#   way to know for an arbitrary API key.
# - decode_json turns JSON true/false into a blessed JSON::PP::Boolean
#   object, not a plain 1/0 — ref() on it is truthy. Never assume a non-hash
#   JSON-RPC result is a plain scalar without checking ref() eq 'HASH' first.
# - TrueNAS closes an idle WebSocket after 30-60s, and a pvedaemon worker keeps
#   $state across API requests, so a cached connection can be dead by the time
#   it is reused (#303). _ws_connect checks a cached connection before every
#   reuse: nothing may be pending on the socket, and one idle for more than
#   $ws_ping_after seconds must answer core.ping. A ping is 2-4 ms, while a
#   reconnect and login takes 1-4 s, and the ping also resets TrueNAS's idle
#   timer. It also catches half-open connections, where nothing ever becomes
#   readable.
# - TrueNAS sends each JSON-RPC reply as one frame, and Protocol::WebSocket
#   refuses frames over 64 KiB by default. An unfiltered iscsi.extent.query
#   passes that at about 140 extents on one host (#328), so the client is
#   built with $ws_max_payload instead.
my $ws_ping_after   = 10;
my $ws_ping_timeout = 5;
my $ws_max_payload  = 64 * 1024 * 1024;

# Builds the WebSocket protocol client for $host (no I/O; see above).
sub _ws_client {
    my ($host) = @_;
    return Protocol::WebSocket::Client->new(
        url              => "wss://$host/api/current",
        max_payload_size => $ws_max_payload,
    );
}

# The cached connection for $host that is logged in with the current key. They
# are kept per key, so a changed key logs in again (ADR-018).
sub _ws_cached {
    my ($host) = @_;
    return $state->{$host}{ws}{ $state->{$host}{api_token} // '' };
}

# Closes and forgets the cached connection for $host, if any: the one for
# $token, by default the current key.
sub _ws_drop {
    my ($host, $token) = @_;
    $token //= $state->{$host}{api_token} // '';
    my $ws = delete $state->{$host}{ws}{$token} or return;
    eval { $ws->{sock}->close(SSL_no_shutdown => 1) };
    return;
}

# True if nothing is readable on a cached connection's socket. This is a
# strict request/response protocol, so anything readable while idle can only
# be EOF or a close frame.
sub _ws_quiet {
    my ($ws) = @_;
    my $sock = $ws->{sock};
    return 0 unless $sock && defined fileno($sock);
    return 0 if $sock->pending;

    my $rin = '';
    vec($rin, fileno($sock), 1) = 1;
    my $nfound = select(my $rout = $rin, undef, undef, 0);
    return $nfound ? 0 : 1;
}

# True if the cached connection for $scfg's host can be reused (see above).
sub _ws_reusable {
    my ($scfg, $ws) = @_;
    return 0 unless _ws_quiet($ws);
    return 1 if time() - ($ws->{last_used} // 0) <= $ws_ping_after;

    my $pong = eval { _ws_call($scfg, 'core.ping', [], $ws_ping_timeout) };
    return ($pong && !$pong->{error}) ? 1 : 0;
}

# Blocks until $sock is readable (or dies on timeout), then reads whatever's
# available and feeds it to the Protocol::WebSocket::Client state machine —
# which synchronously invokes whichever on(...) callback the bytes complete
# (connect, read, or error). Shared by the handshake wait and the per-call
# response wait below.
sub _ws_pump {
    my ($scfg, $sock, $client, $deadline, $what) = @_;
    my $host = $scfg->{truenas_host};

    # After a timeout the stream state is unknown (a late reply may still
    # arrive), so the connection is dropped rather than kept for reuse.
    my $remaining = $deadline - time();
    if ($remaining <= 0) {
        _ws_drop($host);
        die "TrueNAS WebSocket $what to $host timed out\n";
    }

    my $rin = '';
    vec($rin, fileno($sock), 1) = 1;
    my $nfound = select(my $rout = $rin, undef, undef, $remaining);
    unless ($nfound) {
        _ws_drop($host);
        die "TrueNAS WebSocket $what to $host timed out\n";
    }

    my $buf;
    my $n = $sock->sysread($buf, 65536);
    unless (defined $n && $n > 0) {
        _ws_drop($host);
        die "TrueNAS WebSocket connection to $host closed unexpectedly during $what\n";
    }

    # A frame the client refuses (too big, malformed) leaves its parser
    # partway through the stream, so the connection can't be reused.
    unless (eval { $client->read($buf); 1 }) {
        my $err = $@;
        _ws_drop($host);
        die $err;
    }
    return;
}

# Opens (and caches) an authenticated WebSocket connection for $scfg's host.
sub _ws_connect {
    my ($scfg) = @_;
    my $host = $scfg->{truenas_host};
    if (my $cached = _ws_cached($host)) {
        return $cached if _ws_reusable($scfg, $cached);
        _ws_drop($host);
    }

    my $token = $state->{$host}{api_token}
        or die "TrueNAS API token not resolved for '$host'\n";

    # Connections of a replaced key are never used again. Close those that
    # TrueNAS has ended.
    my $conns = $state->{$host}{ws} // {};
    for my $other (keys %$conns) {
        _ws_drop($host, $other) unless _ws_quiet($conns->{$other});
    }

    my $sock = IO::Socket::SSL->new(
        PeerHost        => $host,
        PeerPort        => 443,
        Timeout         => 30,
        SSL_verify_mode => ($scfg->{truenas_ssl_verify} // 0) ? SSL_VERIFY_PEER : SSL_VERIFY_NONE,
        SSL_hostname    => $host,
        SSL_verifycn_name => $host,
    ) or die "TrueNAS WebSocket TCP/TLS connect to $host failed: $IO::Socket::SSL::SSL_ERROR\n";
    $sock->autoflush(1);
    $sock->blocking(1);

    my $handshake_done = 0;
    my @inbound;
    my $client = _ws_client($host);
    $client->on(write => sub {
        my (undef, $buf) = @_;
        # A peer reset must surface as a closed connection (which read-only
        # calls retry), not as SIGPIPE or a 30 s wait for a reply.
        local $SIG{PIPE} = 'IGNORE';
        unless (print { $sock } $buf) {
            _ws_drop($host);
            die "TrueNAS WebSocket connection to $host closed unexpectedly during write\n";
        }
    });
    $client->on(connect => sub {
        $handshake_done = 1;
    });
    $client->on(read => sub {
        my (undef, $buf) = @_;
        push @inbound, $buf;
    });
    $client->on(error => sub {
        my (undef, $err) = @_;
        die "TrueNAS WebSocket handshake to $host failed: $err\n";
    });

    $client->connect;    # synchronously fires the 'write' callback above

    my $deadline = time() + 30;
    _ws_pump($scfg, $sock, $client, $deadline, 'handshake') until $handshake_done;

    $state->{$host}{ws}{$token} = {
        sock      => $sock,
        client    => $client,
        inbound   => \@inbound,
        next_id   => 1,
        last_used => time(),
    };

    # Never leave an unauthenticated connection cached: it would pass the
    # reuse check and every later call on it would fail.
    my $auth = eval { _ws_call($scfg, 'auth.login_with_api_key', [$token]) };
    if (my $err = $@) {
        _ws_drop($host);
        die $err;
    }
    unless (!$auth->{error} && $auth->{result}) {
        my $reason = $auth->{error}{message} // 'authentication rejected';
        _ws_drop($host);
        die "TrueNAS WebSocket auth failed for $host: $reason\n";
    }

    return _ws_cached($host);
}

# True if a JSON-RPC response envelope says the connection is not logged in.
# TrueNAS sends {message => 'Method call error', data => {errname =>
# 'ENOTAUTHENTICATED', reason => '[ENOTAUTHENTICATED] Not authenticated'}}.
sub _ws_not_authenticated {
    my ($resp) = @_;
    return 0 unless ref($resp) eq 'HASH' && ref($resp->{error}) eq 'HASH';
    my $err  = $resp->{error};
    my $data = ref($err->{data}) eq 'HASH' ? $err->{data} : {};
    return 1 if ($data->{errname} // '') eq 'ENOTAUTHENTICATED';
    for my $text ($err->{message}, $data->{reason}) {
        return 1 if defined $text && !ref($text) && $text =~ /ENOTAUTHENTICATED/;
    }
    return 0;
}

# Makes one JSON-RPC 2.0 call over an already-connected WebSocket.
# Returns the decoded {result=>...} or {error=>...} response envelope —
# callers (normally just _api_ws) are responsible for checking ->{error}.
sub _ws_call {
    my ($scfg, $method, $params, $timeout) = @_;
    my $host = $scfg->{truenas_host};
    my $ws   = _ws_cached($host)
        or die "TrueNAS WebSocket connection not established for '$host'\n";

    my $id  = $ws->{next_id}++;
    my $req = { jsonrpc => '2.0', id => $id, method => $method, params => $params // [] };
    $ws->{client}->write(encode_json($req));    # frames + masks + fires 'write'

    my $deadline = time() + ($timeout // 30);
    my $result;
    until (defined $result) {
        while (my $msg = shift @{ $ws->{inbound} }) {
            my $body = eval { decode_json($msg) };
            next unless $body && defined $body->{id};
            if ($body->{id} == $id) {
                $result = $body;
                last;
            }
            # Not our response (shouldn't normally happen in this serialized
            # request/response pattern) — drop and keep waiting for ours.
        }
        _ws_pump($scfg, $ws->{sock}, $ws->{client}, $deadline, "call '$method'")
            unless defined $result;
    }
    $ws->{last_used} = time();
    return $result;
}

# Maps REST "extra.<key>=<value>" query parameters onto JSON-RPC query
# options {extra => {<key> => <value>}}, with "true"/"false" as booleans and
# extra.properties as a comma-separated list. Without this the WS transport
# silently drops them (#310).
sub _ws_query_opts {
    my ($q) = @_;
    my %extra;
    for my $k (grep { /^extra\./ } keys %$q) {
        my $v = $q->{$k};
        $v = $k eq 'extra.properties' ? [ grep { length } split /,/, $v ]
           : $v eq 'true'             ? JSON::true
           : $v eq 'false'            ? JSON::false
           :                            $v;
        $extra{ substr($k, 6) } = $v;
    }
    return %extra ? { extra => \%extra } : {};
}

# Translates a REST-style (method, path, data) call onto its JSON-RPC 2.0
# equivalent and executes it over _ws_connect's transport. Read (query)
# mappings are confirmed live (ADR-012); write mappings are inferred from
# TrueNAS's documented CRUDService conventions — see the file header warning.
sub _api_ws {
    my ($scfg, $method, $path, $data) = @_;
    _ws_connect($scfg);

    $method = uc($method);
    my ($base, $qs) = split /\?/, $path, 2;
    my %q;
    if (defined $qs) {
        for my $pair (split /&/, $qs) {
            my ($k, $v) = split /=/, $pair, 2;
            $q{$k} = $v;
        }
    }

    my ($rpc_method, $params, $single);

    if ($base eq '/iscsi/global') {
        $rpc_method = 'iscsi.global.config';
        $params     = [];

    } elsif ($base eq '/iscsi/portal') {
        $rpc_method = 'iscsi.portal.query';
        $params     = [[], {}];

    } elsif ($base eq '/iscsi/target') {
        if ($method eq 'POST') {
            $rpc_method = 'iscsi.target.create';
            $params     = [$data];
        } else {
            $rpc_method = 'iscsi.target.query';
            $params     = [[], {}];
        }

    } elsif ($base =~ m{^/iscsi/target/id/(.+)$}) {
        my $id = int($1);
        if ($method eq 'DELETE') {
            $rpc_method = 'iscsi.target.delete';
            $params     = [$id];
        } else {
            $rpc_method = 'iscsi.target.query';
            $params     = [[[ 'id', '=', $id ]], {}];
            $single     = 1;
        }

    } elsif ($base eq '/iscsi/targetextent') {
        if ($method eq 'POST') {
            $rpc_method = 'iscsi.targetextent.create';
            $params     = [$data];
        } else {
            $rpc_method = 'iscsi.targetextent.query';
            my @filter;
            push @filter, [ 'target', '=', int($q{target}) ] if defined $q{target};
            push @filter, [ 'extent', '=', int($q{extent}) ] if defined $q{extent};
            $params = [\@filter, {}];
        }

    } elsif ($base =~ m{^/iscsi/targetextent/id/(.+)$}) {
        $rpc_method = 'iscsi.targetextent.delete';
        # REST call sites pass either a bare boolean or {force=>...} as $data;
        # iscsi.targetextent.delete(id, force=False) is positional (id, bool).
        my $force = (ref($data) eq 'HASH') ? ($data->{force} ? JSON::true : JSON::false)
                  : ($data ? JSON::true : JSON::false);
        $params = [int($1), $force];

    } elsif ($base eq '/iscsi/extent') {
        if ($method eq 'POST') {
            $rpc_method = 'iscsi.extent.create';
            $params     = [$data];
        } else {
            $rpc_method = 'iscsi.extent.query';
            $params     = [[], {}];
        }

    } elsif ($base =~ m{^/iscsi/extent/id/(.+)$}) {
        $rpc_method = 'iscsi.extent.delete';
        # CONFIRMED live 2026-08-31: iscsi.extent.delete(id, remove=False,
        # force=False) is positional, NOT (id, {force=>bool}) — a {force=>...}
        # hash in position 2 fails Pydantic validation on the "remove" field.
        # REST's "force" concept maps to WS's 3rd positional "force"; "remove"
        # (whether to also delete the underlying zvol/file, which the REST
        # path never asked for since free_image deletes the dataset itself
        # afterward) stays false.
        my $force = (ref($data) eq 'HASH' && $data->{force}) ? JSON::true : JSON::false;
        $params = [int($1), JSON::false, $force];

    } elsif ($base eq '/service/reload') {
        $rpc_method = 'service.reload';
        $params     = [$data->{service}];

    } elsif ($base eq '/pool/dataset') {
        if ($method eq 'POST') {
            $rpc_method = 'pool.dataset.create';
            $params     = [$data];
        } else {
            $rpc_method = 'pool.dataset.query';
            my @filter;
            push @filter, [ 'id',   '=', $q{id} ]   if defined $q{id};
            push @filter, [ 'type', '=', $q{type} ] if defined $q{type};
            $params = [\@filter, _ws_query_opts(\%q)];
        }

    } elsif ($base =~ m{^/pool/dataset/id/(.+)/rename$}) {
        # SCALE 25.10+ only (#327). The id is URI-escaped, so it holds no "/".
        $rpc_method = 'pool.dataset.rename';
        $params     = [uri_unescape($1), $data];

    } elsif ($base =~ m{^/pool/dataset/id/(.+)$}) {
        my $id = uri_unescape($1);
        if ($method eq 'DELETE') {
            $rpc_method = 'pool.dataset.delete';
            $params     = [$id, $data // {}];
        } elsif ($method eq 'PUT') {
            $rpc_method = 'pool.dataset.update';
            $params     = [$id, $data];
        } else {
            $rpc_method = 'pool.dataset.query';
            $params     = [[[ 'id', '=', $id ]], _ws_query_opts(\%q)];
            $single     = 1;
        }

    } elsif ($base eq '/zfs/resource') {
        # WS only (SCALE 25.10+, #316): opens just the named datasets, where
        # pool.dataset.query with an id filter walks every dataset.
        $rpc_method = 'zfs.resource.query';
        $params     = [{
            paths        => [ map { uri_unescape($_) } split /,/, $q{paths} // '' ],
            properties   => [ split /,/, $q{properties} // '' ],
            get_children => (($q{get_children} // '') eq 'true' ? JSON::true : JSON::false),
        }];

    } elsif ($base eq '/zfs/snapshot') {
        if ($method eq 'POST') {
            $rpc_method = 'zfs.snapshot.create';
            $params     = [$data];
        } else {
            $rpc_method = 'zfs.snapshot.query';
            my @filter;
            push @filter, [ 'dataset', '=', uri_unescape($q{dataset}) ] if defined $q{dataset};
            my %opts;
            $opts{limit} = int($q{limit}) if defined $q{limit};
            $params = [\@filter, \%opts];
        }

    } elsif ($base =~ m{^/zfs/snapshot/id/(.+)$}) {
        $rpc_method = 'zfs.snapshot.delete';
        $params     = [uri_unescape($1)];

    } elsif ($base eq '/zfs/snapshot/rollback') {
        $rpc_method = 'zfs.snapshot.rollback';
        $params     = [$data->{id}, $data->{options}];
    }

    die "TrueNAS WebSocket transport: no JSON-RPC mapping for $method $path\n"
        unless $rpc_method;

    # A connection can still die between _ws_connect's check and the call
    # (#303). Read-only calls are safe to repeat, so reconnect and retry those
    # once. Writes are never retried: TrueNAS may already have applied them.
    my $resp = eval { _ws_call($scfg, $rpc_method, $params) };
    if (my $err = $@) {
        die $err unless $err =~ /closed unexpectedly/ && $rpc_method =~ /\.(?:query|config)$/;
        _log('warning', "$scfg->{truenas_host}: WebSocket closed during '$rpc_method' — reconnecting and retrying once");
        _ws_connect($scfg);
        $resp = _ws_call($scfg, $rpc_method, $params);
    }

    # TrueNAS can end a connection's login while leaving the socket open
    # (#319). _ws_connect keeps reusing it: pvestatd uses it every ~10 s, so
    # it is rarely idle long enough to be pinged, and on SCALE 25.10 core.ping
    # answers even without a login (verified live). Every call then fails
    # until the daemon restarts. TrueNAS rejects such a call
    # before running it, so retrying is safe for writes too: log in again on
    # a fresh connection and retry once.
    if (_ws_not_authenticated($resp)) {
        _log('warning', "$scfg->{truenas_host}: WebSocket session no longer authenticated during '$rpc_method' — logging in again and retrying once");
        _ws_drop($scfg->{truenas_host});
        _ws_connect($scfg);
        $resp = _ws_call($scfg, $rpc_method, $params);
    }

    if ($resp->{error}) {
        my $reason = (ref($resp->{error}{data}) eq 'HASH' && $resp->{error}{data}{reason})
            ? " — $resp->{error}{data}{reason}"
            : '';
        my $msg = "TrueNAS API (WebSocket) $rpc_method: "
            . ($resp->{error}{message} // 'unknown error') . $reason;
        _log('err', $msg);
        die "$msg\n";
    }

    my $result = $resp->{result};
    return $single ? (ref($result) eq 'ARRAY' ? $result->[0] : $result) : $result;
}

# Returns (and caches) the iSCSI global config { basename, ... }
sub _api_global {
    my ($scfg) = @_;
    my $host = $scfg->{truenas_host};
    $state->{$host}{global} //= _api($scfg, 'GET', '/iscsi/global') // {};
    return $state->{$host}{global};
}

# ── Private: TrueNAS domain helpers ──────────────────────────────────────────

# Returns the zvol parent dataset path: "pool" or "pool/dataset"
sub _zvol_prefix {
    my ($scfg) = @_;
    my $prefix = $scfg->{truenas_pool};
    $prefix .= "/$scfg->{truenas_dataset}" if $scfg->{truenas_dataset};
    return $prefix;
}

# Returns the iSCSI portal IP/hostname to use
sub _portal {
    my ($scfg) = @_;
    return $scfg->{truenas_portal_ip} // $scfg->{truenas_host};
}

# Returns the iSCSI global basename (e.g. "iqn.2005-10.org.freenas.ctl")
sub _basename {
    my ($scfg) = @_;
    return _api_global($scfg)->{basename} // 'iqn.2005-10.org.freenas.ctl';
}

# Finds the [ { portal, initiator, authmethod, auth } ] group list to use when
# creating new per-VM targets.  Copies the first group found on an existing
# target that uses our portal IP, so security settings (initiator group, auth)
# are inherited automatically.
sub _portal_groups_for_new_target {
    my ($scfg) = @_;

    my $portal_ip = _portal($scfg);
    my $portals   = _api($scfg, 'GET', '/iscsi/portal') // [];

    my %our_portal_ids;
    for my $p (@$portals) {
        for my $listen (@{$p->{listen} // []}) {
            my $ip = $listen->{ip} // '';
            if ($ip eq $portal_ip || $ip eq '0.0.0.0' || $ip eq '::') {
                $our_portal_ids{$p->{id}} = 1;
                last;
            }
        }
    }

    die "No iSCSI portals found listening on $portal_ip — "
      . "cannot create per-VM targets. Check truenas_portal_ip.\n"
        unless %our_portal_ids;

    my $targets = _api($scfg, 'GET', '/iscsi/target') // [];

    # Prefer copying groups from the configured base target
    if (my $base = $scfg->{truenas_target}) {
        my ($bt) = grep { $_->{name} eq $base || $base =~ /:\Q$_->{name}\E$/ } @$targets;
        if ($bt) {
            my @gs = grep { $our_portal_ids{$_->{portal}} } @{$bt->{groups} // []};
            return _clean_groups(\@gs) if @gs;
        }
    }

    # Fall back to any existing target that uses our portal
    for my $t (@$targets) {
        my @gs = grep { $our_portal_ids{$_->{portal}} } @{$t->{groups} // []};
        return _clean_groups(\@gs) if @gs;
    }

    # No existing targets — use first matching portal, no initiator restriction.
    # Force int(): hash keys are always Perl strings; encode_json must see an IV
    # to emit "portal":1 rather than "portal":"1" (rejected by Pydantic v2).
    my ($pid) = keys %our_portal_ids;
    return [ { portal => int($pid), authmethod => 'NONE' } ];
}

sub _clean_groups {
    my ($gs) = @_;
    return [ map {
        my %g = (
            portal     => int($_->{portal}),
            authmethod => $_->{authmethod} // 'NONE',
        );
        # Omit null integer fields — Pydantic v2 (SCALE 25.04+) is strict about types
        $g{initiator} = int($_->{initiator}) if defined $_->{initiator};
        $g{auth}      = int($_->{auth})      if defined $_->{auth};
        \%g
    } @$gs ];
}

# Finds or creates the per-VM iSCSI target for $vmid.
# Returns { id, iqn }.
sub _resolve_vm_target {
    my ($scfg, $vmid) = @_;
    my $host = $scfg->{truenas_host};

    return $state->{$host}{vm_targets}{$vmid}
        if $state->{$host}{vm_targets}{$vmid};

    my $target_name = "proxmox-vm-$vmid";
    my $targets     = _api($scfg, 'GET', '/iscsi/target') // [];
    my ($existing)  = grep { $_->{name} eq $target_name } @$targets;

    my ($t_id, $iqn);
    if ($existing) {
        $t_id = $existing->{id};
        $iqn  = _basename($scfg) . ":$target_name";
        _log('info', "Using existing per-VM target: $iqn (id=$t_id)");
    } else {
        my $groups = _portal_groups_for_new_target($scfg);
        my $new    = _api($scfg, 'POST', '/iscsi/target', {
            name   => $target_name,
            alias  => "Proxmox VM $vmid",
            mode   => 'ISCSI',
            groups => $groups,
        });
        $t_id = $new->{id};
        $iqn  = _basename($scfg) . ":$target_name";
        _log('info', "Created per-VM target: $iqn (id=$t_id)");
    }

    # int() after _log interpolation: string-interpolating $t_id sets its PV flag,
    # turning it into a dual-var that encode_json encodes as a string.
    $state->{$host}{vm_targets}{$vmid} = { id => int($t_id), iqn => $iqn };
    return $state->{$host}{vm_targets}{$vmid};
}

# Deletes the per-VM target if it has no remaining targetextent associations.
sub _maybe_cleanup_vm_target {
    my ($scfg, $vmid, $target_id) = @_;
    return unless defined $target_id;

    my $tes = _api($scfg, 'GET', "/iscsi/targetextent?target=$target_id") // [];
    return if @$tes;    # still has extents — don't remove

    eval { _api($scfg, 'DELETE', "/iscsi/target/id/$target_id") };
    if ($@) {
        _log('warning', "could not remove empty per-VM target id=$target_id (vm=$vmid): $@");
    } else {
        _log('info', "removed empty per-VM target id=$target_id (vm=$vmid)");
        my $host = $scfg->{truenas_host};
        delete $state->{$host}{vm_targets}{$vmid};
    }
    return;
}

# Returns true if the QEMU process for $vmid is alive.
# Returns the next unused LUN ID on the given target
sub _next_lun_id {
    my ($scfg, $target_id) = @_;
    my $tes  = _api($scfg, 'GET', "/iscsi/targetextent?target=$target_id") // [];
    my %used = map { $_->{lunid} => 1 } @$tes;
    my $lun  = 0;
    $lun++ while $used{$lun};    # hash-key lookup stringifies $lun; int() restores IV type
    return int($lun);
}

# Returns { extent_id, targetextents, targetextent_id, lun_id, target_id } for a volname,
# or undef if no extent exists.  targetextents is the full array of all associations
# (normally one, but may be >1 if duplicate rows exist from a prior failed alloc_image).
sub _find_extent {
    my ($scfg, $volname) = @_;

    my $extents = _api($scfg, 'GET', '/iscsi/extent') // [];
    my ($ext)   = grep { $_->{name} eq $volname } @$extents;
    return unless $ext;

    my $tes  = _api($scfg, 'GET', "/iscsi/targetextent?extent=$ext->{id}") // [];
    my ($te) = @$tes;

    return {
        extent_id       => $ext->{id},
        naa             => $ext->{naa},
        targetextents   => $tes,
        targetextent_id => defined $te ? $te->{id}     : undef,
        lun_id          => defined $te ? $te->{lunid}  : 0,
        target_id       => defined $te ? $te->{target} : undef,
    };
}

# Placeholder path() result for a zvol with no mapped iSCSI extent (#292).
# Never a usable device: the IQN segment is not a valid IQN, so anything that
# tries to open it fails at connect time rather than hitting the wrong LUN.
sub _unmapped_path {
    my ($scfg, $volname) = @_;
    return 'iscsi://' . _portal($scfg) . "/unmapped/$volname";
}

# Signal TrueNAS to reload the iSCSI service so new extents are visible
sub _reload_iscsi {
    my ($scfg) = @_;
    eval { _api($scfg, 'POST', '/service/reload', { service => 'iscsitarget' }) };
    _log('warning', "iSCSI reload failed (non-fatal): $@") if $@;
    return;
}

# ── PVE::Storage::Plugin interface ───────────────────────────────────────────

sub parse_volname {
    my ($class, $volname) = @_;

    if ($volname =~ /^(vm|base)-(\d+)-disk-\d+$/) {
        my ($prefix, $vmid) = ($1, $2);
        my $isBase = $prefix eq 'base' ? 1 : 0;
        return ($class->_guest_vtype($volname), $volname, $vmid, undef, undef, $isBase, 'raw');
    }

    # Cloud-init drive: vm-<vmid>-cloudinit, or base-<vmid>-cloudinit once the
    # VM is converted to a template. alloc_image already creates these (#294).
    if ($volname =~ /^(vm|base)-(\d+)-cloudinit$/) {
        my ($vmid, $isBase) = ($2, $1 eq 'base' ? 1 : 0);
        return ($class->_guest_vtype($volname), $volname, $vmid, undef, undef, $isBase, 'raw');
    }

    # RAM snapshot state volume: vm-<vmid>-state-<snapname>
    # PVE allocates one of these per snapshot when "Include RAM" is selected.
    if ($volname =~ /^vm-(\d+)-state-.+$/) {
        my $vmid = $1;
        return ($class->_guest_vtype($volname), $volname, $vmid, undef, undef, 0, 'raw');
    }

    die "unable to parse TrueNAS volume name '$volname'\n";
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;
    _resolve_token($storeid, $scfg);

    # Report the dataset the zvols live in, not the pool root (#318,
    # ADR-016), like PVE's ZFSPoolPlugin. ZFS's "available" on a child
    # dataset already allows for quotas and reservations on it and above
    # it, so used + available is right with or without a quota.
    #
    # pvestatd calls this every ~10 s on every node, so it must stay cheap
    # however many datasets the pool has (#310, #316).
    my $dataset = _zvol_prefix($scfg);
    my $enc     = uri_escape($dataset, "^A-Za-z0-9\\-_.~");

    # SCALE 25.10+: pool.dataset.query walks every dataset whenever it has a
    # filter, even with retrieve_children=false. zfs.resource.query opens
    # only the named dataset.
    if (_has_zfs_resource_query($scfg)) {
        my $res = eval {
            _api($scfg, 'GET', "/zfs/resource?paths=$enc&properties=used,available&get_children=false");
        };
        if (my $err = $@) {
            # A missing dataset is an ENOENT error here, not an empty reply.
            die "Storage dataset '$dataset' not found on $scfg->{truenas_host}\n"
                if $err =~ /\[ENOENT\]/;
            die $err unless $err =~ /Method does not exist/i;
            # Fall through to pool.dataset.query.
        } else {
            my ($r) = grep { ref $_ eq 'HASH' && ($_->{name} // '') eq $dataset } @{ $res // [] };
            die "Storage dataset '$dataset' not found on $scfg->{truenas_host}\n" unless $r;
            my $free = $r->{properties}{available}{value} // 0;
            my $used = $r->{properties}{used}{value}      // 0;
            return ($free + $used, $free, $used, 1);
        }
    }

    # Older versions: without retrieve_children=false TrueNAS builds the
    # whole dataset tree under the dataset on each call. Must be the /id/ form:
    # CORE 13 ignores the option there but returns [] when it is combined
    # with an ?id= filter (verified live 2026-11-26). Over WS, also ask for
    # only the two properties used here.
    my $qs = 'extra.retrieve_children=false';
    $qs .= '&extra.retrieve_user_props=false&extra.properties=used,available'
        if _transport($scfg) eq 'ws';
    my $ds = eval { _api($scfg, 'GET', "/pool/dataset/id/$enc?$qs") };
    if (my $err = $@) {
        # REST answers 404 for a missing dataset; WS returns an empty list.
        die $err unless $err =~ /: 404 Not Found/;
    }
    die "Storage dataset '$dataset' not found on $scfg->{truenas_host}\n"
        unless ref($ds) eq 'HASH' && ($ds->{name} // '') eq $dataset;

    my $free  = $ds->{available}{parsed} // 0;
    my $used  = $ds->{used}{parsed}      // 0;
    my $total = $free + $used;

    return ($total, $free, $used, 1);
}

sub alloc_image {
    my ($class, $storeid, $scfg, $vmid, $fmt, $name, $size_kb) = @_;
    _resolve_token($storeid, $scfg);

    die "Unsupported format '$fmt' — only raw is supported\n" if $fmt && $fmt ne 'raw';

    $name //= $class->find_free_diskname($storeid, $scfg, $vmid, 'raw');

    my $prefix = _zvol_prefix($scfg);
    my $zvol   = "$prefix/$name";
    my $size_b = int($size_kb) * 1024;

    _log('info', "alloc_image: creating zvol $zvol ($size_b bytes) for VM $vmid");

    # 1. Create the zvol
    # int() here produces a fresh IV — string interpolation in the log call above
    # sets Perl's POK flag on $size_b, which causes JSON::XS to encode it as a
    # string. SCALE 25.10 strict Pydantic rejects string-typed integers.
    _api($scfg, 'POST', '/pool/dataset', {
        name    => $zvol,
        type    => 'VOLUME',
        volsize => int($size_b),
        sparse  => JSON::true,
    });

    # Steps 2-4 wrapped in eval so the zvol is cleaned up on any failure.
    my ($extent, $target, $lun_id);
    eval {
        # 2. Create the iSCSI extent
        $extent = _api($scfg, 'POST', '/iscsi/extent', {
            name => $name,
            type => 'DISK',
            disk => "zvol/$zvol",
            ro   => JSON::false,
        });

        # 3. Associate extent with the per-VM target
        $target = _resolve_vm_target($scfg, $vmid);
        $lun_id = _next_lun_id($scfg, $target->{id});

        # int() forces fresh IV scalars — decode_json IDs can become dual-vars
        # (string+int) after log interpolation or hash-key lookup, which causes
        # encode_json to emit "7" instead of 7, rejected by Pydantic v2.
        _api($scfg, 'POST', '/iscsi/targetextent', {
            target => int($target->{id}),
            extent => int($extent->{id}),
            lunid  => int($lun_id),
        });
    };

    if (my $err = $@) {
        _log('warning', "alloc_image: partial failure — rolling back: $err");

        # Reverse order, best-effort. Target: only removed if it has no
        # remaining extents (i.e. it was just created for this disk).
        if ($target) {
            eval { _maybe_cleanup_vm_target($scfg, $vmid, $target->{id}) };
        }
        if ($extent) {
            eval { _api($scfg, 'DELETE', "/iscsi/extent/id/$extent->{id}",
                        { force => JSON::true }) };
            _log('warning', "alloc_image rollback: extent delete failed: $@") if $@;
        }
        my $zvol_id = uri_escape($zvol, "^A-Za-z0-9\\-_.~");
        eval { _api($scfg, 'DELETE', "/pool/dataset/id/$zvol_id",
                    { recursive => JSON::true }) };
        _log('warning', "alloc_image rollback: zvol delete failed: $@") if $@;

        die $err;
    }

    _reload_iscsi($scfg);

    _log('info', "alloc_image: $name ready at lun $lun_id on $target->{iqn}");
    return $name;
}

sub free_image {
    my ($class, $storeid, $scfg, $volname, $isBase) = @_;
    _resolve_token($storeid, $scfg);

    _log('info', "free_image: removing $volname");

    my ($vmid) = $volname =~ /^(?:vm|base)-(\d+)-/;

    my $ext = _find_extent($scfg, $volname);

    if ($ext) {
        # Step 1: unmap ALL LUN associations for this extent.  Normally there is
        # exactly one targetextent row, but duplicate rows can exist if a prior
        # alloc_image failed partway through and left an orphan.  force=true
        # (bare boolean) is required by SCALE 24.10 when the target has an active
        # session — e.g. removing an unused disk from a running VM.
        for my $te (@{ $ext->{targetextents} // [] }) {
            eval { _api($scfg, 'DELETE', "/iscsi/targetextent/id/$te->{id}", JSON::true) };
            _log('warning', "free_image: could not remove targetextent $te->{id}: $@") if $@;
        }

        # Step 2: delete the extent.  force=true handles any residual session
        # on a single-disk per-VM target (e.g. deleting a detached disk).
        eval {
            _api($scfg, 'DELETE', "/iscsi/extent/id/$ext->{extent_id}",
                 { force => JSON::true });
        };
        die "free_image: could not delete iSCSI extent for '$volname': $@\n" if $@;

        # Remove the per-VM target if this was its last disk
        _maybe_cleanup_vm_target($scfg, $vmid, $ext->{target_id})
            if $vmid && defined $ext->{target_id};
    } else {
        _log('warning', "free_image: no iSCSI extent found for $volname — skipping extent removal");
    }

    # Delete the zvol; recursive handles any leftover snapshots
    my $zvol    = _zvol_prefix($scfg) . "/$volname";
    my $zvol_id = uri_escape($zvol, "^A-Za-z0-9\\-_.~");
    _api($scfg, 'DELETE', "/pool/dataset/id/$zvol_id", { recursive => JSON::true });

    _log('info', "free_image: $volname removed");
    return;
}

# Reassign a disk to another VM (#327): GUI "Reassign Owner", or
# `qm disk move <vmid> <disk> --target-vmid <N>`. PVE calls this under
# cluster_lock_storage, with the source VM stopped or the disk unused, and
# only when volume_has_feature('rename') is true (SCALE 25.10+).
#
# Each VM has its own iSCSI target, so the disk has to move to the target VM's
# target as well as get a new name. Order:
#   1. unmap and delete the source extent (the zvol is kept);
#   2. rename the zvol;
#   3. create an extent on the new name and map it on the target VM's target;
#   4. remove the source VM's target if that was its last disk.
# A failure in 1-3 is rolled back in reverse, so the disk ends up where it
# started (with a new extent, so a new NAA/WWID, if the old one was deleted).
# This also holds when a call failed after TrueNAS applied it (#349).
#
# pool.dataset.rename refuses without force, and with force TrueNAS checks
# nothing (middleware 25.10 pool_/dataset.py). So the checks are ours: the
# target name must be free, and by step 2 no extent of ours points at the
# zvol any more.
sub rename_volume {
    my ($class, $scfg, $storeid, $source_volname, $target_vmid, $target_volname) = @_;
    _resolve_token($storeid, $scfg);

    die "rename_volume: TrueNAS host $scfg->{truenas_host} has no dataset rename API "
      . "(needs TrueNAS SCALE 25.10 or newer)\n"
        unless _has_dataset_rename($scfg);

    my (undef, undef, $source_vmid, undef, undef, $isBase, $format) =
        $class->parse_volname($source_volname);
    die "rename_volume: '$source_volname' is not a VM disk image\n"
        if $isBase || $source_volname !~ /^vm-\d+-disk-\d+$/;

    $target_volname //= $class->find_free_diskname($storeid, $scfg, $target_vmid, $format);
    $target_volname = $class->volname_for_format($target_volname, $format, 0)
        if $class->can('volname_for_format');
    die "rename_volume: target name '$target_volname' is not a disk of VM $target_vmid\n"
        unless $target_volname =~ /^vm-\Q$target_vmid\E-disk-\d+$/;

    my $prefix   = _zvol_prefix($scfg);
    my $src_zvol = "$prefix/$source_volname";
    my $dst_zvol = "$prefix/$target_volname";
    my $src_enc  = uri_escape($src_zvol, "^A-Za-z0-9\\-_.~");
    my $dst_enc  = uri_escape($dst_zvol, "^A-Za-z0-9\\-_.~");

    # Checks before any change. Only the WebSocket transport gets here, where
    # a missing dataset comes back empty rather than as an error.
    my $qs     = '?extra.retrieve_children=false&extra.retrieve_user_props=false&extra.properties=volsize';
    my $src_ds = _api($scfg, 'GET', "/pool/dataset/id/$src_enc$qs");
    die "rename_volume: source volume '$src_zvol' not found on $scfg->{truenas_host}\n"
        unless ref($src_ds) eq 'HASH' && ($src_ds->{id} // $src_ds->{name});
    my $dst_ds = _api($scfg, 'GET', "/pool/dataset/id/$dst_enc$qs");
    die "target volume '$target_volname' already exists\n"
        if ref($dst_ds) eq 'HASH' && ($dst_ds->{id} // $dst_ds->{name});

    my $extents = _api($scfg, 'GET', '/iscsi/extent') // [];
    die "rename_volume: an iSCSI extent named '$target_volname' already exists on "
      . "$scfg->{truenas_host}\n"
        if grep { ($_->{name} // '') eq $target_volname } @$extents;
    my ($src_ext) = grep { ($_->{name} // '') eq $source_volname } @$extents;
    # Another extent on the same zvol (made outside the plugin) would keep
    # serving the zvol under a name we are about to change.
    my @foreign = grep { ($_->{disk} // '') eq "zvol/$src_zvol"
                         && ($_->{name} // '') ne $source_volname } @$extents;
    die "rename_volume: zvol '$src_zvol' is also used by iSCSI extent(s) "
      . join(', ', map { "'$_->{name}'" } @foreign) . "\n"
        if @foreign;

    my $src_tes = $src_ext
        ? (_api($scfg, 'GET', "/iscsi/targetextent?extent=$src_ext->{id}") // [])
        : [];
    my ($src_te)      = @$src_tes;
    my $src_target_id = $src_te ? int($src_te->{target}) : undef;

    _log('info', "rename_volume: $source_volname (VM $source_vmid) -> $target_volname (VM $target_vmid)");

    # Undo steps (#349). Writes are never retried, and a call can fail after
    # TrueNAS applied it (a lost reply: timeout, closed WebSocket). So each
    # undo step is added BEFORE its call, and looks at what TrueNAS has now
    # instead of assuming the call did or did not happen. Run in reverse.
    my $exists  = sub {
        my ($enc) = @_;
        my $ds = _api($scfg, 'GET', "/pool/dataset/id/$enc$qs");
        return ref($ds) eq 'HASH' && ($ds->{id} // $ds->{name}) ? 1 : 0;
    };
    my $ext_named = sub {
        my ($name) = @_;
        my ($e) = grep { ($_->{name} // '') eq $name } @{ _api($scfg, 'GET', '/iscsi/extent') // [] };
        return $e;
    };

    my @undo;
    my ($new_extent, $target, $lun_id);
    eval {
        # 1. Unmap and delete the source extent. force: the source VM may
        #    still be running with this disk as unusedN (same as free_image).
        #    Undo: make sure an extent named for the source exists on the
        #    source zvol and has its old mappings, whichever of the calls
        #    below took effect.
        if ($src_ext) {
            push @undo, sub {
                my $ext = $ext_named->($source_volname);
                $ext //= _api($scfg, 'POST', '/iscsi/extent', {
                    name => $source_volname,
                    type => 'DISK',
                    disk => "zvol/$src_zvol",
                    ro   => JSON::false,
                });
                my %mapped = map { $_->{target} => 1 }
                    @{ _api($scfg, 'GET', "/iscsi/targetextent?extent=$ext->{id}") // [] };
                for my $te (@$src_tes) {
                    my $tid = int($te->{target});
                    next if $mapped{$tid};
                    my %used = map { $_->{lunid} => 1 }
                        @{ _api($scfg, 'GET', "/iscsi/targetextent?target=$tid") // [] };
                    _api($scfg, 'POST', '/iscsi/targetextent', {
                        target => $tid,
                        extent => int($ext->{id}),
                        lunid  => $used{ $te->{lunid} } ? int(_next_lun_id($scfg, $tid)) : int($te->{lunid}),
                    });
                }
            };
            _api($scfg, 'DELETE', "/iscsi/targetextent/id/$_->{id}", JSON::true) for @$src_tes;
            _api($scfg, 'DELETE', "/iscsi/extent/id/$src_ext->{id}", { force => JSON::true });
        }

        # 2. Rename the zvol (snapshots move with it). Undo: rename it back
        #    only if it is under the new name now.
        push @undo, sub {
            return if $exists->($src_enc);
            die "zvol is under neither '$src_zvol' nor '$dst_zvol'\n" unless $exists->($dst_enc);
            _api($scfg, 'POST', "/pool/dataset/id/$dst_enc/rename", {
                new_name  => $src_zvol,
                recursive => JSON::false,
                force     => JSON::true,
            });
        };
        _api($scfg, 'POST', "/pool/dataset/id/$src_enc/rename", {
            new_name  => $dst_zvol,
            recursive => JSON::false,
            force     => JSON::true,
        });

        # 3. New extent, mapped on the target VM's target. Undo: delete the
        #    extent with the target name if there is one (force also drops
        #    its mapping). The name was checked free above.
        push @undo, sub {
            my $e = $ext_named->($target_volname) or return;
            _api($scfg, 'DELETE', "/iscsi/extent/id/$e->{id}", { force => JSON::true });
        };
        $new_extent = _api($scfg, 'POST', '/iscsi/extent', {
            name => $target_volname,
            type => 'DISK',
            disk => "zvol/$dst_zvol",
            ro   => JSON::false,
        });

        $target = _resolve_vm_target($scfg, $target_vmid);
        $lun_id = _next_lun_id($scfg, $target->{id});
        _api($scfg, 'POST', '/iscsi/targetextent', {
            target => int($target->{id}),
            extent => int($new_extent->{id}),
            lunid  => int($lun_id),
        });
    };

    if (my $err = $@) {
        _log('warning', "rename_volume: failed — rolling back: $err");
        for my $step (reverse @undo) {
            eval { $step->() };
            _log('err', "rename_volume rollback step failed: $@") if $@;
        }
        # A target created for the target VM in step 3 and left empty.
        eval { _maybe_cleanup_vm_target($scfg, $target_vmid, $target->{id}) } if $target;
        _reload_iscsi($scfg);
        die $err;
    }

    _maybe_cleanup_vm_target($scfg, $source_vmid, $src_target_id)
        if defined $src_target_id && $src_target_id != $target->{id};
    _reload_iscsi($scfg);

    _log('info', "rename_volume: $target_volname ready at lun $lun_id on $target->{iqn}");
    return "$storeid:$target_volname";
}

sub list_images {
    my ($class, $storeid, $scfg, $vmid, $fmt, $ids) = @_;
    _resolve_token($storeid, $scfg);

    # Fetch only the storage's zvol parent and its children (#317). The old
    # "/pool/dataset?type=VOLUME" made TrueNAS read every zvol on every pool,
    # and PVE calls this on every disk create (find_free_diskname). Over WS,
    # also ask for volsize only. REST is left without a property list: CORE
    # ignores the option on /id/, and SCALE 24.10 REST has not been tested
    # with it.
    my $prefix = _zvol_prefix($scfg);
    my $enc    = uri_escape($prefix, "^A-Za-z0-9\\-_.~");
    my $qs     = _transport($scfg) eq 'ws'
        ? '?extra.retrieve_user_props=false&extra.properties=volsize'
        : '';
    my $parent = eval { _api($scfg, 'GET', "/pool/dataset/id/$enc$qs") };
    if (my $err = $@) {
        # A missing parent means no volumes yet, as with the old list query.
        return [] if $err =~ /\b404\b|not found|does not exist/i;
        die $err;
    }
    return [] unless ref $parent eq 'HASH';

    my @vols;
    for my $ds (@{ $parent->{children} // [] }) {
        next unless ref $ds eq 'HASH';
        next if defined $ds->{type} && $ds->{type} ne 'VOLUME';
        next unless defined $ds->{volsize};    # filesystems have no volsize
        my $name = $ds->{name} // '';

        next unless $name =~ s{^\Q$prefix\E/}{};
        next if $name =~ m{/};

        next unless $name =~ /^(?:vm|base|subvol)-(\d+)-/;
        my $ds_vmid = $1 + 0;

        next if defined $vmid && $ds_vmid != $vmid;

        my $volid = "$storeid:$name";
        next if $ids && !$ids->{$volid};

        my $size = 0;
        eval { $size = $ds->{volsize}{parsed} // 0 };

        push @vols, {
            volid  => $volid,
            name   => $name,
            size   => $size,
            vmid   => $ds_vmid,
            format => 'raw',
        };
    }

    return \@vols;
}

sub volume_size_info {
    my ($class, $scfg, $storeid, $volname, $timeout) = @_;
    _resolve_token($storeid, $scfg);

    my (undef, undef, undef, $parent, undef, undef, $format) = $class->parse_volname($volname);

    my $zvol = _zvol_prefix($scfg) . "/$volname";
    my $enc  = uri_escape($zvol, "^A-Za-z0-9\\-_.~");
    my $ds   = _api($scfg, 'GET', "/pool/dataset/id/$enc");
    die "volume_size_info: zvol '$zvol' not found on $scfg->{truenas_host}\n"
        unless ref $ds eq 'HASH' && defined $ds->{volsize}{parsed};

    my $size = int($ds->{volsize}{parsed});
    my $used = int($ds->{usedbydataset}{parsed} // $ds->{used}{parsed} // 0);

    # List context is (size, format, used, parent), as in ZFSPoolPlugin. A bare
    # scalar here made the content API die with "no format" (#294).
    return wantarray ? ($size, $format, $used, $parent) : $size;
}

# Grows the zvol. Without this override the base Plugin.pm version dies with
# "can't resize this image format" (#294). For a running VM, qemu-server then
# issues QMP block_resize, which makes libiscsi re-read the LUN capacity —
# TrueNAS resizes the LUN with the zvol, so no iSCSI-side call is needed here.
sub volume_resize {
    my ($class, $scfg, $storeid, $volname, $size, $running, $snapname) = @_;
    _resolve_token($storeid, $scfg);

    die "resizing a snapshot is not supported\n" if $snapname;
    $class->parse_volname($volname);    # dies on names we don't own

    # Align to 1 MiB like ZFSPoolPlugin, so volsize is always a multiple of
    # the zvol's volblocksize (TrueNAS rejects anything else).
    my $new_kb = int($size / 1024);
    $new_kb += (1024 - $new_kb % 1024) % 1024;

    my $zvol = _zvol_prefix($scfg) . "/$volname";
    my $enc  = uri_escape($zvol, "^A-Za-z0-9\\-_.~");

    _log('info', "volume_resize: $zvol to ${new_kb}K");

    # int() for a fresh IV: SCALE 25.10 Pydantic rejects string-typed integers.
    _api($scfg, 'PUT', "/pool/dataset/id/$enc", { volsize => int($new_kb * 1024) });

    return $new_kb;
}

sub path {
    my ($class, $scfg, $volname, $storeid, $snapname) = @_;
    _resolve_token($storeid, $scfg);

    my ($vtype, undef, $ds_vmid) = $class->parse_volname($volname);

    # A zvol with no extent (or an extent with no target mapping) is an orphan
    # from a failed alloc_image, manual cleanup or the v2 era. PVE's content
    # delete (pvesm free, GUI Remove) and qm destroy call path() only for the
    # owner/vtype, so dying here made such orphans undeletable (#292). Return
    # a placeholder instead — activate_volume and qemu_blockdev_options still
    # die on the same condition, so nothing can actually run against it.
    my $ext = _find_extent($scfg, $volname);
    unless ($ext && defined $ext->{target_id}) {
        _log('warning', "path: $volname has no mapped iSCSI extent — returning placeholder path");
        return (_unmapped_path($scfg, $volname), $ds_vmid, $vtype);
    }

    # Look up the target that owns this extent (per-VM or legacy shared)
    my $t        = _api($scfg, 'GET', "/iscsi/target/id/$ext->{target_id}") // {};
    my $iqn      = _basename($scfg) . ":$t->{name}";
    my $portal   = _portal($scfg);
    my $dev_path = "iscsi://$portal/$iqn/$ext->{lun_id}";

    return ($dev_path, $ds_vmid, $vtype);
}

# Override base-class qemu_blockdev_options to ensure lun is encoded as a JSON
# integer.  PVE::Storage::Plugin does lun => "$3" (string capture from the
# iscsi:// URL regex) which QEMU 9's strict blockdev schema rejects.  We build
# the hash directly from _find_extent so the value is always an IV. (#266)
# REMOVE this override once Proxmox fixes Plugin.pm to use int($3) — verify by
# checking pve-storage changelog for an iscsi lun integer fix, then confirm
# "grep 'lun =>' /usr/share/perl5/PVE/Storage/Plugin.pm" no longer quotes $3.
sub qemu_blockdev_options {
    my ($class, $scfg, $storeid, $volname, $machine_version, $options) = @_;
    _resolve_token($storeid, $scfg);

    my $ext = _find_extent($scfg, $volname);
    die "Volume '$volname' has no iSCSI extent on $scfg->{truenas_host}.\n" unless $ext;
    die "Volume '$volname' is not mapped to any iSCSI target.\n"
        unless defined $ext->{target_id};

    my $t   = _api($scfg, 'GET', "/iscsi/target/id/$ext->{target_id}") // {};
    my $iqn = _basename($scfg) . ":$t->{name}";

    return {
        driver    => 'iscsi',
        portal    => _portal($scfg),
        target    => $iqn,
        lun       => int($ext->{lun_id}),
        transport => 'tcp',
    };
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;
    _resolve_token($storeid, $scfg);
    # Check the key with one uncached call. The global config is cached per
    # host, so it alone would let a wrong key through, and PVE would not undo
    # a failed add (#347). After that, once per key and process is enough:
    # pvestatd calls this every ~10 s.
    my $host_state = _host_state($scfg->{truenas_host});
    unless ($host_state->{key_ok}{ $host_state->{api_token} }) {
        $host_state->{global} = _api($scfg, 'GET', '/iscsi/global') // {};
        $host_state->{key_ok}{ $host_state->{api_token} } = 1;
    }
    # pvestatd activates every storage on every ~10 s cycle: log only the
    # first activation per process, and again after deactivate_storage (#312).
    _log('info', "activate_storage: $storeid online")
        unless $state->{ $scfg->{truenas_host} }{online}{$storeid}++;
    return 1;
}

sub deactivate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;
    delete $state->{$scfg->{truenas_host}};
    _log('info', "deactivate_storage: $storeid offline");
    return 1;
}

sub activate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;
    _resolve_token($storeid, $scfg);
    # QEMU connects via iscsi:// (libiscsi) — no iscsiadm session needed here.
    # Just verify the extent exists so we catch config errors early.
    my $ext = _find_extent($scfg, $volname);
    die "Volume '$volname' has no iSCSI extent — was it created via this plugin?\n"
        unless $ext;
    _log('info', "activate_volume: $volname (lun $ext->{lun_id}) ready");
    return 1;
}

sub deactivate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;
    return 1;
}

sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname, $running) = @_;

    my $features = {
        copy     => { base => 1, current => 1 },
        snapshot => { current => 1, snap => 1 },
    };

    my ($vtype, undef, undef, undef, undef, $isBase) = $class->parse_volname($volname);
    my $key = $snapname ? 'snap' : ($isBase ? 'base' : 'current');

    # Reassign to another VM (#327): VM disk images only, and only where
    # TrueNAS has a public rename call. Elsewhere PVE refuses cleanly with
    # "Storage does not support moving of this disk to another VM".
    if ($feature eq 'rename') {
        return if $key ne 'current' || $volname !~ /^vm-\d+-disk-\d+$/;
        my $ok = eval { _resolve_token($storeid, $scfg); _has_dataset_rename($scfg) };
        return $ok ? 1 : undef;
    }

    return 1 if $features->{$feature} && $features->{$feature}{$key};
    return;
}

# ── Snapshot support ──────────────────────────────────────────────────────────

# Request a guest filesystem freeze before snapping a running VM's disk.
# Returning 1 causes PVE to ask the QEMU guest agent to freeze IO before the
# TrueNAS API snapshot call, ensuring write-consistency.
sub volume_snapshot_needs_fsfreeze { return 1; }

# Returns the full ZFS path for a volume: "pool[/dataset]/volname"
sub _snap_dataset {
    my ($scfg, $volname) = @_;
    return _zvol_prefix($scfg) . "/$volname";
}

# Returns the full ZFS snapshot ID: "pool[/dataset]/volname@snapname"
sub _snap_id {
    my ($scfg, $volname, $snap) = @_;
    return _zvol_prefix($scfg) . "/$volname\@$snap";
}

sub volume_snapshot {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;

    _resolve_token($storeid, $scfg);
    my $dataset = _snap_dataset($scfg, $volname);
    _log('info', "snapshot: creating $dataset\@$snap");
    _api($scfg, 'POST', '/zfs/snapshot', { dataset => $dataset, name => $snap });
    return;
}

sub volume_snapshot_delete {
    my ($class, $scfg, $storeid, $volname, $snap, $running) = @_;

    _resolve_token($storeid, $scfg);
    my $id = _snap_id($scfg, $volname, $snap);
    _log('info', "snapshot: deleting $id");

    # The snapshot API requires full URI encoding of the id path segment —
    # unlike the dataset endpoint, it does not accept bare slashes in the path.
    _api($scfg, 'DELETE', "/zfs/snapshot/id/" . uri_escape($id));
    return;
}

sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;

    _resolve_token($storeid, $scfg);
    my $id = _snap_id($scfg, $volname, $snap);
    _log('info', "snapshot: rolling back to $id");
    _api($scfg, 'POST', '/zfs/snapshot/rollback', {
        id      => $id,
        options => { force => JSON::false, recursive_clones => JSON::false },
    });
    return;
}

# ZFS only permits rollback to the most recent snapshot. If $snap is not the
# newest, list the blocking (newer) snapshots so PVE can report them.
sub volume_rollback_is_possible {
    my ($class, $scfg, $storeid, $volname, $snap, $blockers) = @_;

    my $snaps = $class->volume_snapshot_info($scfg, $storeid, $volname);
    $blockers //= [];
    my $found;

    for my $name (sort { $snaps->{$a}{timestamp} <=> $snaps->{$b}{timestamp} }
                  keys %$snaps) {
        if ($name eq $snap) {
            $found = 1;
        } elsif ($found) {
            push @$blockers, $name;
        }
    }

    die "snapshot '$snap' does not exist on '$volname'\n" if !$found;
    die "can't rollback '$snap' on '$volname' — newer snapshots exist: "
        . join(', ', @$blockers) . "\n"
        if @$blockers;

    return 1;
}

# Returns a hashref of snapshots for $volname, keyed by snapshot name:
#   { 'snapname' => { id => 'pool/vol@snapname', timestamp => $epoch }, ... }
# `timestamp` is the key PVE documents (Plugin.pm, API 15 clarification).
# `creation_time` is the name this plugin used before 4.0.6; it is kept so
# nothing that read it breaks.
sub volume_snapshot_info {
    my ($class, $scfg, $storeid, $volname) = @_;

    _resolve_token($storeid, $scfg);
    my $dataset = _snap_dataset($scfg, $volname);
    my $enc_ds  = uri_escape($dataset);
    my $snaps   = _api($scfg, 'GET', "/zfs/snapshot?dataset=$enc_ds&limit=500") // [];

    my %result;
    for my $s (@$snaps) {
        # snapshot_name is the part after @; id is the full "dataset@name" string
        my $name  = $s->{snapshot_name}
            // do { (my $n = $s->{id} // '') =~ s/^.*@//; $n };
        my $ctime = $s->{properties}{creation}{rawvalue} // 0;
        $result{$name} = {
            id            => $s->{id},
            timestamp     => int($ctime),
            creation_time => int($ctime),
        };
    }

    return \%result;
}

1;
