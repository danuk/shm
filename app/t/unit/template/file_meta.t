use v5.14;
use strict;
use warnings;

use Cwd qw(getcwd);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

use Core::Template;

my $original_dir = getcwd();
my $temp_dir = tempdir(CLEANUP => 1);
chdir $temp_dir or die "Can't change to temporary directory: $!";
make_path('data/templates');

my $id = 'email/notifications';
my $meta = {
    author => 'Example User',
    version => '2.1.0',
};
my $template = bless {
    file_mode => 1,
    id => $id,
    res => { id => $id },
}, 'Core::Template';

is(
    $template->set(data => 'Hello {{ name }}', settings => {}, meta => $meta),
    $id,
    'set returns the template id',
);
ok(-f "data/templates/$id.tplm", 'metadata is stored in a separate JSON file');

my $listed = $template->_list(id => $id);
is_deeply($listed->[0]{meta}, $meta, 'metadata is read back from the file');

my $legacy_id = 'legacy';
my $legacy_template = bless {
    file_mode => 1,
    id => $legacy_id,
    res => { id => $legacy_id },
}, 'Core::Template';
$legacy_template->set(data => 'Legacy template');
my $legacy_list = $legacy_template->_list(id => $legacy_id);
is_deeply($legacy_list->[0]{meta}, {}, 'templates without a metadata file have empty metadata');

ok($template->_delete(id => $id), 'template deletion succeeds');
ok(!-e "data/templates/$id.tplm", 'template deletion removes its metadata file');

chdir $original_dir or die "Can't restore working directory: $!";
done_testing;
