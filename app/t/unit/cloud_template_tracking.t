use strict;
use warnings;
use utf8;
use Test::More;
use Template;
use JSON;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Encode qw(encode decode FB_CROAK);

my $fixtures = $ENV{CLOUD_TEMPLATE_TEST_DIR};
plan skip_all => 'Set CLOUD_TEMPLATE_TEST_DIR to the Cloud template directory' unless defined $fixtures;
my $root = tempdir(CLEANUP => 1);
my $json = JSON->new->utf8->canonical;
make_path("$root/public", "$root/10/dir/name/1.0.0", "$root/10/dir/name/child/1.0.0", "$root/10/dir/private/1.0.0", "$root/20", "$root/30");
sub write_json {
    my ($path, $value) = @_;
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $json->encode($value);
    close $fh or die $!;
}
for my $path ("$root/public/shared.json", "$root/20/shared.json", "$root/30/shared.json") {
    write_json($path, ["$root/10/dir/name", "10/dir/name", "10/dir/name/child"]);
}
for my $dir ("$root/10/dir/name/1.0.0", "$root/10/dir/name/child/1.0.0", "$root/10/dir/private/1.0.0") {
    open my $fh, '>:raw', "$dir/template" or die $!;
    print {$fh} "content"; close $fh;
    write_json("$dir/settings", {});
    write_json("$dir/meta", { version => '1.0.0' });
}
write_json("$root/10/dir/name/meta", { description => 'Example' });
write_json("$root/10/dir/name/child/meta", { description => 'Child' });
write_json("$root/10/dir/name/ratings.json", { 20 => 5, 30 => 3 });

{
    package LocalReport;
    sub status { $_[0]->{status} = $_[1]; return '' }
    sub add_error { $_[0]->{error} = $_[1]; return '' }
}
{
    package LocalUser;
    sub id { $_[0]->{id} }
    sub logins { bless {}, 'LocalLogins' }
    sub us { bless { subscriptions => $_[0]->{subscriptions} }, 'LocalServices' }
    sub set_settings { return '' }
}
{
    package LocalLogins;
    sub dbh { $_[0] }
    sub selectall_arrayref { return [{ login => 'alice' }] }
    sub id {
        my ($self, $email) = @_;
        return bless { user_id => 40, verified => 1 }, 'LocalLogin' if $email eq 'known@example.org';
        return bless { user_id => 41, verified => 0 }, 'LocalLogin' if $email eq 'unverified@example.org';
        return undef;
    }
}
{
    package LocalLogin;
    sub get_settings { { email => { verified => $_[0]->{verified} } } }
    sub get_user_id { $_[0]->{user_id} }
}
{
    package LocalServices;
    sub filter {
        my ($self, $filter) = @_;
        die 'unexpected service filter' unless ref $filter eq 'HASH' && $filter->{category} eq 'shm-support';
        $self->{category} = $filter->{category};
        return $self;
    }
    sub items { [grep { ($_->{category} // 'shm-support') eq $_[0]->{category} } @{ $_[0]->{subscriptions} }] }
}
sub invoke {
    my ($name, $actor, $method, $params, $subscriptions) = @_;
    my %paths = ('public-list' => 'public/list', 'shared-list' => 'shared/list', 'shared-save' => 'shared/save');
    $name = $paths{$name} // $name;
    open my $fh, '<:raw', "$fixtures/$name.tpl" or die $!;
    my $template = decode('UTF-8', do { local $/; <$fh> }, FB_CROAK);
    close $fh;
    $template =~ s{/app/data/cloud/templates}{$root}g;
    my $report = bless {}, 'LocalReport';
    my $tt = Template->new({ START_TAG => '\{\{', END_TAG => '\}\}', EVAL_PERL => 1, ENCODING => 'utf8', INCLUDE_PATH => "$fixtures/../.." });
    my $output = '';
    local $ENV{REQUEST_METHOD} = $method;
    $subscriptions //= [{ status => 'ACTIVE', expire => '2099-01-01 00:00:00', paid => 1, expired => 0 }];
    my $user = bless { id => $actor, subscriptions => $subscriptions }, 'LocalUser';
    my $ok = $tt->process(\$template, {
        request => { params => $params, headers => {} }, user => $user, us => $user->us,
        report => $report, toJson => sub { return $json->encode($_[0]) },
    }, \$output);
    die $tt->error unless $ok;
    return (undef, $report) if $report->{status} && $output !~ /\S/;
    my $result = eval { $json->decode($output) };
    die "Invalid output $name: $output: $@" if $@;
    return ($result, $report);
}
{
    no warnings qw(redefine once);
    my %created;
    local *LocalUser::lock = sub { 1 };
    local *LocalLogins::selectall_arrayref = sub { [] };
    local *LocalLogins::id = sub { undef };
    local *LocalLogins::add = sub { shift; %created = @_; return 1 };
    my ($accepted) = invoke('identity/set', 10, 'POST', { login => 'A' x 16 });
    is($accepted->{login}, 'a' x 16, 'Cloud accepts and normalizes a 16-character template login');
    is_deeply(\%created, { login => 'a' x 16, type => 'template', user_id => 10 }, 'Cloud creates the normalized template account');
    %created = ();
    my ($rejected, $report) = invoke('identity/set', 10, 'POST', { login => 'a' x 17 });
    is($report->{status}, 400, 'Cloud rejects a 17-character template login');
    is($rejected->{error}, 'Invalid template login', 'Cloud reports the invalid login');
    is_deeply(\%created, {}, 'Cloud does not create an overlong template login');
}
{
    no warnings 'redefine';
    local *LocalLogins::selectall_arrayref = sub { [{ login => 'a' x 32 }] };
    my ($legacy) = invoke('identity/get', 10, 'GET', {});
    is($legacy->{login}, 'a' x 32, 'Cloud continues to read existing long template logins');
    my ($listing) = invoke('public-list', 20, 'GET', {});
    is($listing->{templates}[0]{owner_login}, 'a' x 32, 'Cloud continues to list templates with existing long logins');
}
my $base = { path => 'dir/name', owner_id => 10 };
my $save_params = { path => 'dir/name', version => '1.2.3', template => 'new', settings => {}, meta => { version => '1.2.3' } };
my $share_params = { path => 'dir/name', visibility => 'public', emails => [], meta => { description => 'Changed' } };
open my $initial_index, '<:raw', "$root/public/shared.json" or die $!;
my $index_before = do { local $/; <$initial_index> };
close $initial_index;
open my $initial_meta, '<:raw', "$root/10/dir/name/meta" or die $!;
my $meta_before = do { local $/; <$initial_meta> };
close $initial_meta;
my @missing_subscriptions = (
    ['missing', []],
    ['unrelated service', [{ category => 'other', status => 'ACTIVE', expire => '2099-01-01 00:00:00', paid => 1, expired => 0 }]],
);
for my $case (@missing_subscriptions) {
    for my $request (
        ['save', 'PUT', $save_params],
        ['shared-save', 'POST', $share_params],
        ['shared-save', 'POST', { %$share_params, visibility => 'selective', emails => ['test@example.org'] }],
    ) {
        my ($response, $failure) = invoke($request->[0], 10, $request->[1], $request->[2], $case->[1]);
        my $visibility = $request->[2]->{visibility} // '';
        is($failure->{status}, 404, "$case->[0] subscription blocks $request->[0] $visibility");
        like($failure->{error}, qr/Подписка не найдена/, 'subscription error is reported');
    }
}
ok(!-e "$root/10/dir/name/1.2.3", 'blocked version is not created');
open my $final_index, '<:raw', "$root/public/shared.json" or die $!;
is(do { local $/; <$final_index> }, $index_before, 'blocked publication does not alter public index');
close $final_index;
open my $final_meta, '<:raw', "$root/10/dir/name/meta" or die $!;
is(do { local $/; <$final_meta> }, $meta_before, 'blocked publication does not alter metadata');
close $final_meta;
my ($legacy_public) = invoke('public-list', 20, 'GET', {});
is(scalar(grep { $_->{path} eq 'dir/name' } @{ $legacy_public->{templates} }), 1, 'mixed legacy and relative public paths are deduplicated');
my ($legacy_shared) = invoke('shared-list', 20, 'GET', {});
is(scalar(grep { $_->{path} eq 'dir/name' } @{ $legacy_shared->{templates} }), 1, 'mixed legacy and relative shared paths are deduplicated');
my ($legacy_info) = invoke('info', 20, 'GET', { %$base });
ok(@$legacy_info, 'version info accepts mixed index formats');
my ($legacy_vote) = invoke('public/vote', 20, 'POST', { %$base, rating => 5 });
is($legacy_vote->{my_rating}, 5, 'voting accepts mixed index formats');
my ($legacy_unpublish) = invoke('public/unpublish', 10, 'POST', { path => 'dir/name' });
ok($legacy_unpublish->{success}, 'unpublishing accepts mixed index formats');
open my $after_unpublish, '<:raw', "$root/public/shared.json" or die $!;
is_deeply($json->decode(do { local $/; <$after_unpublish> }), ['10/dir/name/child'], 'unpublishing removes both path formats');
close $after_unpublish;
write_json("$root/public/shared.json", ['../10/dir/name']);
my ($invalid_index, $invalid_index_report) = invoke('public-list', 20, 'GET', {});
is($invalid_index_report->{status}, 500, 'relative traversal in an index is rejected');
write_json("$root/public/shared.json", $json->decode($index_before));
my $limit = 1024 * 1024;
my $boundary_text = ("я" x ($limit / 2 - 2)) . "\t\n\r!";
my ($boundary, $boundary_report) = invoke('save', 10, 'PUT', {
    %$save_params, path => 'limits/boundary', template => $boundary_text,
});
ok($boundary->{success}, 'UTF-8 text at the byte limit is accepted');
is(-s "$root/10/limits/boundary/1.2.3/template", $limit, 'byte limit is measured in UTF-8 bytes');
my @invalid_uploads = (
    ['oversized UTF-8 template', { template => $boundary_text . 'x' }, 413],
    ['NUL byte', { template => "a\0b" }, 400],
    ['binary control character', { template => "a\x01b" }, 400],
    ['C1 control character', { template => "a\x{85}b" }, 400],
    ['PDF file', { template => "%PDF-1.7\ntext" }, 400],
    ['invalid Unicode', { template => "\x{d800}" }, 400],
    ['oversized settings', { settings => { text => 'x' x $limit } }, 413],
    ['oversized version metadata', { meta => { version => '1.2.3', text => 'x' x $limit } }, 413],
);
for my $case (@invalid_uploads) {
    my ($response, $failure) = invoke('save', 10, 'PUT', {
        %$save_params, path => 'limits/rejected', %{ $case->[1] },
    });
    is($failure->{status}, $case->[2], "$case->[0] is rejected");
    ok($response->{error}, 'upload error is returned');
    ok(!-e "$root/10/limits/rejected", 'rejected upload creates no files');
}
my ($large_share, $large_share_report) = invoke('shared-save', 10, 'POST', {
    %$share_params, meta => { description => 'x' x $limit },
});
is($large_share_report->{status}, 413, 'oversized publication metadata is rejected');
ok($large_share->{error}, 'publication metadata error is returned');
open my $after_large_share, '<:raw', "$root/10/dir/name/meta" or die $!;
is(do { local $/; <$after_large_share> }, $meta_before, 'rejected publication preserves metadata');
close $after_large_share;
open my $after_large_index, '<:raw', "$root/public/shared.json" or die $!;
is(do { local $/; <$after_large_index> }, $index_before, 'rejected publication preserves public index');
close $after_large_index;
my ($selective_version) = invoke('save', 10, 'PUT', {
    %$save_params, path => 'subscription/selective',
});
ok($selective_version->{success}, 'selective sharing fixture created');
my ($selective_share) = invoke('shared-save', 10, 'POST', {
    %$share_params, path => 'subscription/selective', visibility => 'selective',
    emails => ['missing@example.org', 'known@example.org', 'unverified@example.org'],
});
is_deeply($selective_share, { success => 1 }, 'unknown and unverified emails are silently skipped');
open my $known_share, '<:raw', "$root/40/shared.json" or die $!;
is_deeply($json->decode(do { local $/; <$known_share> }), ["10/subscription/selective"], 'verified recipient receives relative path');
close $known_share;
ok(!-e "$root/41/shared.json", 'unverified recipient does not receive access');
my ($selective_public) = invoke('shared-save', 10, 'POST', {
    %$share_params, path => 'subscription/selective',
});
ok($selective_public->{success}, 'selective fixture can be made public');
my ($only_unknown) = invoke('shared-save', 10, 'POST', {
    %$share_params, path => 'subscription/selective', visibility => 'selective',
    emails => ['missing@example.org', 'unverified@example.org'],
});
is_deeply($only_unknown, $selective_share, 'all skipped recipients receive the same successful response');
open my $public_after_skipped, '<:raw', "$root/public/shared.json" or die $!;
my $public_after_skipped_paths = $json->decode(do { local $/; <$public_after_skipped> });
close $public_after_skipped;
ok(!grep({ $_ eq "10/subscription/selective" } @$public_after_skipped_paths), 'selective mode removes the public entry even when all recipients are skipped');
for my $case (
    ['unpaid', { status => 'ACTIVE', expire => '2099-01-01 00:00:00', paid => 0 }],
    ['blocked', { status => 'BLOCK', expire => '2099-01-01 00:00:00', paid => 1 }],
    ['expired', { status => 'ACTIVE', expire => '2000-01-01 00:00:00', paid => 1 }],
) {
    my $path = "subscription/$case->[0]";
    my ($version) = invoke('save', 10, 'PUT', { %$save_params, path => $path }, [$case->[1]]);
    ok($version->{success}, "$case->[0] subscription permits version save");
    my ($share) = invoke('shared-save', 10, 'POST', { %$share_params, path => $path }, [$case->[1]]);
    ok($share->{success}, "$case->[0] subscription permits publication");
}
my ($saved, $saved_report) = invoke('save', 10, 'PUT', {
    path => 'dir/name', version => '1.2.3', template => 'new', settings => {}, meta => { version => '1.2.3' },
});
ok($saved->{success}, 'cloud version save works with lifecycle lock');
my ($private_delete, $private_report) = invoke('delete-all', 10, 'POST', { path => 'dir/private', confirmed => 0 });
ok($private_delete->{success} && -f "$root/10/dir/private/1.0.0/template", 'unshared cloud versions are retained');
my ($published, $publish_report) = invoke('shared-save', 10, 'POST', {
    path => 'dir/name', visibility => 'public', emails => [], meta => { description => 'Example' },
});
ok($published->{success}, 'publication works with lifecycle lock');
my ($unpublished, $unpublish_report) = invoke('public/unpublish', 10, 'POST', { path => 'dir/name' }, []);
ok($unpublished->{success}, 'unpublishing remains available without a subscription');
($published, $publish_report) = invoke('shared-save', 10, 'POST', {
    path => 'dir/name', visibility => 'public', emails => [], meta => { description => 'Example' },
}, [
    { status => 'BLOCK', expire => '2099-01-01 00:00:00', paid => 1, expired => 0 },
    { status => 'ACTIVE', expire => '2099-01-01 00:00:00', paid => 1, expired => 0 },
]);
ok($published->{success}, 'a subscription is found among multiple services');
my ($value, $report) = invoke('tracking', 20, 'GET', { %$base, mode => 'read' });
is($value->{subscribed}, undef, 'new subscription is unset');
is($value->{downloads}, 0, 'new download count is zero');
($value, $report) = invoke('tracking', 20, 'POST', { %$base, mode => 'initialize', enabled => 1 });
is($value->{subscribed}, 1, 'initialize enables subscription');
($value, $report) = invoke('tracking', 20, 'POST', { %$base, mode => 'subscribe', enabled => 0 });
is($value->{subscribed}, 0, 'subscription can be disabled');
($value, $report) = invoke('tracking', 20, 'POST', { %$base, mode => 'initialize', enabled => 1 });
is($value->{subscribed}, 0, 'reimport does not change subscription');
for (1..2) { ($value, $report) = invoke('tracking', 20, 'POST', { %$base, mode => 'download' }); }
is($value->{downloads}, 1, 'repeated imports from one account count once');
($value, $report) = invoke('tracking', 30, 'POST', { %$base, mode => 'download' });
is($value->{downloads}, 2, 'different account counts separately');
my @children;
for (1..5) {
    my $pid = fork();
    die "fork failed" unless defined $pid;
    if (!$pid) {
        my ($result, $rep) = invoke('tracking', 30 + $_, 'POST', { %$base, mode => 'download' });
        exit($rep->{status} || !defined $result->{downloads} ? 1 : 0);
    }
    push @children, $pid;
}
for my $pid (@children) { waitpid($pid, 0); is($?, 0, 'concurrent download succeeds') }
($value, $report) = invoke('tracking', 20, 'GET', { %$base, mode => 'read' });
is($value->{downloads}, 7, 'concurrent downloads are not lost');
($value, $report) = invoke('tracking', 40, 'POST', { %$base, path => 'dir/private', mode => 'download' });
is($report->{status}, 404, 'unauthorized download denied');
($value, $report) = invoke('tracking', 20, 'GET', { %$base, mode => 'subscribe', enabled => 1 });
is($report->{status}, 400, 'GET cannot modify subscription');
($value, $report) = invoke('own-list', 10, 'GET', {});
my ($own) = grep { $_->{path} eq 'dir/name' } @{ $value->{templates} };
is_deeply($own, { path => 'dir/name', rating => 4, rating_count => 2, downloads => 7 }, 'owner sees aggregate statistics');
($value, $report) = invoke('public-list', 20, 'GET', {});
my ($public) = grep { $_->{path} eq 'dir/name' } @{ $value->{templates} };
is($public->{downloads}, 7, 'public catalog shows downloads');
($value, $report) = invoke('shared-list', 20, 'GET', {});
my ($shared) = grep { $_->{path} eq 'dir/name' } @{ $value->{templates} };
is($shared->{downloads}, 7, 'shared catalog shows downloads');
($value, $report) = invoke('import', 20, 'GET', { %$base, version => '1.0.0' });
is($value->{template}, 'content', 'preview reads cloud version');
($value, $report) = invoke('tracking', 20, 'GET', { %$base, mode => 'read' });
is($value->{downloads}, 7, 'preview does not count as a download');
write_json("$root/public/shared.json", ["10/dir/name/child"]);
($value, $report) = invoke('own-list', 10, 'GET', {});
ok(scalar(grep { $_->{path} eq 'dir/name' } @{ $value->{templates} }), 'selectively shared template is marked as shared');
write_json("$root/20/shared.json", ["10/dir/name/child"]);
($value, $report) = invoke('tracking', 20, 'GET', { %$base, mode => 'read' });
is($value->{subscribed}, 0, 'account can read its subscription after access is revoked');
is($value->{downloads}, undef, 'revoked account cannot read download count');
($value, $report) = invoke('tracking', 20, 'POST', { %$base, mode => 'subscribe', enabled => 0 });
is($value->{subscribed}, 0, 'revoked account can unsubscribe');
($value, $report) = invoke('tracking', 20, 'POST', { %$base, mode => 'subscribe', enabled => 1 });
is($report->{status}, 404, 'revoked account cannot subscribe');
write_json("$root/20/shared.json", ["10/dir/name", "$root/10/dir/name", "$root/10/dir/name/child"]);
open my $unexpected, '>:raw', "$root/10/dir/name/1.0.0/unexpected" or die $!;
print {$unexpected} 'keep'; close $unexpected;
($value, $report) = invoke('delete-all', 10, 'POST', { path => 'dir/name', confirmed => 1 });
is($report->{status}, 500, 'unexpected version file prevents deletion');
ok(-f "$root/10/dir/name/1.0.0/unexpected", 'unexpected file is preserved');
unlink "$root/10/dir/name/1.0.0/unexpected" or die $!;
($value, $report) = invoke('delete-all', 10, 'POST', { path => 'dir/name', confirmed => 0 });
is($report->{status}, 409, 'shared template requires confirmation');
ok(-f "$root/10/dir/name/1.0.0/template", 'unconfirmed deletion preserves version');
($value, $report) = invoke('delete-all', 10, 'POST', { path => 'dir/name', confirmed => 1 }, []);
ok($value->{success}, 'confirmed deletion succeeds');
ok(!-e "$root/10/dir/name/1.0.0", 'own version removed');
ok(!-e "$root/10/dir/name/1.2.3", 'all own versions removed');
ok(-f "$root/10/dir/name/child/1.0.0/template", 'nested template remains');
for my $file ("$root/public/shared.json", "$root/20/shared.json", "$root/30/shared.json") {
    open my $fh, '<:raw', $file or die $!;
    my $paths = $json->decode(do { local $/; <$fh> });
    close $fh;
    is_deeply($paths, ["10/dir/name/child"], 'only exact path removed and remaining paths are relative');
}
($value, $report) = invoke('delete-all', 10, 'POST', { path => 'dir/name', confirmed => 1 });
ok($value->{success}, 'confirmed deletion can be retried');
open my $marker, '>:raw', "$root/10/dir/name/.deleting" or die $!;
close $marker;
($value, $report) = invoke('delete-all', 10, 'POST', { path => 'dir/name', confirmed => 0 });
is($report->{status}, 409, 'interrupted deletion still requires confirmation after index cleanup');
($value, $report) = invoke('delete-all', 10, 'POST', { path => 'dir/name', confirmed => 1 });
ok($value->{success} && !-e "$root/10/dir/name/.deleting", 'interrupted deletion can be completed');
my $unicode_path = "кат/ша\x{0301}блон";
my $unicode_dir = "$root/10/" . encode('UTF-8', $unicode_path);
make_path("$unicode_dir/1.0.0");
write_json("$unicode_dir/1.0.0/meta", { version => '1.0.0' });
write_json("$unicode_dir/meta", { description => 'Unicode' });
write_json("$root/20/shared.json", ["10/$unicode_path"]);
($value, $report) = invoke('tracking', 20, 'POST', { path => $unicode_path, owner_id => 10, mode => 'download' });
is($value->{downloads}, 1, 'Unicode path records download');
($value, $report) = invoke('own-list', 10, 'GET', {});
ok(scalar(grep { $_->{path} eq $unicode_path } @{ $value->{templates} }), 'Unicode selective share is listed');
($value, $report) = invoke('delete-all', 10, 'POST', { path => $unicode_path, confirmed => 1 });
ok($value->{success} && !-d "$unicode_dir/1.0.0", 'Unicode template versions are deleted');
done_testing();
