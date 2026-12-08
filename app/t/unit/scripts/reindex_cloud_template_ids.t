use v5.14;
use strict;
use warnings;
use Test::More;
use File::Path qw(make_path remove_tree);
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use JSON ();

my $script = "$Bin/../../../bin/reindex-cloud-template-ids.pl";
my $root = tempdir(CLEANUP => 1);
my $id = '123e4567-e89b-42d3-a456-426614174000';
my $owner = '17';
my $template_dir = "$root/$owner/catalog/first";
make_path($template_dir);
open my $identity, '>:raw', "$template_dir/template.json" or die "Cannot create identity: $!";
print {$identity} JSON->new->utf8->encode({ template_id => $id, owner_id => $owner })
    or die "Cannot write identity: $!";
close $identity or die "Cannot close identity: $!";

is(system($^X, $script, '--root', $root), 0, 'dry run completes');
ok(!-e "$root/by-id", 'dry run does not create the index');
is(system($^X, $script, '--root', $root, '--apply'), 0, 'apply writes the index');

my $json = JSON->new->utf8;
sub locator {
    my ($id) = @_;
    open my $fh, '<:raw', "$root/by-id/$id.json" or die "Cannot read locator: $!";
    my $value = $json->decode(do { local $/; <$fh> });
    close $fh or die "Cannot close locator: $!";
    return $value;
}

is(locator($id)->{path}, 'catalog/first', 'indexes the current relative catalog path');

my $moved_dir = "$root/$owner/catalog/renamed";
rename $template_dir, $moved_dir or die "Cannot move template fixture: $!";
is(system($^X, $script, '--root', $root, '--apply'), 0, 'reindex after a move completes');
is(locator($id)->{path}, 'catalog/renamed', 'updates the locator after a physical move');

remove_tree($moved_dir);
is(system($^X, $script, '--root', $root, '--apply'), 0, 'reindex after deletion completes');
ok(!-e "$root/by-id/$id.json", 'removes a stale locator after template deletion');

done_testing();
