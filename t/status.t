#!/usr/bin/perl
# status() reports the dataset the storage's zvols live in,
# truenas_pool[/truenas_dataset], not the pool root (#318, ADR-016).
# Polling cost (#310): pvestatd calls status() every ~10 s on every node. It
# must fetch only that one dataset, without its children, on both
# transports — the WS shim has to carry extra.retrieve_children through.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../perl5";

use Test::More;
use JSON;

use MockTrueNAS;
use PVE::Storage::Custom::TrueNAS;

my $TN = 'PVE::Storage::Custom::TrueNAS';

sub ds { my ($name, $used, $avail) = @_;
         return { name => $name, used => { parsed => $used }, available => { parsed => $avail } }; }

subtest 'status() reports the storage dataset, without children' => sub {
    my $api = MockTrueNAS->install(datasets => {
        # The pool root holds other data too: its numbers must not be used.
        'tank'            => ds('tank', 5000, 700),
        'tank/proxmox/vm' => ds('tank/proxmox/vm', 300, 700),
    });
    my $scfg = { %{ MockTrueNAS::scfg() }, truenas_pool => 'tank/proxmox' };

    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_transport = sub { return 'rest' };
    my @r = $TN->status('store', $scfg, {});
    is_deeply(\@r, [ 1000, 700, 300, 1 ], '(total, free, used, active) from truenas_pool/truenas_dataset');

    my @gets = grep { $_->[1] =~ m{^/pool/dataset} } @{ $api->calls };
    is(scalar @gets, 1, 'one dataset call');
    is($gets[0][1], '/pool/dataset/id/tank%2Fproxmox%2Fvm?extra.retrieve_children=false',
        '/id/ form with retrieve_children=false (not ?id=, which CORE answers with [])');
};

subtest 'status() without truenas_dataset reports truenas_pool' => sub {
    my $api = MockTrueNAS->install(datasets => { 'tank/proxmox' => ds('tank/proxmox', 40, 60) });
    my $scfg = { %{ MockTrueNAS::scfg() }, truenas_pool => 'tank/proxmox' };
    delete $scfg->{truenas_dataset};
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_transport = sub { return 'rest' };
    is_deeply([ $TN->status('store', $scfg, {}) ], [ 100, 60, 40, 1 ], 'numbers of tank/proxmox');
};

subtest 'status() with a quota: total is the quota' => sub {
    # ZFS's available on a dataset with a 500 quota and 120 used is 380.
    MockTrueNAS->install(datasets => { 'tank/vm' => ds('tank/vm', 120, 380) });
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_transport = sub { return 'rest' };
    is_deeply([ $TN->status('store', MockTrueNAS::scfg(), {}) ], [ 500, 380, 120, 1 ], 'total = used + available = quota');
};

subtest 'status() dies when the dataset is missing' => sub {
    MockTrueNAS->install(datasets => { tank => ds('tank', 1, 1) });
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_transport = sub { return 'rest' };
    eval { $TN->status('store', MockTrueNAS::scfg(), {}) };
    like($@, qr/Storage dataset 'tank\/vm' not found/, 'dies, even though the pool exists');
};

# Runs _api_ws with the transport stubbed out and returns the JSON-RPC call.
sub ws_call_for {
    my ($method, $path) = @_;
    my @sent;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_ws_connect = sub { return; };
    local *PVE::Storage::Custom::TrueNAS::_ws_call    = sub {
        my (undef, $rpc, $params) = @_;
        push @sent, [ $rpc, $params ];
        return { result => [ { name => 'tank' } ] };
    };
    $TN->can('_api_ws')->(MockTrueNAS::scfg(), $method, $path);
    return $sent[0];
}

subtest 'WS shim maps extra.retrieve_children into query options' => sub {
    my ($rpc, $params) = @{ ws_call_for('GET', '/pool/dataset/id/tank?extra.retrieve_children=false') };
    is($rpc, 'pool.dataset.query', 'method');
    is_deeply($params->[0], [ [ 'id', '=', 'tank' ] ], 'filter on the id, query string stripped');
    ok(JSON::is_bool($params->[1]{extra}{retrieve_children}), 'value is a JSON boolean');
    ok(!$params->[1]{extra}{retrieve_children}, 'retrieve_children is false');

    (undef, $params) = @{ ws_call_for('GET', '/pool/dataset?id=tank&extra.retrieve_children=false') };
    ok(!$params->[1]{extra}{retrieve_children}, 'same on the filtered list form');
};

subtest 'WS shim sends empty options when there are none' => sub {
    my (undef, $params) = @{ ws_call_for('GET', '/pool/dataset/id/tank%2Fvm%2Fvm-100-disk-0') };
    is_deeply($params, [ [ [ 'id', '=', 'tank/vm/vm-100-disk-0' ] ], {} ], 'unchanged for other callers');

    (undef, $params) = @{ ws_call_for('GET', '/pool/dataset?type=VOLUME') };
    is_deeply($params->[1], {}, 'list form unchanged');
};

# #316: on SCALE 25.10+ pool.dataset.query walks every dataset whenever it has
# a filter, so status() uses zfs.resource.query there.

# Runs status() with _api replaced by $api_sub and the version check fixed.
sub status_with {
    my (%o) = @_;
    my @paths;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_log = sub { return };
    local *PVE::Storage::Custom::TrueNAS::_transport = sub { return $o{transport} };
    local *PVE::Storage::Custom::TrueNAS::_has_zfs_resource_query = sub { return $o{zrq} };
    local *PVE::Storage::Custom::TrueNAS::_api = sub {
        my (undef, undef, $path) = @_;
        push @paths, $path;
        return $o{api}->($path);
    };
    my @r = eval { $TN->status('store', { %{ MockTrueNAS::scfg() }, truenas_pool => 'tank/proxmox' }, {}) };
    return (\@r, \@paths, $@);
}

my $DS   = 'tank/proxmox/vm';
my $ENC  = 'tank%2Fproxmox%2Fvm';
my $zres = [ { name => $DS, properties => { used => { value => 300 }, available => { value => 700 } } } ];
my $pds  = ds($DS, 300, 700);

subtest '25.10+: zfs.resource.query on the storage dataset only' => sub {
    my ($r, $paths) = status_with(transport => 'ws', zrq => 1, api => sub { return $zres });
    is_deeply($r, [ 1000, 700, 300, 1 ], 'same numbers');
    is_deeply($paths, [ "/zfs/resource?paths=$ENC&properties=used,available&get_children=false" ], 'one call');

    my (undef, undef, $err) = status_with(transport => 'ws', zrq => 1, api => sub {
        return [ { name => 'tank', properties => { used => { value => 1 }, available => { value => 1 } } } ];
    });
    like($err, qr/Storage dataset '\Q$DS\E' not found/, 'a reply for another dataset is not used');
};

subtest '25.10+: falls back when the method does not exist' => sub {
    my ($r, $paths) = status_with(transport => 'ws', zrq => 1, api => sub {
        my ($p) = @_;
        die "TrueNAS API (WebSocket) zfs.resource.query: Method does not exist\n" if $p =~ m{^/zfs/};
        return $pds;
    });
    is_deeply($r, [ 1000, 700, 300, 1 ], 'numbers from pool.dataset.query');
    is(scalar @$paths, 2, 'tried zfs.resource.query, then pool.dataset');
};

subtest '25.10+: other errors and a missing pool die' => sub {
    my (undef, undef, $err) = status_with(transport => 'ws', zrq => 1, api => sub { die "boom\n" });
    like($err, qr/boom/, 'error propagates, no fallback');
    (undef, undef, $err) = status_with(transport => 'ws', zrq => 1, api => sub { return [] });
    like($err, qr/Storage dataset '\Q$DS\E' not found/, 'missing dataset');
    # What 25.10 really answers for a missing path (verified live 2026-12-25).
    (undef, undef, $err) = status_with(transport => 'ws', zrq => 1, api => sub {
        die "TrueNAS API (WebSocket) zfs.resource.query: Invalid params — [ENOENT] zfs.resource.query: '$DS': not found\n";
    });
    like($err, qr/^Storage dataset '\Q$DS\E' not found/, 'ENOENT gives the documented message');
};

subtest 'REST: a 404 gives the documented message, other errors propagate' => sub {
    # What CORE 13 really answers for a missing path (verified live 2026-12-26).
    my (undef, undef, $err) = status_with(transport => 'rest', zrq => 0, api => sub {
        die "TrueNAS API GET $_[0]: 404 Not Found\n";
    });
    like($err, qr/^Storage dataset '\Q$DS\E' not found/, '404');
    (undef, undef, $err) = status_with(transport => 'rest', zrq => 0, api => sub {
        die "TrueNAS API GET $_[0]: 401 Unauthorized\n";
    });
    like($err, qr/401 Unauthorized/, '401 is not reported as a missing dataset');
};

subtest 'WS before 25.10: pool.dataset with only the needed properties' => sub {
    my ($r, $paths) = status_with(transport => 'ws', zrq => 0, api => sub { return $pds });
    is_deeply($r, [ 1000, 700, 300, 1 ], 'same numbers');
    is_deeply($paths, [ "/pool/dataset/id/$ENC?extra.retrieve_children=false"
                        . '&extra.retrieve_user_props=false&extra.properties=used,available' ], 'path');
};

subtest 'WS shim maps /zfs/resource onto zfs.resource.query' => sub {
    my ($rpc, $params) = @{ ws_call_for('GET', '/zfs/resource?paths=tank%2Fvm,tank&properties=used,available&get_children=false') };
    is($rpc, 'zfs.resource.query', 'method');
    is_deeply($params->[0]{paths}, [ 'tank/vm', 'tank' ], 'paths unescaped');
    is_deeply($params->[0]{properties}, [ 'used', 'available' ], 'properties');
    ok(JSON::is_bool($params->[0]{get_children}) && !$params->[0]{get_children}, 'get_children is JSON false');
};

subtest '_has_zfs_resource_query version check' => sub {
    my $has = $TN->can('_has_zfs_resource_query');
    my %cases = (
        'TrueNAS-25.10.6'   => 1, 'TrueNAS-25.10.0' => 1, 'TrueNAS-26.04.0' => 1,
        'TrueNAS-25.04.2.6' => 0, 'TrueNAS-24.10.2' => 0, 'TrueNAS-13.0-U6.8' => 0,
    );
    my $i = 0;
    for my $v (sort keys %cases) {
        no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
        local *PVE::Storage::Custom::TrueNAS::_log      = sub { return };
        local *PVE::Storage::Custom::TrueNAS::_api_rest = sub { return $v };
        my $scfg = { %{ MockTrueNAS::scfg() }, truenas_host => 'v' . $i++ . '.test' };
        is($has->($scfg), $cases{$v}, $v);
    }
};

done_testing();
