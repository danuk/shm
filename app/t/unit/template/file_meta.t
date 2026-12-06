use v5.14;
use strict;
use warnings;
use utf8;

use Cwd qw(getcwd);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

use Core::Template;

{
    package Test::TemplateReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}

my $original_dir = getcwd();
my $temp_dir = tempdir(CLEANUP => 1);
chdir $temp_dir or die "Can't change to temporary directory: $!";
make_path('data/templates/email');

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
is_deeply(
    Core::Template::_api_meta(
        { rating => 5, installs => 99, owner => 'forged', form => {} },
        { rating => 3, owner => 'trusted' },
    ),
    { rating => 3, owner => 'trusted', form => {} },
    'API metadata retains trusted fields and ignores attempted replacements',
);
{
    no warnings 'redefine';
    my %forwarded;
    local *Core::Base::api_add = sub { shift; %forwarded = @_; return 1 };
    local *Core::Base::api_set = sub { shift; %forwarded = @_; return 1 };
    $template->api_add(id => 'new/name', meta => { owner => 'forged', form => {} });
    is_deeply($forwarded{meta}, { form => {} }, 'create API removes cloud-owned metadata');
    $template->api_set(meta => { rating => 5, description => 'new' });
    is_deeply($forwarded{meta}, { description => 'new' }, 'update API ignores cloud-owned metadata');
}
subtest 'template creation path validation' => sub {
    no warnings 'redefine';
    my $report = bless {}, 'Test::TemplateReport';
    my $called;
    local *Core::Template::report = sub { $report };
    local *Core::Base::api_add = sub { $called++; return 1 };

    for my $case (
        ['folder/my_template-2', 'ASCII'],
        ['каталог/имя-1', 'Cyrillic'],
        ["cafe\x{301}/９", 'combining marks and Unicode digits'],
    ) {
        $called = 0;
        ok($template->api_add(id => $case->[0]), "accepts $case->[1] path");
        is($called, 1, 'forwards valid creation');
    }

    for my $path ('', '/name', 'name/', 'a//b', './name', 'a/../b', 'name.tpl',
        'name with space', ' name', "name\n", 'name?', 'name#', 'name%', 'name*',
        'name\\part', "name\0", 'имя💰', undef, {}) {
        $called = 0;
        $report->{status} = 0;
        ok(!defined $template->api_add(id => $path), 'rejects invalid path');
        is($report->{status}, 400, 'reports a client error');
        is($called, 0, 'does not forward invalid creation');
    }
};
is($template->set(data => '', settings => {}, meta => $meta), $id, 'empty code can be saved');
$listed = $template->_list(id => $id);
is($listed->[0]{data}, '', 'empty code is read back');
is(
    scalar $template->parse(data => '{{parameter_1}}', vars => { parameter_1 => 'example' }),
    'example',
    'execution variables are available in the template',
);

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
