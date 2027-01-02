use v5.14;
use strict;
use warnings;
use utf8;

use DBI;
use JSON ();
use Test::More;
use URI::Escape qw(uri_escape_utf8);
use Core::Integrations;

my $host = $ENV{INTEGRATION_TEST_DB_HOST};
plan skip_all => 'INTEGRATION_TEST_DB_HOST is required' unless $host;
my $dbh = DBI->connect("DBI:mysql:database=integration_test;host=$host", 'root', 'test-only-password', {
    RaiseError => 1, PrintError => 0, AutoCommit => 1, mysql_enable_utf8mb4 => 1,
}) or die DBI->errstr;
open my $migration, '<', 'bin/migrations/3.17.0.sql' or die $!;
my $sql = do { local $/; <$migration> };
close $migration;
$dbh->do($_) for grep { /\S/ } split /;/, $sql;

{
    package Test::IntegrationReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
    sub is_success { !$_[0]->{error} }
}
{
    package Test::IntegrationTemplate;
    sub parse {
        my ( $self, %args ) = @_;
        my $value = $args{data};
        $value =~ s/\{\{\s*config.cli.url\s*\}\}/https:\/\/example.test/g;
        return $value;
    }
}
my $report = bless {}, 'Test::IntegrationReport';
my $service = bless {}, 'Core::Integrations';
my $switched;
my $form = { fields => [
    { name => 'url', label => 'Адрес', type => 'text' },
    { name => 'enabled', label => 'Включено', type => 'checkbox', default => JSON::true },
    { name => 'missing', label => 'По умолчанию', type => 'text', default => 'default' },
    { name => 'empty_checkbox', label => 'Флажок', type => 'checkbox' },
    { name => 'empty_list', label => 'Список', type => 'multiselect', options => [] },
    { name => 'empty_text', label => 'Пустое поле', type => 'text' },
] };
my $remote = { fields => [{ name => 'url', label => 'Новый адрес', type => 'text' }] };
{
    no warnings qw(redefine once);
    local *Core::Integrations::dbh = sub { $dbh };
    local *Core::Integrations::report = sub { $report };
    local *Core::Integrations::switch_user = sub { $switched = $_[0] };
    local *Core::Integrations::get_service = sub {
        die "Unexpected service $_[0]" unless $_[0] eq 'template';
        return bless {}, 'Test::IntegrationTemplate';
    };
    local *Core::Integrations::_download_form = sub { return $remote };

    my $imported = $service->import_form(source_url => 'https://example.test/import.json');
    like($imported->{name}, qr/\Anew-[A-Za-z0-9_-]{8}\z/, 'import without metadata gets a generated name');
    is_deeply($imported->{form}, $remote, 'stores the imported form');
    is($imported->{source_url}, 'https://example.test/import.json', 'stores the import URL');
    ok($imported->{downloaded_at} && $imported->{access_key}, 'records download time and creates an access key');
    ok(!defined $service->check_update(name => $imported->{name}), 'does not claim an update status without a remote version');
    like($report->{error}, qr/meta\.version/, 'explains why the unversioned form cannot be checked');
    %$report = ();
    ok($service->remove(name => $imported->{name})->{success}, 'deletes imported integration');
    {
        my $random = \&Core::Integrations::random_base64url;
        my @suffixes = qw(taken001 fresh001);
        local *Core::Integrations::random_base64url = sub { $_[0] == 6 ? shift @suffixes : $random->(@_) };
        local $dbh->{RaiseError} = 0;
        my $existing = $service->create(name => 'new-taken001');
        my $generated = $service->create;
        is($generated->{name}, 'new-fresh001', 'retries a collision without changing the generated name format');
        is($service->get_item(name => $existing->{name})->{access_key}, $existing->{access_key}, 'keeps the existing integration');
        $service->remove(name => $_->{name}) for $existing, $generated;
    }
    {
        local *Core::Integrations::_download_form = sub {
            $report->status(502);
            $report->add_error('Download failed');
            return undef;
        };
        my ($before) = $dbh->selectrow_array('SELECT COUNT(*) FROM integrations');
        ok(!defined $service->import_form(source_url => 'https://example.test/failure.json'), 'reports import failures');
        my ($after) = $dbh->selectrow_array('SELECT COUNT(*) FROM integrations');
        is($after, $before, 'failed import does not create an integration');
        %$report = ();
    }

    my $name = 'Интеграция';
    my $created = $service->create(name => $name);
    is($created->{name}, $name, 'creates an integration with a Unicode name');
    like($created->{access_key}, qr/\A[A-Za-z0-9_-]{40,}\z/, 'returns a generated access key');
    my $key = $created->{access_key};
    my ($stored) = $dbh->selectrow_array('SELECT access_key FROM integrations WHERE name = ?', undef, $name);
    is($stored, $key, 'stores the access key in plaintext');
    is($service->get_item(name => $name)->{access_key}, $key, 'returns the stored key when reopening the integration');
    my $other = $service->create(name => 'Другая интеграция');
    isnt($other->{access_key}, $key, 'each integration gets its own key');
    ok($service->remove(name => $other->{name})->{success}, 'deletes the other integration');

    my $updated = $service->update(name => $name, form => $form,
        data => { url => '{{ config.cli.url }}', stale => 'not returned' }, source_url => 'https://example.test/form.json');
    is($updated->{name}, $name, 'saving by name without a rename preserves the name');
    is($updated->{access_key}, $key, 'saving the form preserves the key');
    is_deeply($updated->{form}, $form, 'saves form separately');
    ok(!defined $updated->{downloaded_at}, 'a new URL has no download time');
    $remote->{meta} = { version => '1.0.0' };
    ok($service->check_update(name => $name)->{available}, 'unimported form is reported as available');
    $updated = $service->download(name => $name);
    is($updated->{form}->{meta}->{version}, '1.0.0', 'stores the downloaded version with the form');
    is($updated->{access_key}, $key, 'downloading a form preserves the key');
    ok($updated->{downloaded_at}, 'stores download time');
    is_deeply($updated->{data}, { url => '{{ config.cli.url }}', stale => 'not returned' }, 'download preserves values');
    $remote->{fields}->[0]->{label} = 'Другой адрес';
    ok(!$service->check_update(name => $name)->{available}, 'changed content with the same version is not an update');
    $remote->{meta}->{version} = '1.1.0';
    ok($service->check_update(name => $name)->{available}, 'a different version is reported as an update');
    is_deeply($service->get_item(name => $name)->{form}, $updated->{form}, 'checking leaves the installed form unchanged');
    $updated = $service->download(name => $name);
    is($updated->{form}->{meta}->{version}, '1.1.0', 'downloading installs the new version');
    ok(!$service->check_update(name => $name)->{available}, 'the installed version is now current');
    $updated = $service->update(name => $name, form => $updated->{form}, data => $updated->{data},
        source_url => 'https://example.test/other-form.json');
    ok($service->check_update(name => $name)->{available}, 'a different source needs a download even at the same version');

    $service->update(name => $name, form => $form,
        data => { url => '{{ config.cli.url }}', stale => 'not returned' }, source_url => 'https://example.test/form.json');
    local $ENV{HTTP_AUTHORIZATION} = 'Bearer invalid';
    my $encoded = uri_escape_utf8($name);
    ok(!defined $service->config(name => $encoded), 'rejects incorrect access key');
    is($report->{status}, 401, 'returns unauthorized');
    %$report = ();
    $ENV{HTTP_AUTHORIZATION} = "Bearer $key";
    is_deeply($service->config(name => $encoded), {
        url => 'https://example.test', enabled => JSON::true, missing => 'default',
        empty_checkbox => JSON::false, empty_list => [], empty_text => '',
    }, 'returns rendered form values and defaults, without obsolete data');
    is($switched, 1, 'renders using administrator context only after authentication');
    ok($service->remove(name => $name)->{success}, 'deletes integration');
}

$dbh->disconnect;
done_testing;
