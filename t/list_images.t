#!/usr/bin/perl
# list_images scope (#317): PVE calls list_images on every disk create
# (find_free_diskname). It must fetch only the storage's zvol parent and its
# children, never every zvol on every pool.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../perl5";

use Test::More;
use JSON;

use MockTrueNAS;
use PVE::Storage::Custom::TrueNAS;

my $TN = 'PVE::Storage::Custom::TrueNAS';

sub zvol { my ($name, $size) = @_; return { name => $name, type => 'VOLUME', volsize => { parsed => $size } } }

my $parent = {
    name     => 'tank/vm',
    type     => 'FILESYSTEM',
    children => [
        zvol('tank/vm/vm-100-disk-0', 1024),
        zvol('tank/vm/vm-100-cloudinit', 4),
        zvol('tank/vm/base-200-disk-0', 2048),
        zvol('tank/vm/vm-101-disk-1', 512),
        zvol('tank/vm/other-zvol', 1),                                       # not a PVE name
        { name => 'tank/vm/vm-102-disk-0', type => 'FILESYSTEM' },         # filesystem, no volsize
        { name => 'tank/vm/sub', type => 'FILESYSTEM',
          children => [ zvol('tank/vm/sub/vm-103-disk-0', 1) ] },          # nested: not ours
    ],
};

sub list {
    my ($transport, @args) = @_;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_transport = sub { return $transport };
    return $TN->list_images('store', MockTrueNAS::scfg(), @args);
}

for my $tr (qw(rest ws)) {
    subtest "$tr: one scoped call, direct child zvols only" => sub {
        my $api  = MockTrueNAS->install(datasets => { 'tank/vm' => $parent });
        my $vols = list($tr);

        my @gets = grep { $_->[1] =~ m{^/pool/dataset} } @{ $api->calls };
        is(scalar @gets, 1, 'one dataset call');
        my $want = '/pool/dataset/id/tank%2Fvm'
            . ($tr eq 'ws' ? '?extra.retrieve_user_props=false&extra.properties=volsize' : '');
        is($gets[0][1], $want, 'scoped to the zvol parent');

        is_deeply([ sort map { $_->{volid} } @$vols ],
                  [ 'store:base-200-disk-0', 'store:vm-100-cloudinit', 'store:vm-100-disk-0', 'store:vm-101-disk-1' ],
                  'PVE-named zvols directly under the parent');
        my ($v) = grep { $_->{name} eq 'vm-100-disk-0' } @$vols;
        is_deeply($v, { volid => 'store:vm-100-disk-0', name => 'vm-100-disk-0', size => 1024,
                        vmid => 100, format => 'raw' }, 'entry fields');
    };
}

subtest 'vmid and volume-list filters' => sub {
    MockTrueNAS->install(datasets => { 'tank/vm' => $parent });
    is_deeply([ sort map { $_->{name} } @{ list('ws', 100) } ],
              [ 'vm-100-cloudinit', 'vm-100-disk-0' ], 'vmid filter');
    is_deeply([ map { $_->{name} } @{ list('ws', undef, undef, { 'store:vm-101-disk-1' => 1 }) } ],
              [ 'vm-101-disk-1' ], 'volume-list filter');
};

subtest 'missing parent dataset -> empty list' => sub {
    MockTrueNAS->install(datasets => {});
    is_deeply(list('ws'), [], 'WS: query returned nothing');

    MockTrueNAS->install();
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_api = sub {
        die "TrueNAS API GET /pool/dataset/id/tank%2Fvm: 404 Not Found\n";
    };
    is_deeply(list('rest'), [], 'REST: 404');
};

subtest 'other errors propagate' => sub {
    MockTrueNAS->install();
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_api = sub {
        die "TrueNAS API GET /pool/dataset/id/tank%2Fvm: 500 Internal Server Error\n";
    };
    eval { list('rest') };
    like($@, qr/500/, 'dies');
};

subtest 'WS shim sends extra.properties as a list' => sub {
    my @sent;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_ws_connect = sub { return; };
    local *PVE::Storage::Custom::TrueNAS::_ws_call    = sub {
        my (undef, $rpc, $params) = @_;
        push @sent, [ $rpc, $params ];
        return { result => [] };
    };
    $TN->can('_api_ws')->(MockTrueNAS::scfg(), 'GET',
        '/pool/dataset/id/tank%2Fvm?extra.retrieve_user_props=false&extra.properties=volsize,used');
    my ($rpc, $params) = @{ $sent[0] };
    is($rpc, 'pool.dataset.query', 'method');
    is_deeply($params->[0], [ [ 'id', '=', 'tank/vm' ] ], 'id filter');
    is_deeply($params->[1]{extra}{properties}, [ 'volsize', 'used' ], 'properties is an array');
    ok(JSON::is_bool($params->[1]{extra}{retrieve_user_props}) && !$params->[1]{extra}{retrieve_user_props},
       'retrieve_user_props is JSON false');
};

done_testing();
