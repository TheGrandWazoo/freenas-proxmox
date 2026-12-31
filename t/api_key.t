#!/usr/bin/perl
# The API key is kept in /etc/pve/priv/truenas-<storeid>.key instead of in
# storage.cfg (#341, ADR-018). The add/set/remove helpers below follow what
# PVE/API2/Storage/Config.pm does around the plugin hooks.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../perl5";

use Test::More;
use File::Temp qw(tempdir);
use Storable qw(dclone);

use MockTrueNAS;
use PVE::Storage::Custom::TrueNAS;
use PVE::Storage::Custom::TrueNASMultipath;

my $TN = 'PVE::Storage::Custom::TrueNAS';
my $MP = 'PVE::Storage::Custom::TrueNASMultipath';

no warnings 'once';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
my $dir = $PVE::Storage::Custom::TrueNAS::KEY_DIR = tempdir(CLEANUP => 1);

my $api = MockTrueNAS->install();
my $apiver = 17;
my %cfg;               # storage.cfg: storeid -> section
my @warnings;
local $SIG{__WARN__} = sub { push @warnings, $_[0] };
{
    no strict 'refs';          ## no critic (TestingAndDebugging::ProhibitNoStrict)
    *{'PVE::Storage::APIVER'} = sub { return $apiver };
    *{'PVE::Storage::config'} = sub { return { ids => dclone(\%cfg) } };
}

sub file_is {
    my ($id, $want, $name) = @_;
    my $got;
    if (open(my $fh, '<', "$dir/truenas-$id.key")) { local $/; $got = <$fh>; close $fh; }
    return is($got, $want, $name);
}

sub put_file {
    my ($id, $data) = @_;
    open(my $fh, '>', "$dir/truenas-$id.key") or die $!;
    print {$fh} $data;
    close $fh;
    return;
}

sub reset_all {
    my (%section) = @_;
    unlink glob("$dir/*");
    @warnings = ();
    %cfg = %section ? (s1 => { %{ MockTrueNAS->scfg }, %section }) : ();
    delete $cfg{s1}{truenas_api_key} if %section && !defined $section{truenas_api_key};
    return;
}

# As extract_sensitive_params() in PVE::Tools.
sub extract {
    my ($param, $delete) = @_;
    my %s;
    $s{truenas_api_key} = undef if grep { $_ eq 'truenas_api_key' } @{ $delete // [] };
    my $v = delete $param->{truenas_api_key};
    $s{truenas_api_key} = $v if defined $v;
    return \%s;
}

sub add {
    my ($class, $id, $key, $activation_fails) = @_;
    my $opts = MockTrueNAS->scfg;
    $opts->{truenas_api_key} = $key;
    my $sensitive = extract($opts);
    $class->on_add_hook($id, $opts, %$sensitive);
    $cfg{$id} = dclone($opts);
    if ($activation_fails) {
        delete $cfg{$id};
        $class->on_delete_hook($id, $opts);
    }
    return 1;
}

sub set {
    my ($class, $id, $param, $delete) = @_;
    my $scfg = dclone($cfg{$id});
    my $sensitive = extract($param, $delete);
    if ($class->api < 13) {
        $class->on_update_hook($id, $param, %$sensitive);
    } else {
        $class->on_update_hook_full($id, $scfg, $param, $delete, $sensitive);
    }
    delete $scfg->{$_} for @{ $delete // [] };
    $scfg->{$_} = $param->{$_} for keys %$param;
    $cfg{$id} = $scfg;
    return 1;
}

sub remove {
    my ($class, $id) = @_;
    $class->on_delete_hook($id, dclone($cfg{$id}));
    delete $cfg{$id};
    return 1;
}

for my $class ($TN, $MP) {
    subtest "$class: add" => sub {
        reset_all();
        ok(add($class, 's1', " new-key\n"), 'with a key');
        file_is('s1', "new-key\n", 'key trimmed and written to the file');
        is((stat "$dir/truenas-s1.key")[2] & 0777, 0600, 'file mode 0600');
        ok(!exists $cfg{s1}{truenas_api_key}, 'not in storage.cfg');
        is_deeply(\@warnings, [], 'no warning');

        reset_all();
        put_file('s1', "old-key\n");
        add($class, 's1', 'new-key');
        file_is('s1', "new-key\n", 'an older file is replaced');
        like($warnings[0], qr/replacing the API key/, '... with a warning');

        for my $blank (undef, '') {
            reset_all();
            put_file('s1', 'manual-key');
            ok(add($class, 's1', $blank), 'without a key, file exists');
            file_is('s1', 'manual-key', 'file used as it is');
        }

        reset_all();
        ok(!eval { add($class, 's1', undef) }, 'no key and no file: refused');
        like($@, qr/set truenas_api_key or create \S+truenas-s1\.key/, 'message names both options');
        put_file('s1', "\n");
        ok(!eval { add($class, 's1', undef) }, 'no key and an empty file: refused');

        reset_all();
        ok(!eval { add($class, 's1', $_) }, 'malformed key refused') for "a b", "a\nb", "k\x{e9}y";
        file_is('s1', undef, 'nothing written');
    };

    subtest "$class: failed add (rule 3)" => sub {
        reset_all();
        add($class, 's1', 'new-key', 1);
        file_is('s1', undef, 'a file it wrote is removed');

        for my $key (undef, 'manual-key') {
            put_file('s1', "manual-key\n");
            add($class, 's1', $key, 1);
            file_is('s1', "manual-key\n", 'a file it did not write is kept');
        }

        # #347: a different (mistyped) key replaces the file, then the add fails
        @warnings = ();
        put_file('s1', "manual-key\n");
        add($class, 's1', 'typo-key', 1);
        file_is('s1', "manual-key\n", 'a replaced file is put back when the add fails');
        like($warnings[-1], qr/restored the previous API key/, '... with a warning');

        add($class, 's1', 'new-key');
        file_is('s1', "new-key\n", 'a successful add still replaces it');

        add($class, 's1', undef);
        remove($class, 's1');
        file_is('s1', undef, 'a later real removal in the same process removes the file');
    };

    subtest "$class: change the key" => sub {
        reset_all(truenas_api_key => 'cfg-key');
        set($class, 's1', { truenas_api_key => 'new-key' });
        file_is('s1', "new-key\n", 'new key in the file');
        ok(!exists $cfg{s1}{truenas_api_key}, 'old copy removed from storage.cfg');

        set($class, 's1', { truenas_api_key => 'newer-key' });
        file_is('s1', "newer-key\n", 'changed again without a copy in storage.cfg');
        ok(!eval { set($class, 's1', { truenas_api_key => 'a b' }) }, 'malformed key refused');
        file_is('s1', "newer-key\n", '... and the file kept');
    };

    subtest "$class: clear the key (rule 1)" => sub {
        for my $how ([{ truenas_api_key => '' }, undef], [{}, ['truenas_api_key']]) {
            my ($param, $delete) = @$how;
            my $name = $delete ? '--delete' : 'empty value';

            reset_all(truenas_api_key => 'cfg-key');
            put_file('s1', "file-key\n");
            set($class, 's1', {%$param}, $delete);
            file_is('s1', "file-key\n", "$name: file kept");
            ok(!exists $cfg{s1}{truenas_api_key}, "$name: copy removed");
            set($class, 's1', {%$param}, $delete);
            file_is('s1', "file-key\n", "$name: clearing again keeps the file");

            reset_all(truenas_api_key => 'cfg-key');
            set($class, 's1', {%$param}, $delete);
            file_is('s1', "cfg-key\n", "$name: no file, so the copy is moved to it");
            ok(!exists $cfg{s1}{truenas_api_key}, "$name: copy removed after the move");

            reset_all(truenas_ssl => 1);
            ok(!eval { set($class, 's1', {%$param}, $delete) }, "$name: refused if no key would be left");
            like($@, qr/no API key/, '... with a reason');
        }
    };

    subtest "$class: other changes" => sub {
        reset_all(truenas_api_key => 'cfg-key');
        set($class, 's1', { truenas_ssl_verify => 1 });
        file_is('s1', "cfg-key\n", 'any change moves the key to the file');
        ok(!exists $cfg{s1}{truenas_api_key}, 'copy removed');
        is($cfg{s1}{truenas_ssl_verify}, 1, 'the change itself is saved');

        reset_all(truenas_api_key => 'cfg-key');
        put_file('s1', "file-key\n");
        set($class, 's1', { truenas_api_key => 'cfg-key' });
        file_is('s1', "file-key\n", 'the stored key sent back is not a new key (rule 2)');
        ok(!exists $cfg{s1}{truenas_api_key}, 'copy removed');

        reset_all(truenas_ssl => 1);
        ok(set($class, 's1', { disable => 1 }), 'a storage without any key can still be changed');
    };

    subtest "$class: remove" => sub {
        reset_all();
        add($class, 's1', 'key-1');
        add($class, 's2', 'key-2');
        remove($class, 's1');
        file_is('s1', undef, 'file removed');
        file_is('s2', "key-2\n", 'file of another storage kept');
        $cfg{s1} = MockTrueNAS->scfg;
        ok(remove($class, 's1'), 'no file: no error');
        is_deeply(\@warnings, [], 'no warning');
    };

    subtest "$class: storage API 12" => sub {
        $apiver = 12;
        reset_all(truenas_api_key => 'cfg-key');
        set($class, 's1', { truenas_api_key => 'new-key' });
        file_is('s1', "new-key\n", 'new key in the file');
        like($warnings[0], qr/pvesm set s1 --delete truenas_api_key/, 'warns that the old copy is left');

        @warnings = ();
        set($class, 's1', {}, ['truenas_api_key']);
        file_is('s1', "new-key\n", '--delete keeps the file');
        ok(!exists $cfg{s1}{truenas_api_key}, '--delete removes the copy');
        is_deeply(\@warnings, [], 'no warning');

        reset_all(truenas_api_key => 'cfg-key');
        set($class, 's1', {}, ['truenas_api_key']);
        file_is('s1', "cfg-key\n", '--delete without a file moves the key first');

        reset_all(truenas_ssl => 1);
        ok(!eval { set($class, 's1', {}, ['truenas_api_key']) }, 'refused if no key would be left');
        $apiver = 17;
    };
}

# ── Using the key ─────────────────────────────────────────────────────────────

# Runs $code with a fake WebSocket layer and REST version call. Returns the
# keys that logged in, in order.
sub with_transport {
    my ($version, $code) = @_;
    my (@logins, @rest);
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_api_rest = sub { push @rest, 1; return $version->(); };
    local *PVE::Storage::Custom::TrueNAS::_ws_quiet = sub { return !$_[0]{dead} };
    local *IO::Socket::SSL::new       = sub { return bless {}, 'FakeSock' };
    local *PVE::Storage::Custom::TrueNAS::_ws_client = sub { return bless {}, 'FakeClient' };
    local *PVE::Storage::Custom::TrueNAS::_ws_call = sub {
        my (undef, $method, $params) = @_;
        push @logins, $params->[0] if $method eq 'auth.login_with_api_key';
        return { result => 1 };
    };
    $code->(\@logins, \@rest);
    return;
}
{
    package FakeSock;
    sub autoflush { return } sub blocking { return } sub close { $_[0]{closed} = 1; return }    ## no critic
    package FakeClient;
    sub on { my ($s, $e, $cb) = @_; $s->{$e} = $cb; return } sub connect { $_[0]{connect}->(); return }    ## no critic
}

my $resolve = $TN->can('_resolve_token');
my $connect = $TN->can('_ws_connect');
sub host { my ($h, %o) = @_; return { truenas_host => $h, truenas_pool => 'tank', %o }; }

subtest 'a changed key is used without a restart' => sub {
    reset_all();
    with_transport(sub { 'TrueNAS-25.10.1' }, sub {
        my ($logins) = @_;
        my $scfg = host('h1');
        my $use  = sub { $resolve->('s1', $scfg); return $connect->($scfg) };

        put_file('s1', "key-a\n");
        my $first = $use->();
        is($use->(), $first, 'same key: connection reused');
        put_file('s1', "key-b\n");
        isnt($use->(), $first, 'changed file: new connection');
        is_deeply($logins, ['key-a', 'key-b'], 'logged in once with each key');

        $first->{dead} = 1;
        put_file('s1', "key-c\n");
        $use->();
        ok($first->{sock}{closed}, 'dead connection of a replaced key is closed');
    });
};

subtest 'two storages on one host use their own keys' => sub {
    reset_all();
    put_file('s1', 'key-1');
    put_file('s2', 'key-2');
    with_transport(sub { 'TrueNAS-25.10.1' }, sub {
        my ($logins) = @_;
        my $scfg = host('h2');
        for my $id (qw(s1 s2 s1 s2)) { $resolve->($id, $scfg); $connect->($scfg); }
        is_deeply($logins, ['key-1', 'key-2'], 'one login each, then reused');
    });
};

subtest 'version detection after a wrong key' => sub {
    reset_all();
    put_file('s1', 'bad');
    my $reply = sub { die "401 Unauthorized\n" };
    with_transport(sub { $reply->() }, sub {
        my (undef, $rest) = @_;
        my $scfg = host('h3');
        my $transport = $TN->can('_transport');
        $resolve->('s1', $scfg);
        is($transport->($scfg), 'rest', 'detection fails: REST');
        put_file('s1', 'good');
        $reply = sub { 'TrueNAS-25.10.1' };
        $resolve->('s1', $scfg);
        is($transport->($scfg), 'ws', 'detected again with the new key');
        put_file('s1', 'other');
        $resolve->('s1', $scfg);
        $transport->($scfg);
        is(scalar @$rest, 2, 'a known version is not detected again');
    });
};

subtest 'reading the key' => sub {
    reset_all();
    my $scfg = host('h4', truenas_api_key => 'cfg-key');
    my $notices = sub { return grep { $_->[0] eq 'notice' && $_->[1] =~ /^legacy: / } @{ $api->log } };

    $resolve->('legacy', $scfg) for 1 .. 3;
    is(scalar(my @n = $notices->()), 1, 'key in storage.cfg works, with one notice per process');
    like($n[0][1], qr/pvesm set legacy --truenas_api_key ""/, 'notice names the command');
    unlike($n[0][1], qr/cfg-key/, 'notice does not contain the key');

    ok(!eval { $resolve->('none', host('h4')); 1 }, 'no key at all: refused');
    like($@, qr/not configured for storage 'none'/, '... with a reason');
    put_file('empty', "\n");
    ok(!eval { $resolve->('empty', $scfg); 1 }, 'an empty file is an error');
    like($@, qr/is empty/, '... with a reason');
};

subtest 'activation tests the key (#347)' => sub {
    reset_all();
    my $activate = sub { my ($id, $h) = @_; return eval { $TN->activate_storage($id, host($h), {}); 1 }; };
    my @calls;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *PVE::Storage::Custom::TrueNAS::_api = sub {
        my ($scfg, $method, $path) = @_;
        my $token = PVE::Storage::Custom::TrueNAS::_host_state($scfg->{truenas_host})->{api_token};
        push @calls, "$method $path";
        die "TrueNAS API GET /iscsi/global: 401 Unauthorized\n" if $token ne 'good';
        return { basename => 'iqn.test' };
    };

    put_file('a1', 'good');
    ok($activate->('a1', 'h5'), 'right key: activated');
    ok($activate->('a1', 'h5'), '... again');
    is(scalar @calls, 1, '... with one API call per key and process');

    put_file('a2', 'wrong');
    ok(!$activate->('a2', 'h5'), 'wrong key on the same host: refused, though the host is cached');
    like($@, qr/401/, '... with the API error');
    ok(!$activate->('a2', 'h5'), '... every time');
    is(scalar @calls, 3, '... each time with an API call');

    put_file('a1', 'wrong');
    ok(!$activate->('a1', 'h5'), 'a changed wrong key is refused too');
};

subtest 'key file contents (#347)' => sub {
    reset_all();
    for my $c (["\r\n", "CRLF"], ["  ", 'leading spaces']) {
        put_file('f1', "$c->[0]good-key$c->[0]");
        $resolve->('f1', host('h6'));
        is(PVE::Storage::Custom::TrueNAS::_host_state('h6')->{api_token}, 'good-key', "$c->[1] trimmed");
    }
    for my $bad ("good key", "good\nkey", "k\x{e9}y") {
        put_file('f1', $bad);
        ok(!eval { $resolve->('f1', host('h6')); 1 }, 'malformed file refused');
        like($@, qr/must hold only the key/, '... with a reason');
        unlike($@, qr/good|k\x{e9}y/, '... without the key in the message');
    }
};

unlike(join("\n", @warnings, map { $_->[1] } @{ $api->log }), qr/(?:cfg|new|file|manual)-key/,
    'no key in any warning or log message');

done_testing();
