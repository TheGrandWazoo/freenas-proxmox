#!/usr/bin/perl
# rename_volume / Reassign disk to another VM (#327): the feature flag is
# version-gated (SCALE 25.10+), the extent moves to the target VM's target,
# nothing is changed when a check fails, and every partial failure is rolled
# back in reverse.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../perl5";

use Test::More;
use JSON ();

use MockTrueNAS;
use PVE::Storage::Custom::TrueNAS;
use PVE::Storage::Custom::TrueNASMultipath;

my $TN = 'PVE::Storage::Custom::TrueNAS';
my $MP = 'PVE::Storage::Custom::TrueNASMultipath';

no warnings qw(redefine once);  ## no critic (TestingAndDebugging::ProhibitNoWarnings)

our $RENAME_OK = 1;
*PVE::Storage::Custom::TrueNAS::_has_dataset_rename = sub { return $RENAME_OK };
*PVE::Storage::Custom::TrueNAS::_reload_iscsi       = sub { return };
*PVE::Storage::Custom::TrueNAS::find_free_diskname  = sub { return 'vm-200-disk-1' };

my $SRC = 'tank/vm/vm-100-disk-0';
my $DST = 'tank/vm/vm-200-disk-1';

# VM 100 has disk-0 (extent 3, lun 0 on target 7). VM 200 already has a
# target (8) with one disk at lun 0.
sub lab {
    my (%extra) = @_;
    # Clear the plugin's per-host cache (per-VM target ids) between tests.
    my $quiet = MockTrueNAS->install();
    $TN->deactivate_storage('store', MockTrueNAS::scfg());
    return MockTrueNAS->install(
        extents => [
            { id => 3, name => 'vm-100-disk-0', disk => "zvol/$SRC", naa => '0x6589cfc000000abc' },
            { id => 4, name => 'vm-200-disk-0', disk => 'zvol/tank/vm/vm-200-disk-0' },
        ],
        targetextents => [
            { id => 5, extent => 3, target => 7, lunid => 0 },
            { id => 6, extent => 4, target => 8, lunid => 0 },
        ],
        targets  => [ { id => 7, name => 'proxmox-vm-100' }, { id => 8, name => 'proxmox-vm-200' } ],
        datasets => { $SRC => { id => $SRC, name => $SRC } },
        stateful => 1,
        %extra,
    );
}

sub writes {
    my ($api) = @_;
    return [ map { "$_->[0] $_->[1]" } grep { $_->[0] ne 'GET' } @{ $api->calls } ];
}

sub reassign {
    my (@args) = @_;
    return $TN->rename_volume(MockTrueNAS::scfg(), 'store', 'vm-100-disk-0', 200, @args);
}

my $SRC_ENC = 'tank%2Fvm%2Fvm-100-disk-0';
my $DST_ENC = 'tank%2Fvm%2Fvm-200-disk-1';

# ── volume_has_feature ───────────────────────────────────────────────────────

subtest 'rename feature: only VM disks, only where TrueNAS can rename' => sub {
    MockTrueNAS->install();
    my $s = MockTrueNAS::scfg();
    ok($TN->volume_has_feature($s, 'rename', 'store', 'vm-100-disk-0'), 'disk on 25.10+');
    ok(!$TN->volume_has_feature($s, 'rename', 'store', 'vm-100-disk-0', 'snap1'), 'not a snapshot');
    ok(!$TN->volume_has_feature($s, 'rename', 'store', 'base-100-disk-0'), 'not a base image');
    ok(!$TN->volume_has_feature($s, 'rename', 'store', 'vm-100-cloudinit'), 'not cloud-init');
    ok(!$TN->volume_has_feature($s, 'rename', 'store', 'vm-100-state-snap1'), 'not a RAM state volume');

    local $RENAME_OK = 0;
    ok(!$TN->volume_has_feature($s, 'rename', 'store', 'vm-100-disk-0'), 'off before SCALE 25.10');

    local *PVE::Storage::Custom::TrueNAS::_has_dataset_rename = sub { die "host down\n" };
    ok(!$TN->volume_has_feature($s, 'rename', 'store', 'vm-100-disk-0'), 'off when the check fails');
};

subtest 'other features unchanged' => sub {
    my $s = MockTrueNAS::scfg();
    ok($TN->volume_has_feature($s, 'copy', 'store', 'vm-100-disk-0'), 'copy');
    ok($TN->volume_has_feature($s, 'snapshot', 'store', 'vm-100-disk-0'), 'snapshot');
    ok(!$TN->volume_has_feature($s, 'clone', 'store', 'vm-100-disk-0'), 'no clone');
};

# ── version gate ─────────────────────────────────────────────────────────────

subtest '_has_dataset_rename needs SCALE 25.10+' => sub {
    local *PVE::Storage::Custom::TrueNAS::_has_dataset_rename = \&PVE::Storage::Custom::TrueNAS::_scale_2510_or_newer;
    my %t = (
        'TrueNAS-25.10.6'    => [ ws   => 1 ],
        'TrueNAS-26.04.0'    => [ ws   => 1 ],
        'TrueNAS-25.04.2.6'  => [ ws   => 0 ],
        'TrueNAS-24.10.2'    => [ rest => 0 ],
        'TrueNAS-13.0-U6.8'  => [ rest => 0 ],
    );
    for my $v (sort keys %t) {
        my ($transport, $want) = @{ $t{$v} };
        local *PVE::Storage::Custom::TrueNAS::_api_rest = sub { return $v };
        my $s = { %{ MockTrueNAS::scfg() }, truenas_host => "host-$v" };
        is(PVE::Storage::Custom::TrueNAS::_has_dataset_rename($s), $want, "$v -> $want");
    }
};

# ── WebSocket mapping ────────────────────────────────────────────────────────

subtest 'WS shim maps the rename path to pool.dataset.rename' => sub {
    my @sent;
    local *PVE::Storage::Custom::TrueNAS::_ws_connect = sub { return };
    local *PVE::Storage::Custom::TrueNAS::_ws_call    = sub {
        my (undef, $rpc, $params) = @_;
        push @sent, [ $rpc, $params ];
        return { result => JSON::true };
    };
    my $data = { new_name => $DST, recursive => JSON::false, force => JSON::true };
    $TN->can('_api_ws')->(MockTrueNAS::scfg(), 'POST', "/pool/dataset/id/$SRC_ENC/rename", $data);
    is($sent[0][0], 'pool.dataset.rename', 'method');
    is_deeply($sent[0][1], [ $SRC, $data ], 'params: (id, options)');

    @sent = ();
    $TN->can('_api_ws')->(MockTrueNAS::scfg(), 'GET', "/pool/dataset/id/$SRC_ENC");
    is($sent[0][0], 'pool.dataset.query', 'plain id path still a query');
};

# ── rename_volume: success ───────────────────────────────────────────────────

subtest 'reassign moves the disk to the target VM' => sub {
    my $api = lab();
    my $volid = reassign();
    is($volid, 'store:vm-200-disk-1', 'returns the new volid');

    is_deeply(writes($api), [
        'DELETE /iscsi/targetextent/id/5',
        'DELETE /iscsi/extent/id/3',
        "POST /pool/dataset/id/$SRC_ENC/rename",
        'POST /iscsi/extent',
        'POST /iscsi/targetextent',
        'DELETE /iscsi/target/id/7',
    ], 'unmap, rename, map on VM 200, drop the empty VM 100 target');

    my %by = map { ("$_->[0] $_->[1]" => $_->[2]) } @{ $api->calls };
    my $r = $by{"POST /pool/dataset/id/$SRC_ENC/rename"};
    is($r->{new_name}, $DST, 'new zvol name');
    ok(JSON::is_bool($r->{force}) && $r->{force}, 'force (TrueNAS refuses a rename without it)');
    ok(JSON::is_bool($r->{recursive}) && !$r->{recursive}, 'not recursive');

    is_deeply($by{'POST /iscsi/extent'},
              { name => 'vm-200-disk-1', type => 'DISK', disk => "zvol/$DST", ro => JSON::false },
              'new extent on the renamed zvol');
    my $te = $by{'POST /iscsi/targetextent'};
    is($te->{target}, 8, "VM 200's existing target");
    is($te->{lunid}, 1, 'next free LUN');
    is(JSON->new->canonical->encode($te), '{"extent":102,"lunid":1,"target":8}', 'integers, not strings');
};

subtest 'source target kept while it still has disks' => sub {
    my $api = lab();
    push @{ $api->{db}{extents} }, { id => 9, name => 'vm-100-disk-1', disk => 'zvol/tank/vm/vm-100-disk-1' };
    push @{ $api->{db}{targetextents} }, { id => 10, extent => 9, target => 7, lunid => 1 };
    reassign();
    ok(!grep({ $_ eq 'DELETE /iscsi/target/id/7' } @{ writes($api) }), 'VM 100 target not removed');
};

subtest 'target VM without a target gets one' => sub {
    my $api = lab(
        portals => [ { id => 1, listen => [ { ip => '0.0.0.0' } ] } ],
    );
    $api->{db}{targets} = [ { id => 7, name => 'proxmox-vm-100', groups => [ { portal => 1, authmethod => 'NONE' } ] } ];
    $api->{db}{targetextents} = [ { id => 5, extent => 3, target => 7, lunid => 0 } ];
    reassign();
    my @w = @{ writes($api) };
    ok(grep({ $_ eq 'POST /iscsi/target' } @w), 'per-VM target created');
    my ($t) = map { $_->[2] } grep { "$_->[0] $_->[1]" eq 'POST /iscsi/target' } @{ $api->calls };
    is($t->{name}, 'proxmox-vm-200', 'named for VM 200');
};

subtest 'explicit target name and find_free_diskname' => sub {
    my $api = lab();
    is(reassign('vm-200-disk-5'), 'store:vm-200-disk-5', 'explicit name used');
    $api = lab();
    is(reassign(undef), 'store:vm-200-disk-1', 'free name picked when none given');
};

subtest 'orphan zvol (no extent) is renamed and mapped' => sub {
    my $api = lab();
    $api->{db}{extents}       = [ grep { $_->{id} != 3 } @{ $api->{db}{extents} } ];
    $api->{db}{targetextents} = [ grep { $_->{id} != 5 } @{ $api->{db}{targetextents} } ];
    reassign();
    is_deeply(writes($api), [
        "POST /pool/dataset/id/$SRC_ENC/rename",
        'POST /iscsi/extent',
        'POST /iscsi/targetextent',
    ], 'nothing to unmap');
};

# ── rename_volume: refused before any change ─────────────────────────────────

sub refused {
    my ($name, $setup, $re, @args) = @_;
    subtest $name => sub {
        my $api = lab();
        $setup->($api);
        eval { reassign(@args) };
        like($@, $re, 'dies');
        is_deeply(writes($api), [], 'no API write');
    };
    return;
}

refused('older TrueNAS', sub { $RENAME_OK = 0 }, qr/SCALE 25\.10/);
$RENAME_OK = 1;
refused('target zvol already exists',
        sub { $_[0]{db}{datasets}{$DST} = { id => $DST } }, qr/already exists/);
refused('source zvol missing', sub { delete $_[0]{db}{datasets}{$SRC} }, qr/not found/);
refused('extent with the target name exists',
        sub { push @{ $_[0]{db}{extents} }, { id => 11, name => 'vm-200-disk-1', disk => 'zvol/x' } },
        qr/extent named 'vm-200-disk-1'/);
refused('zvol also used by another extent',
        sub { push @{ $_[0]{db}{extents} }, { id => 12, name => 'manual', disk => "zvol/$SRC" } },
        qr/also used by iSCSI extent/);
refused('target name for another VM', sub { }, qr/not a disk of VM 200/, 'vm-300-disk-0');
refused('target name not a disk', sub { }, qr/not a disk of VM 200/, 'vm-200-cloudinit');

subtest 'base image and non-disk sources refused' => sub {
    my $api = lab();
    for my $v (qw(base-100-disk-0 vm-100-cloudinit vm-100-state-s1)) {
        eval { $TN->rename_volume(MockTrueNAS::scfg(), 'store', $v, 200) };
        like($@, qr/not a VM disk image/, "$v refused");
    }
    is_deeply(writes($api), [], 'no API write');
};

# ── rename_volume: rollback ──────────────────────────────────────────────────

sub failing_at {
    my ($re) = @_;
    my $api = lab(fail => [ [ $re, 'boom' ] ]);
    eval { reassign() };
    like($@, qr/boom/, 'original error re-raised');
    return writes($api), $api;
}

my @RESTORE_SRC = ('POST /iscsi/extent', 'POST /iscsi/targetextent');

subtest 'rollback: rename fails' => sub {
    my ($w, $api) = failing_at(qr{/rename$});
    is_deeply($w, [
        'DELETE /iscsi/targetextent/id/5',
        'DELETE /iscsi/extent/id/3',
        "POST /pool/dataset/id/$SRC_ENC/rename",
        @RESTORE_SRC,
    ], 'source extent recreated and mapped again');
    my ($te) = map { $_->[2] } grep { "$_->[0] $_->[1]" eq 'POST /iscsi/targetextent' } @{ $api->calls };
    is_deeply($te, { target => 7, extent => 101, lunid => 0 }, 'back on VM 100 target, same LUN');
    my ($ext) = map { $_->[2] } grep { "$_->[0] $_->[1]" eq 'POST /iscsi/extent' } @{ $api->calls };
    is($ext->{disk}, "zvol/$SRC", 'on the original zvol');
};

subtest 'rollback: new extent fails' => sub {
    my ($w) = failing_at(qr{^POST /iscsi/extent$});
    is_deeply($w, [
        'DELETE /iscsi/targetextent/id/5',
        'DELETE /iscsi/extent/id/3',
        "POST /pool/dataset/id/$SRC_ENC/rename",
        'POST /iscsi/extent',
        "POST /pool/dataset/id/$DST_ENC/rename",
        @RESTORE_SRC,
    ], 'zvol renamed back, then source restored');
};

subtest 'rollback: mapping on the target VM fails' => sub {
    my ($w, $api) = failing_at(qr{^POST /iscsi/targetextent$});
    is_deeply($w, [
        'DELETE /iscsi/targetextent/id/5',
        'DELETE /iscsi/extent/id/3',
        "POST /pool/dataset/id/$SRC_ENC/rename",
        'POST /iscsi/extent',
        'POST /iscsi/targetextent',
        'DELETE /iscsi/extent/id/102',
        "POST /pool/dataset/id/$DST_ENC/rename",
        @RESTORE_SRC,
    ], 'new extent deleted, zvol renamed back, source restored');
    my ($back) = map { $_->[2] } grep { "$_->[0] $_->[1]" eq "POST /pool/dataset/id/$DST_ENC/rename" } @{ $api->calls };
    is($back->{new_name}, $SRC, 'renamed back to the original name');
};

subtest 'rollback: deleting the source extent fails' => sub {
    my ($w, $api) = failing_at(qr{^DELETE /iscsi/extent/id/3$});
    is_deeply($w, [
        'DELETE /iscsi/targetextent/id/5',
        'DELETE /iscsi/extent/id/3',
        'POST /iscsi/targetextent',
    ], 'nothing renamed; the still-existing extent is mapped again');
    my ($te) = map { $_->[2] } grep { "$_->[0] $_->[1]" eq 'POST /iscsi/targetextent' } @{ $api->calls };
    is_deeply($te, { target => 7, extent => 3, lunid => 0 }, 'same extent, target and LUN');
};

subtest 'rollback: unmapping the source fails' => sub {
    my ($w) = failing_at(qr{^DELETE /iscsi/targetextent/id/5$});
    is_deeply($w, [ 'DELETE /iscsi/targetextent/id/5' ], 'nothing changed; nothing to undo');
};

subtest 'rollback: a failing undo step does not stop the others' => sub {
    my $api = lab(fail => [
        [ qr{^POST /iscsi/targetextent$}, 'boom' ],
        [ qr{^DELETE /iscsi/extent/id/102$}, 'undo boom' ],
    ]);
    eval { reassign() };
    like($@, qr/^boom/, 'original error re-raised, not the undo error');
    my $w = writes($api);
    ok(grep({ $_ eq "POST /pool/dataset/id/$DST_ENC/rename" } @$w), 'rename-back still attempted');
    ok(grep({ $_->[0] eq 'err' && $_->[1] =~ /rollback step failed/ } @{ $api->log }), 'undo failure logged');
};

subtest 'rollback: source LUN taken meanwhile -> next free LUN' => sub {
    my $api = lab(fail => [ [ qr{/rename$}, 'boom' ] ]);
    # Something else took LUN 0 on target 7 after the source was unmapped.
    my $orig = \&MockTrueNAS::_route;
    local *MockTrueNAS::_route = sub {
        my ($self, $scfg, $m, $p) = @_;
        push @{ $self->{db}{targetextents} }, { id => 99, extent => 98, target => 7, lunid => 0 }
            if "$m $p" =~ m{/rename$} && !grep { $_->{id} == 99 } @{ $self->{db}{targetextents} };
        return $orig->(@_);
    };
    eval { reassign() };
    my ($te) = map { $_->[2] } grep { "$_->[0] $_->[1]" eq 'POST /iscsi/targetextent' } @{ $api->calls };
    is($te->{lunid}, 1, 'LUN 1 used instead of the taken LUN 0');
};

# ── rename_volume: lost replies (#349) ───────────────────────────────────────
# TrueNAS applied the call, but the reply never came back, so the plugin sees
# an error. The rollback has to look at TrueNAS, not at which calls returned.

# After a rollback TrueNAS must look like before the reassign: the zvol under
# its old name, one extent for it, mapped on VM 100's target, and nothing new
# on VM 200's target.
sub is_back_where_it_started {
    my ($api) = @_;
    my $db = $api->{db};
    ok($db->{datasets}{$SRC} && !$db->{datasets}{$DST}, 'zvol under its old name');
    my @src = grep { $_->{name} eq 'vm-100-disk-0' } @{ $db->{extents} };
    is(scalar @src, 1, 'one extent for the source');
    is($src[0]{disk}, "zvol/$SRC", 'on the old zvol name') if @src;
    my @map = grep { @src && $_->{extent} == $src[0]{id} } @{ $db->{targetextents} };
    is_deeply([ map { [ $_->{target}, $_->{lunid} ] } @map ], [ [ 7, 0 ] ], 'mapped on VM 100 target, LUN 0');
    ok(!grep({ $_->{name} eq 'vm-200-disk-1' } @{ $db->{extents} }), 'no extent left for the new name');
    is_deeply([ map { $_->{id} } grep { $_->{target} == 8 } @{ $db->{targetextents} } ], [6],
              'VM 200 target unchanged');
    return;
}

sub losing_at {
    my ($re) = @_;
    my $api = lab(lose => [ [ $re, 'reply lost' ] ]);
    eval { reassign() };
    like($@, qr/reply lost/, 'original error re-raised');
    return $api;
}

subtest 'lost reply: rename applied' => sub {
    my $api = losing_at(qr{^POST /pool/dataset/id/\Q$SRC_ENC\E/rename$});
    ok(grep({ "$_->[0] $_->[1]" eq "POST /pool/dataset/id/$DST_ENC/rename" } @{ $api->calls }),
       'renamed back from the new name');
    is_back_where_it_started($api);
    ok(!grep({ $_->[0] eq 'err' } @{ $api->log }), 'no rollback step failed');
};

subtest 'lost reply: source extent deleted' => sub {
    my $api = losing_at(qr{^DELETE /iscsi/extent/id/3$});
    ok(!grep({ $_->[1] =~ /rename$/ } @{ $api->calls }), 'no rename either way');
    is_back_where_it_started($api);
};

subtest 'lost reply: source unmapped' => sub {
    my $api = losing_at(qr{^DELETE /iscsi/targetextent/id/5$});
    is_deeply([ grep { !/^DELETE/ } @{ writes($api) } ], [ 'POST /iscsi/targetextent' ],
              'only the mapping is put back');
    is_back_where_it_started($api);
    is($api->{db}{extents}[0]{id}, 3, 'original extent kept (same NAA/WWID)');
};

subtest 'lost reply: new extent created' => sub {
    my $api = losing_at(qr{^POST /iscsi/extent$});
    is_back_where_it_started($api);
};

subtest 'lost reply: new mapping created' => sub {
    my $api = losing_at(qr{^POST /iscsi/targetextent$});
    is_back_where_it_started($api);
};

subtest 'rename undo: zvol under neither name is reported, the rest still runs' => sub {
    my $api = lab(fail => [ [ qr{^POST /iscsi/extent$}, 'boom' ] ]);
    my $orig = \&MockTrueNAS::_apply;
    local *MockTrueNAS::_apply = sub {
        my ($self, $m, $p) = @_;
        my @r = $orig->(@_);
        # Someone removed the renamed zvol meanwhile.
        delete $self->{db}{datasets}{$DST} if "$m $p" =~ m{^POST /pool/dataset/id/\Q$SRC_ENC\E/rename$};
        return wantarray ? @r : $r[0];
    };
    eval { reassign() };
    like($@, qr/^boom/, 'original error re-raised');
    ok(!grep({ $_->[1] eq "/pool/dataset/id/$DST_ENC/rename" } @{ $api->calls }), 'no rename of a missing zvol');
    is(scalar(grep { $_->[0] eq 'err' && $_->[1] =~ /under neither/ } @{ $api->log }), 1, 'logged once');
    ok(grep({ "$_->[0] $_->[1]" eq 'POST /iscsi/targetextent' } @{ $api->calls }), 'source extent restored anyway');
};

# ── multipath ────────────────────────────────────────────────────────────────

subtest 'multipath: no local map -> plain reassign' => sub {
    my $api = lab();
    # /dev/mapper/36589cfc000000abc does not exist here, so nothing is flushed.
    is($MP->rename_volume(MockTrueNAS::scfg(), 'store', 'vm-100-disk-0', 200), 'store:vm-200-disk-1',
       'returns the new volid');
    ok(grep({ $_ eq "POST /pool/dataset/id/$SRC_ENC/rename" } @{ writes($api) }), 'zvol renamed');
};

done_testing();
