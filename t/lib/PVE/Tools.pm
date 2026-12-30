package PVE::Tools;

# Minimal stand-in for PVE::Tools (see PVE/Storage/Plugin.pm next to it).

use strict;
use warnings;

sub file_set_contents {
    my ($filename, $data, $perm) = @_;
    open(my $fh, '>', $filename) or die "unable to open file '$filename' - $!\n";
    chmod $perm, $filename;
    print {$fh} $data;
    close($fh) or die "closing file '$filename' failed - $!\n";
    return;
}

1;
