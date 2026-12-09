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
    no warnings qw(redefine once);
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

subtest 'rename file-backed templates' => sub {
    no warnings qw(redefine once);
    my $report = bless {}, 'Test::TemplateReport';
    local *Core::Template::report = sub { $report };
    local *Core::Template::reset_cache = sub { 1 };
    my $source = bless { file_mode => 1, id => 'rename', res => { id => 'rename' } }, 'Core::Template';
    ok($source->lock(timeout => 3), 'file-backed templates do not require a database row lock');
    ok($source->set(data => 'code', settings => { option => 1 }, meta => { cloud_template_id => 'cloud-id' }),
        'creates a file template with sidecars');
    is_deeply($source->api_rename(id => 'rename', new_id => 'new/nested/template'),
        { success => 1, id => 'new/nested/template' }, 'moves all files to a new directory');
    ok(!-e "data/templates/rename.$_", "old $_ removed") for qw(tpl tpls tplm);
    my $renamed = $source->_list(id => 'new/nested/template')->[0];
    is($renamed->{data}, 'code', 'preserves source code');
    is_deeply($renamed->{settings}, { option => 1 }, 'preserves settings');
    is_deeply($renamed->{meta}, { cloud_template_id => 'cloud-id' }, 'preserves metadata');
    is_deeply($source->api_rename(id => 'legacy', new_id => 'long/' . ('x' x 35)),
        { success => 1, id => 'long/' . ('x' x 35) }, 'supports long file paths and missing sidecars');
    ok(!-e "data/templates/long/" . ('x' x 35) . ".tpls", 'does not create missing sidecars');
    open my $legacy_file, '>', 'data/templates/old name.tpl' or die $!;
    print {$legacy_file} 'legacy content';
    close $legacy_file or die $!;
    is_deeply($source->api_rename(id => 'old name', new_id => 'каталог/новое'),
        { success => 1, id => 'каталог/новое' }, 'renames a legacy name to a Unicode path');
    is($source->_list(id => 'каталог/новое')->[0]{data}, 'legacy content', 'Unicode destination can be read');
    my $all_templates = $source->_list;
    ok(scalar(grep { $_->{id} eq 'каталог/новое' } @$all_templates), 'Unicode destination appears in the listing');

    for my $suffix (qw(tpl tpls tplm)) {
        my $destination = "data/templates/collision.$suffix";
        open my $existing, '>', $destination or die $!;
        print {$existing} 'untouched';
        close $existing or die $!;
        ok(!defined $source->api_rename(id => 'new/nested/template', new_id => 'collision'),
            "rejects destination with existing $suffix");
        is($report->{status}, 409, 'reports destination conflict');
        ok(-f 'data/templates/new/nested/template.tpl', 'source is intact after conflict');
        open my $verify, '<', $destination or die $!;
        is(do { local $/; <$verify> }, 'untouched', 'does not overwrite destination file');
        close $verify or die $!;
        unlink $destination or die $!;
    }
    ok(!defined $source->api_rename(id => '../outside', new_id => 'safe'), 'rejects unsafe source paths');
    is($report->{status}, 400, 'unsafe source is a client error');
    ok(!defined $source->api_rename(id => 'missing', new_id => 'safe'), 'rejects missing source');
    is($report->{status}, 404, 'missing source is not found');
    symlink('new', 'data/templates/link') or die $!;
    ok(!defined $source->api_rename(id => 'new/nested/template', new_id => 'link/other'), 'rejects symlinked destination directory');
    is($report->{status}, 500, 'unsafe directory fails explicitly');
    ok(-f 'data/templates/new/nested/template.tpl', 'source remains intact after unsafe path');
};

ok($template->_delete(id => $id), 'template deletion succeeds');
ok(!-e "data/templates/$id.tplm", 'template deletion removes its metadata file');

chdir $original_dir or die "Can't restore working directory: $!";
done_testing;
