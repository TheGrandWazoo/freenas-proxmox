#!/usr/bin/perl
# Storage API version and the API 15/16 contract (#308):
# - api() claims the node's APIVER, capped at the highest version we implement,
#   so PVE neither warns ("older storage API") nor rejects the plugin.
# - API 16 name/format helpers treat our extension-less names as raw.
# - volume_snapshot_info returns the documented `timestamp` key.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../perl5";

use Test::More;

use MockTrueNAS;
use PVE::Storage::Custom::TrueNAS;
use PVE::Storage::Custom::TrueNASMultipath;

my $TN  = 'PVE::Storage::Custom::TrueNAS';
my $MP  = 'PVE::Storage::Custom::TrueNASMultipath';
my $MAX = $TN->MAX_STORAGE_API;

is($MAX, 16, 'highest implemented storage API is 16');

# ── api() ─────────────────────────────────────────────────────────────────────

ok(!PVE::Storage->can('APIVER'), 'PVE::Storage is not loaded off-host');
is($TN->api, $MAX, 'off-host fallback is the highest implemented version');

sub with_apiver {
    my ($ver, $code) = @_;
    no strict 'refs';          ## no critic (TestingAndDebugging::ProhibitNoStrict)
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *{'PVE::Storage::APIVER'} = sub { return $ver };
    return $code->();
}

is($TN->MIN_STORAGE_API, 12, 'lowest supported storage API is 12 (PVE 9 blockdev)');

# PVE 8 (APIVER 11) must still refuse the plugin: api() > APIVER is rejected.
with_apiver(11, sub {
    ok($TN->api > 11, 'PVE 8 node (APIVER 11): api() is above APIVER, so PVE refuses to load it');
});

for my $case ([12, 12], [15, 15], [16, 16], [17, 16], [20, 16]) {
    my ($node, $want) = @$case;
    is(with_apiver($node, sub { $TN->api }), $want, "node APIVER $node -> api() $want");
    is(with_apiver($node, sub { $MP->api }), $want, "multipath inherits: APIVER $node -> $want");
}

# PVE's own acceptance rule (PVE/Storage.pm): APIVER - APIAGE <= api() <= APIVER,
# and a warning unless api() == APIVER. Check against the current node values.
with_apiver(16, sub {
    my ($apiver, $apiage) = (16, 7);
    my $v = $TN->api;
    ok($v <= $apiver && $v >= $apiver - $apiage, 'accepted by a 9.1.13 node (APIVER 16, AGE 7)');
    is($v, $apiver, 'no "older storage API" warning on a 9.1.13 node');
});

# ── API 16 name/format helpers ────────────────────────────────────────────────

is_deeply($TN->FORMAT_EXTENSION, { raw => '' }, 'only raw, with no file extension');
is_deeply($MP->FORMAT_EXTENSION, { raw => '' }, 'multipath inherits FORMAT_EXTENSION');

for my $name (qw(vm-100-disk-0 base-100-disk-1 vm-100-cloudinit base-100-cloudinit vm-100-state-snap1)) {
    is($TN->get_parsed_format($name), 'raw', "get_parsed_format($name) = raw");
}

for my $bad ('vm-100-disk-0.raw', 'vm-100-disk-0.qcow2', 'subvol-100-disk-0', 'foo') {
    ok(!eval { $TN->get_parsed_format($bad); 1 }, "get_parsed_format('$bad') dies");
}

# ── volume_snapshot_info ──────────────────────────────────────────────────────

{
    my $scfg = MockTrueNAS->scfg;
    MockTrueNAS->install(snapshots => {
        'tank/vm/vm-100-disk-0' => [
            { id => 'tank/vm/vm-100-disk-0@older', snapshot_name => 'older',
              properties => { creation => { rawvalue => '1700000000' } } },
            { id => 'tank/vm/vm-100-disk-0@newer', snapshot_name => 'newer',
              properties => { creation => { rawvalue => '1700000100' } } },
        ],
    });

    my $info = $TN->volume_snapshot_info($scfg, 'store1', 'vm-100-disk-0');
    is($info->{older}{timestamp}, 1700000000, 'documented timestamp key');
    is($info->{older}{creation_time}, 1700000000, 'creation_time kept for compatibility');
    is($info->{newer}{id}, 'tank/vm/vm-100-disk-0@newer', 'id unchanged');

    # rollback ordering now uses timestamp
    my @blockers;
    ok(!eval { $TN->volume_rollback_is_possible($scfg, 'store1', 'vm-100-disk-0', 'older', \@blockers) },
       'rollback to the older snapshot is refused');
    is_deeply(\@blockers, ['newer'], 'newer snapshot reported as the blocker');
    ok($TN->volume_rollback_is_possible($scfg, 'store1', 'vm-100-disk-0', 'newer'),
       'rollback to the newest snapshot is allowed');
}

done_testing();
