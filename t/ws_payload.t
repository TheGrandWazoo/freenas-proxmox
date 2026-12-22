#!/usr/bin/perl
# WebSocket reply size (#328): TrueNAS sends each JSON-RPC reply as one frame,
# and Protocol::WebSocket refuses frames over 64 KiB by default. An unfiltered
# iscsi.extent.query passes that at about 140 extents on one host. The client
# must accept large replies, and a frame it still refuses must drop the
# connection, because the parser is left partway through the stream.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../perl5";

use Test::More;
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use IO::Handle;
use Protocol::WebSocket::Frame;
use Protocol::WebSocket::Handshake::Server;

use MockTrueNAS;
use PVE::Storage::Custom::TrueNAS;

my $TN = 'PVE::Storage::Custom::TrueNAS';

# A client from _ws_client that has finished its handshake, with the
# messages it decodes collected in @$in.
sub connected_client {
    my ($in) = @_;
    my $client = $TN->can('_ws_client')->('truenas.test');
    my $request = '';
    my $connected = 0;
    $client->on(write   => sub { $request .= $_[1] });
    $client->on(read    => sub { push @$in, $_[1] });
    $client->on(connect => sub { $connected = 1 });
    $client->connect;

    my $hs = Protocol::WebSocket::Handshake::Server->new;
    $hs->parse($request);
    $client->read($hs->to_string);
    die "handshake did not complete\n" unless $connected;
    return $client;
}

# An unmasked server-to-client text frame.
sub server_frame {
    my ($payload) = @_;
    return Protocol::WebSocket::Frame->new(buffer => $payload, max_payload_size => 0)->to_bytes;
}

subtest 'replies over 64 KiB are accepted' => sub {
    my @in;
    my $client = connected_client(\@in);

    my $reply = '{"jsonrpc":"2.0","id":1,"result":"' . ('x' x 200_000) . '"}';
    $client->read(server_frame($reply));
    is(scalar @in, 1, 'one message decoded');
    is(length($in[0] // ''), length($reply), 'whole 200 KB reply delivered');

    # Split across reads, the way _ws_pump feeds 64 KiB sysread chunks.
    @in = ();
    my $bytes = server_frame($reply);
    $client->read(substr($bytes, 0, 65536, '')) while length $bytes;
    is(length($in[0] // ''), length($reply), 'same reply fed in 64 KiB chunks');
};

package FakeSSL {
    our @ISA = ('IO::Handle');
    sub pending { return 0 }
}

subtest 'a refused frame drops the connection' => sub {
    socketpair(my $sock, my $peer, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
    bless $sock, 'FakeSSL';
    $peer->autoflush(1);

    my @in;
    my $client = connected_client(\@in);

    # A frame header announcing a 128 MiB payload, over the client's limit.
    print {$peer} pack('C C N N', 0x81, 127, 0, 128 * 1024 * 1024) . 'x' x 16;

    my $drops = 0;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_ws_drop = sub { $drops++; return; };
    eval { $TN->can('_ws_pump')->(MockTrueNAS::scfg(), $sock, $client, time() + 5, "call 'x'") };
    like($@, qr/too big/i, 'error propagates');
    is($drops, 1, 'connection dropped');
    is(scalar @in, 0, 'nothing delivered');
};

done_testing();
