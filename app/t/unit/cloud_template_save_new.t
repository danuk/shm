use v5.14;
use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);

my $fixtures = $ENV{CLOUD_TEMPLATE_TEST_DIR};
plan skip_all => 'Set CLOUD_TEMPLATE_TEST_DIR to the Cloud template directory'
    unless defined $fixtures;

open my $fh, '<:raw', "$fixtures/save.tpl" or die $!;
my $source = do { local $/; <$fh> };
close $fh or die $!;
my ($block) = $source =~ /\{\{ PERL \}\}(.*?)\{\{ END \}\}/s;
die "Cannot find save Perl block\n" unless defined $block;
my $root = tempdir(CLEANUP => 1);
my $root_literal = q{'/app/data/cloud/templates'};
my $replacement = "'$root'";
die "Cannot isolate Cloud storage\n" unless $block =~ s/\Q$root_literal\E/$replacement/;
die "Cannot isolate Linux syscall check\n"
    unless $block =~ s/require 'syscall\.ph';\s*die "renameat2 is unavailable" unless defined &SYS_renameat2;//;
die "Cannot replace Linux rename syscall\n"
    unless $block =~ s/my \$rc = syscall\(&SYS_renameat2, -100, \$tmp, -100, \$target, 1\);/my \$rc = rename(\$tmp, \$target) ? 0 : -1;/;

{
    package CloudSaveTestStash;
    sub new { bless { %{$_[1]} }, $_[0] }
    sub get { $_[0]->{$_[1]} }
    sub set { $_[0]->{$_[1]} = $_[2] }
}

my $id = '123e4567-e89b-42d3-a456-426614174000';
my $created = 0;
my $tools = {
    valid_id => sub { defined $_[0] && $_[0] eq $id },
    create_identity => sub {
        my ($owner, $path, $dir) = @_;
        ++$created;
        open my $identity, '>', "$dir/template.json" or die $!;
        print {$identity} 'existing identity' or die $!;
        close $identity or die $!;
        return { template_id => $id };
    },
};
sub save {
    my (%params) = @_;
    my $stash = CloudSaveTestStash->new({
        path => 'dir/name', version => '1.0.0', template => 'text',
        settings => {}, meta => { version => '1.0.0' },
        user_id => 10, cloud_template_create_new => 1,
        cloud_template_id_tools => $tools, %params,
    });
    eval $block;
    die $@ if $@;
    return $stash;
}

my $first = save();
is($first->{saved_identity}->{template_id}, $id, 'creates a new template with a new identity');
ok(-f "$root/10/dir/name/1.0.0/template", 'saves the new version');
my $second = save(version => '1.0.1', meta => { version => '1.0.1' });
is($second->{response_status}, 409, 'rejects a path already belonging to a template');
is($second->{response_error}, 'Template path already exists', 'reports the occupied path');
is($created, 1, 'does not reuse or replace the existing identity');
ok(!-e "$root/10/dir/name/1.0.1", 'does not create a version in the existing template');

make_path("$root/10/old/2.0.0");
my $orphan = save(path => 'old');
is($orphan->{response_status}, 409, 'rejects a path with versions but no identity');
my $invalid = save(template_id => $id);
is($invalid->{response_status}, 400, 'rejects an ID when creating a new template');

done_testing();
