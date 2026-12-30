package PVE::Storage::Plugin;

# Minimal stand-in for PVE::Storage::Plugin so the TrueNAS plugins can be
# loaded and unit-tested off a Proxmox host. Only what the plugins call on
# the base class at load time (or in tested code paths) is provided.

use strict;
use warnings;

use PVE::Tools ();

sub new          { return bless {}, shift; }
sub register     { return; }
sub lookup_types { return []; }
sub properties   { return {}; }
sub options      { return {}; }

# As in libpve-storage-perl 9.1.26 (storage API 17).
sub guest_volume_vtype {
    my ($class, $format, $name) = @_;
    return 'images' if $class->can('api') && $class->api() < 17;
    return 'ct-vol' if $format eq 'subvol';
    return 'vm-state' if defined($name) && $name =~ m/^vm-\d+-state-/;
    return 'vm-vol';
}

sub qemu_blockdev_options { return {}; }

1;
