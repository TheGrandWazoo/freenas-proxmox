#!/usr/bin/perl
# Transport detection (#352): a failed /system/version must not leave a
# long-running daemon on REST for good. REST is used meanwhile, and detection
# runs again after 60 s. A detected version is kept.

use strict;
use warnings;

my $now = 1_000_000;
BEGIN { *CORE::GLOBAL::time = sub { return $now }; }

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../perl5";

use Test::More;

use MockTrueNAS;
use PVE::Storage::Custom::TrueNAS;

my $TN        = 'PVE::Storage::Custom::TrueNAS';
my $transport = $TN->can('_transport');
my $api       = MockTrueNAS->install();

my ($calls, $reply) = (0, undef);
{
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    *PVE::Storage::Custom::TrueNAS::_api_rest = sub {
        my (undef, $method, $path) = @_;
        die "unexpected call $method $path\n" unless $path eq '/system/version';
        $calls++;
        return $reply->();
    };
}
my $unreachable = sub { die "500 Can't connect to truenas.test:443\n" };
sub scfg { my ($host) = @_; return { truenas_host => $host, truenas_pool => 'tank' }; }

subtest 'failed detection is retried' => sub {
    my $s = scfg('h1');
    $reply = $unreachable;
    is($transport->($s), 'rest', 'host unreachable: REST for now');
    is($transport->($s), 'rest', '... and the next call');
    is($calls, 1, '... without asking again at once');
    ok((grep { $_->[0] eq 'warning' && $_->[1] =~ /^h1: could not detect .* again in 60 s/ } @{ $api->log }),
       'a warning says it will try again');

    $reply = sub { 'TrueNAS-25.04.2.6' };
    $now += 59;
    is($transport->($s), 'rest', 'before 60 s: still REST');
    is($calls, 1, '... with no new call');

    $now += 1;
    is($transport->($s), 'ws', 'after 60 s: detected again, SCALE 25.04 -> WebSocket');
    is($calls, 2, '... with one new call');
    ok((grep { $_->[0] eq 'info' && $_->[1] =~ /^h1: detected version=TrueNAS-25\.04\.2\.6 -> ws/ } @{ $api->log }),
       '... and logged');

    $now += 3600;
    is($transport->($s), 'ws', 'a detected version is kept');
    is($calls, 2, '... without asking again');
};

subtest 'retries keep going while the host is down' => sub {
    my $s = scfg('h2');
    ($calls, $reply) = (0, $unreachable);
    for (1 .. 3) { is($transport->($s), 'rest', "attempt $_: REST"); $now += 60; }
    is($calls, 3, 'one call per minute, not per request');
};

subtest 'REST hosts are detected once' => sub {
    my $s = scfg('h3');
    ($calls, $reply) = (0, sub { 'TrueNAS-13.0-U6.8' });
    is($transport->($s), 'rest', 'CORE 13: REST');
    $now += 3600;
    is($transport->($s), 'rest', '... still REST later');
    is($calls, 1, '... with no second detection');
};

subtest 'a new key after a failure detects at once' => sub {
    my $resolve = $TN->can('_resolve_token');
    no strict 'vars';          ## no critic (TestingAndDebugging::ProhibitNoStrict)
    no warnings 'once';        ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local $PVE::Storage::Custom::TrueNAS::KEY_DIR = "$FindBin::Bin";
    my $s = { %{ scfg('h4') }, truenas_api_key => 'bad' };
    ($calls, $reply) = (0, sub { die "401 Unauthorized\n" });
    $resolve->('s4', $s);
    is($transport->($s), 'rest', 'wrong key: REST for now');
    $s->{truenas_api_key} = 'good';
    $reply = sub { 'TrueNAS-25.10.1' };
    $resolve->('s4', $s);
    is($transport->($s), 'ws', 'right key: detected without waiting');
    is($calls, 2, 'two calls');
};

done_testing();
