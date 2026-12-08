use v5.14;
use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir tempfile);
use JSON ();

my $fixtures = $ENV{CLOUD_TEMPLATE_TEST_DIR};
plan skip_all => 'Set CLOUD_TEMPLATE_TEST_DIR to the Cloud template directory'
    unless defined $fixtures;

my $source = "$fixtures/public/index.tpl";
open my $source_fh, '<:raw', $source or die "Cannot read $source: $!";
my $template = do { local $/; <$source_fh> };
close $source_fh or die "Cannot close $source: $!";
my ($block) = $template =~ /\{\{ PERL \}\}(.*?)\{\{ END \}\}/s;
die "Cannot find catalog index Perl block in $source\n" unless defined $block;

my $temporary_root = tempdir(CLEANUP => 1);
my $public_root = "$temporary_root/public";
make_path($public_root);
my $source_root = q{my $root = '/app/data/cloud/templates/public';};
my $replacement_root = "my \$root = '$public_root';";
die "Cannot isolate catalog test storage\n"
    unless $block =~ s/\Q$source_root\E/$replacement_root/;

{
    package CatalogTestStash;
    sub new { bless { values => { cloud_template_id_tools => $_[1] } }, $_[0] }
    sub get { $_[0]->{values}->{$_[1]} }
    sub set { $_[0]->{values}->{$_[1]} = $_[2] }
}

my $json = JSON->new->utf8->canonical;
my $tools = {
    valid_id => sub {
        defined $_[0] && $_[0] =~ /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
    },
    lookup => sub { return { path => 'Legacy/template-0001', owner_id => '8' } },
    read_json => sub {
        my ($file) = @_;
        die "Unsafe test JSON file\n" if -l $file;
        open my $fh, '<:raw', $file or die "Cannot read $file: $!";
        my $value = $json->decode(do { local $/; <$fh> });
        close $fh or die "Cannot close $file: $!";
        die "Expected test JSON object\n" unless ref $value eq 'HASH';
        return $value;
    },
    write_json => sub {
        my ($dir, $file, $value) = @_;
        make_path($dir) unless -d $dir;
        die "Unsafe test JSON target\n" if -l "$dir/$file";
        my ($fh, $tmp) = tempfile('.catalog-test-XXXXXXXX', DIR => $dir, UNLINK => 0);
        binmode $fh, ':raw';
        print {$fh} $json->encode($value) or die "Cannot write test JSON: $!";
        close $fh or die "Cannot close test JSON: $!";
        rename $tmp, "$dir/$file" or die "Cannot replace test JSON: $!";
    },
};
my $stash = CatalogTestStash->new($tools);
eval $block;
die $@ if $@;
my $catalog = $stash->get('marketplace_catalog_tools');

for my $number (1 .. 300) {
    my $id = sprintf('00000000-0000-4000-8000-%012x', $number);
    $catalog->{change_item}->($id, sprintf('Category/template-%04d', $number), '7', 0);
}
$catalog->{change_item}->(
    '00000000-0000-4000-8000-000000000001', 'Category/template-0001', '7', 0,
);
ok(
    -f "$public_root/items/00/00000000-0000-4000-8000-000000000001.json",
    'public item markers are sharded by template ID',
);
my $initial = $catalog->{list_directory}->('Category', undef, undef, 50);
is($initial->{template_count}, 300, 're-publishing does not inflate the directory count');

my ($cursor, @ids);
while (1) {
    my $page = $catalog->{list_directory}->('Category', $cursor, undef, 50);
    push @ids, map { $_->{template_id} } @{ $page->{templates} };
    last unless $page->{next_cursor};
    $cursor = $page->{next_cursor};
}
my @expected_ids = map { sprintf('00000000-0000-4000-8000-%012x', $_) } 1 .. 300;
is_deeply(\@ids, \@expected_ids, 'template pages return every sorted entry exactly once');

$tools->{write_json}->($public_root, 'shared.json', ['00000000-0000-4000-8000-000000000301']);
$catalog->{ensure_migrated}->();
is(
    $catalog->{list_directory}->('Legacy', undef, undef, 50)->{template_count},
    1,
    'legacy public IDs are indexed once',
);

$catalog->{change_item}->('00000000-0000-4000-8000-000000000001', 'Other/moved', '7', 0);
my $removed_id = sprintf('00000000-0000-4000-8000-%012x', 150);
$catalog->{change_item}->($removed_id, undef, undef, 1);
is(
    $catalog->{list_directory}->('Category', undef, undef, 100)->{template_count},
    298,
    'moving and unpublishing update the source directory count',
);
is(
    $catalog->{list_directory}->('', undef, undef, 50)->{count},
    300,
    'moving and unpublishing update the Marketplace total',
);
is(
    scalar @{ $catalog->{all_index_entries}->("$public_root/catalog/owners/7", 'templates') },
    299,
    'owner index tracks moves and unpublishes',
);

for my $number (1 .. 130) {
    my $id = sprintf('00000000-0000-4000-8000-%012x', 1000 + $number);
    $catalog->{change_item}->($id, sprintf('Folder-%03d/item', $number), '7', 0);
}
my (@folders, $folder_cursor);
while (1) {
    my $page = $catalog->{list_directory}->('', undef, $folder_cursor, 50);
    push @folders, map { $_->{path} } @{ $page->{folders} };
    last unless $page->{next_folder_cursor};
    $folder_cursor = $page->{next_folder_cursor};
}
is(scalar @folders, 133, 'folder pages cover all Marketplace directories');

done_testing();
