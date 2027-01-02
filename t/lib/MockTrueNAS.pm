package MockTrueNAS;

# In-memory fake of the TrueNAS API for unit tests. Replaces
# PVE::Storage::Custom::TrueNAS::_api (and silences _log) so plugin entry
# points can be exercised without a TrueNAS host or a PVE node.
#
# Usage:
#   my $api = MockTrueNAS->install(
#       extents       => [ { id => 1, name => 'vm-100-disk-0', naa => '0x6589cfc...' } ],
#       targetextents => [ { id => 1, extent => 1, target => 7, lunid => 0 } ],
#       targets       => [ { id => 7, name => 'proxmox-vm-100' } ],
#       datasets      => { 'tank/vm/vm-100-disk-0' => { volsize => { parsed => 1024 } } },
#   );
#   ... call plugin ...
#   $api->calls   # arrayref of [method, path, data]
#
# Options:
#   fail     => [ [ qr/.../, 'msg' ], ... ]  the call dies and has no effect
#   lose     => [ [ qr/.../, 'msg' ], ... ]  the call takes effect, then dies,
#                                           like a reply lost after TrueNAS
#                                           applied the change (#349)
#   stateful => 1  POST /iscsi/extent and /iscsi/targetextent add rows, and a
#                  dataset rename moves the dataset, so later queries see it

use strict;
use warnings;

use URI::Escape ();
use PVE::Storage::Custom::TrueNAS;

sub scfg {
    return {
        truenas_host    => 'truenas.test',
        truenas_api_key => 'test-key',
        truenas_pool    => 'tank',
        truenas_dataset => 'vm',
    };
}

sub install {
    my ($class, %db) = @_;
    my $self = bless { db => \%db, calls => [] }, $class;

    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    *PVE::Storage::Custom::TrueNAS::_log = sub { push @{ $self->{log} }, [@_]; return; };
    *PVE::Storage::Custom::TrueNAS::_api = sub { return $self->_route(@_); };

    return $self;
}

sub calls { my ($self) = @_; return $self->{calls}; }
sub log   { my ($self) = @_; return $self->{log} // []; }    ## no critic (Subroutines::ProhibitBuiltinHomonyms)

sub _route {
    my ($self, $scfg, $method, $path, $data) = @_;
    push @{ $self->{calls} }, [ $method, $path, $data ];
    my $db = $self->{db};

    # fail => [ [ qr/^POST \/iscsi\/extent$/, 'boom' ], ... ]: each entry makes
    # the first matching call die once, then is used up.
    for my $i (0 .. $#{ $db->{fail} // [] }) {
        my ($re, $msg) = @{ $db->{fail}[$i] };
        next unless "$method $path" =~ $re;
        splice @{ $db->{fail} }, $i, 1;
        die "$msg\n";
    }
    for my $i (0 .. $#{ $db->{lose} // [] }) {
        my ($re, $msg) = @{ $db->{lose}[$i] };
        next unless "$method $path" =~ $re;
        splice @{ $db->{lose} }, $i, 1;
        $self->_apply($method, $path, $data);
        die "$msg\n";
    }
    return $self->_apply($method, $path, $data);
}

sub _apply {
    my ($self, $method, $path, $data) = @_;
    my $db = $self->{db};

    if ($method eq 'GET') {
        return { basename => 'iqn.2005-10.org.freenas.ctl' } if $path eq '/iscsi/global';
        return $db->{extents} // [] if $path eq '/iscsi/extent';
        return $db->{targets} // [] if $path eq '/iscsi/target';
        return $db->{portals} // [] if $path eq '/iscsi/portal';

        if ($path =~ m{^/iscsi/targetextent\?(extent|target)=(\d+)$}) {
            my ($field, $id) = ($1, $2);
            return [ grep { $_->{$field} == $id } @{ $db->{targetextents} // [] } ];
        }
        if ($path =~ m{^/iscsi/target/id/(\d+)$}) {
            my ($t) = grep { $_->{id} == $1 } @{ $db->{targets} // [] };
            return $t;
        }
        if ($path =~ m{^/zfs/snapshot\?dataset=([^&]+)}) {
            return $db->{snapshots}{ URI::Escape::uri_unescape($1) } // [];
        }
        if ($path =~ m{^/pool/dataset/id/([^?]+)}) {
            my $name = URI::Escape::uri_unescape($1);
            return $db->{datasets}{$name};
        }
    }

    # Creates answer with a fresh id. The db is changed only when stateful.
    if ($method eq 'POST') {
        my $row = { id => 100 + ++$self->{next_id} };
        if ($db->{stateful}) {
            if ($path =~ m{^/iscsi/(extent|targetextent)$}) {
                push @{ $db->{"${1}s"} }, { %{ $data // {} }, %$row };
            } elsif ($path =~ m{^/pool/dataset/id/([^?]+)/rename$}) {
                my $from = URI::Escape::uri_unescape($1);
                my $ds   = delete $db->{datasets}{$from}
                    or die "MockTrueNAS: rename of missing dataset $from\n";
                $db->{datasets}{ $data->{new_name} } =
                    { %$ds, id => $data->{new_name}, name => $data->{new_name} };
            }
        }
        return $row;
    }

    # Deleting an iSCSI row removes it, so later queries see the change.
    if ($method eq 'DELETE' && $path =~ m{^/iscsi/(target|targetextent|extent)/id/(\d+)$}) {
        my ($table, $id) = ("${1}s", $2);
        $db->{$table} = [ grep { $_->{id} != $id } @{ $db->{$table} // [] } ];
        # Deleting an extent also removes its mappings on TrueNAS.
        $db->{targetextents} = [ grep { $_->{extent} != $id } @{ $db->{targetextents} // [] } ]
            if $db->{stateful} && $table eq 'extents';
        return;
    }
    return if $method eq 'DELETE' || $method eq 'PUT';

    die "MockTrueNAS: unhandled $method $path\n";
}

1;
