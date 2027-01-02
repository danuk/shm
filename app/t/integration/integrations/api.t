use v5.14;
use strict;
use warnings;
use utf8;

use DBI;
use HTTP::Daemon;
use HTTP::Response;
use IPC::Open3;
use JSON ();
use POSIX ();
use Symbol qw(gensym);
use Test::More;
use URI::Escape qw(uri_escape_utf8);

plan skip_all => 'INTEGRATION_TEST_API is required' unless $ENV{INTEGRATION_TEST_API};
my $json = JSON->new->utf8;

sub request {
    my ( $method, $path, $data, $token, $login, $password ) = @_;
    my $body = defined $data ? $json->encode($data) : '';
    my ( $path_info, $query ) = split /\?/, $path, 2;
    local %ENV = (%ENV,
        REQUEST_METHOD => $method, PATH_INFO => $path_info, QUERY_STRING => ($query // ''), SCRIPT_NAME => '/shm/v1.cgi',
        REMOTE_ADDR => '127.0.0.1', CONTENT_TYPE => 'application/json',
        CONTENT_LENGTH => length($body), HTTP_LOGIN => ($login // 'admin'), HTTP_PASSWORD => ($password // 'admin'),
        HTTP_AUTHORIZATION => $token ? "Bearer $token" : '',
    );
    my $stderr = gensym;
    my $pid = open3(my $in, my $out, $stderr, 'perl', 'public_html/shm/v1.cgi');
    binmode $in;
    print {$in} $body;
    close $in;
    local $/;
    my $output = <$out> // '';
    my $errors = <$stderr> // '';
    waitpid($pid, 0);
    die "CGI failed: $errors" if $?;
    my ( $headers, $content ) = split /\r?\n\r?\n/, $output, 2;
    die "Invalid CGI output: $output\n$errors" unless defined $content;
    my $result = eval { $json->decode($content) };
    die "Invalid API JSON: $content\n$errors" if $@;
    my ($status) = $headers =~ /^Status:\s*(\d+)/mi;
    return ($status // 200, $result, $headers);
}

my $name = 'API test';
my $encoded = uri_escape_utf8($name);
my $path = "/integration/config/$encoded";
my $admin_config_path = '/admin/integrations/config';
my ( $status, $created, $headers ) = request('PUT', $admin_config_path, { name => $name });
is($status, 200, 'admin creates an integration');
like($headers, qr/^Cache-Control:\s*no-store\s*$/mi, 'creation response is not cacheable');
my $item = $created->{data}->[0];
is($item->{name}, $name, 'creation returns the name as the unique key');
ok(!exists $item->{id}, 'creation does not return a numeric ID');
ok($item->{access_key}, 'creation returns an access key');
my $key = $item->{access_key};
( $status ) = request('PUT', $admin_config_path, { name => $name });
is($status, 409, 'an explicit name cannot be reused');
( $status ) = request('PUT', $admin_config_path, { name => "$name " });
is($status, 400, 'names with trailing whitespace are rejected rather than aliased');
my ( $first_default, $second_default );
( $status, $first_default ) = request('PUT', $admin_config_path, {});
is($status, 200, 'admin creates an integration without entering a name');
like($first_default->{data}->[0]->{name}, qr/\Anew-[A-Za-z0-9_-]{8}\z/, 'generated name has the new- prefix and eight URL-safe characters');
( $status, $second_default ) = request('PUT', $admin_config_path, {});
is($status, 200, 'admin can create another integration without entering a name');
like($second_default->{data}->[0]->{name}, qr/\Anew-[A-Za-z0-9_-]{8}\z/, 'subsequent generated names use the same format');
isnt($second_default->{data}->[0]->{name}, $first_default->{data}->[0]->{name}, 'suggested names are unique');
my $form = { fields => [
    { name => 'url', label => 'URL', type => 'text' },
    { name => 'count', label => 'Count', type => 'number' },
    { name => 'number_string', label => 'Number string', type => 'text' },
    { name => 'enabled', label => 'Enabled', type => 'checkbox' },
] };
my $secret = 'integration-test-secret-value';
( $status ) = request('POST', $admin_config_path, {
    name => $name, form => $form,
    data => { url => "{{ config.cli.url }}?secret=$secret", count => 42, number_string => '42', enabled => JSON::false }, source_url => '',
});
is($status, 200, 'admin saves schema and values');
my $detail;
( $status, $detail, $headers ) = request('GET', "$admin_config_path/item?name=$encoded");
is($status, 200, 'administrator reads saved integration');
like($headers, qr/^Cache-Control:\s*no-store\s*$/mi, 'integration detail is not cacheable');
is($detail->{data}->[0]->{data}->{url}, "{{ config.cli.url }}?secret=$secret", 'administrator receives stored expression');
is($detail->{data}->[0]->{access_key}, $key, 'administrator receives the original stored key');
( $status ) = request('GET', "$admin_config_path/item?name=$encoded", undef, undef, '', '');
is($status, 401, 'unauthenticated requests cannot read the stored key');
( $status, $detail ) = request('GET', $admin_config_path);
ok(grep($_->{name} eq $name, @{ $detail->{data} }), 'integration appears in list by name');
ok(!grep(exists $_->{id}, @{ $detail->{data} }), 'list does not expose numeric IDs');
ok(!grep(exists $_->{access_key}, @{ $detail->{data} }), 'list does not expose access keys');
( $status ) = request('GET', '/admin/integrations');
is($status, 404, 'previous administrative route is no longer served');
( $status ) = request('GET', $path, undef, 'wrong-key');
is($status, 401, 'external API rejects a wrong key');
my $result;
( $status, $result, $headers ) = request('GET', $path, undef, $key);
is($status, 200, 'external API accepts the integration key');
like($headers, qr/^Cache-Control:\s*no-store\s*$/mi, 'configuration response is not cacheable');
is($result->{url}, "https://bill.domain.ru?secret=$secret", 'external API returns rendered JSON object');
is(JSON->new->allow_nonref->encode($result->{count}), '42', 'non-template number retains JSON number type');
is(JSON->new->allow_nonref->encode($result->{number_string}), '"42"', 'numeric text retains JSON string type');
is(JSON->new->allow_nonref->encode($result->{enabled}), 'false', 'checkbox retains JSON boolean type');
( $status ) = request('GET', $path);
is($status, 401, 'external API requires a key even for an administrator');
( $status ) = request('GET', "$path/extra", undef, $key);
is($status, 404, 'external API rejects multiple path segments');
( $status ) = request('GET', "$path%2Fextra", undef, $key);
is($status, 404, 'external API rejects encoded path separators');
( $status ) = request('GET', '/integration/config/api%20test', undef, $key);
is($status, 404, 'public lookup distinguishes case');
( $status ) = request('GET', '/integration/3/config', undef, $key);
is($status, 404, 'old numeric route is not supported');

my $new_key = 'test_new_key_' . ('x' x 43);
my $save = {
    name => $name, form => $form,
    data => { url => "{{ config.cli.url }}?secret=$secret", count => 42, number_string => '42', enabled => JSON::false },
    source_url => '',
};
( $status ) = request('POST', $admin_config_path, { %$save, access_key => 'short' });
is($status, 400, 'rejects a short key');
( $status ) = request('POST', $admin_config_path, { %$save, access_key => ('x' x 43) . '!' });
is($status, 400, 'rejects a key with invalid characters');
( $status ) = request('GET', $path, undef, $key);
is($status, 200, 'invalid replacements do not change the active key');
( $status, $detail, $headers ) = request('POST', $admin_config_path, { %$save, access_key => $new_key });
is($status, 200, 'saves a replacement key with the configuration');
like($headers, qr/^Cache-Control:\s*no-store\s*$/mi, 'key update response is not cacheable');
is($detail->{data}->[0]->{access_key}, $new_key, 'returns the saved replacement key');
( $status ) = request('GET', $path, undef, $key);
is($status, 401, 'previous key stops working after saving');
( $status ) = request('GET', $path, undef, $new_key);
is($status, 200, 'replacement key grants access after saving');
( $status, $detail ) = request('POST', $admin_config_path, $save);
is($status, 200, 'configuration can be saved without a replacement key');
is($detail->{data}->[0]->{access_key}, $new_key, 'saving without a key preserves the current key');
( $status ) = request('POST', $admin_config_path, { %$save, new_name => $first_default->{data}->[0]->{name} });
is($status, 409, 'rename refuses to overwrite an existing integration');
my $renamed = 'Кабинет %2F + 🚀';
( $status, $detail ) = request('POST', $admin_config_path, { %$save, new_name => $renamed });
is($status, 200, 'admin renames integration by current name');
is($detail->{data}->[0]->{access_key}, $new_key, 'renaming preserves the access key');
( $status ) = request('GET', $path, undef, $new_key);
is($status, 404, 'old public URL stops working after rename');
$encoded = uri_escape_utf8($renamed);
( $status, $result ) = request('GET', "/integration/config/$encoded", undef, $new_key);
is($status, 200, 'public URL decodes the name exactly once and preserves Unicode and plus signs');
is($result->{count}, 42, 'renamed integration keeps its values');
( $status, $detail ) = request('GET', "$admin_config_path/item?name=$encoded");
is($status, 200, 'admin query accepts the encoded name');
is($detail->{data}->[0]->{name}, $renamed, 'admin query returns the exact renamed name');

my $dbh = DBI->connect("DBI:mysql:database=integration_test;host=$ENV{DB_HOST}", 'root', 'test-only-password', {
    RaiseError => 1, PrintError => 0, AutoCommit => 1,
});
my ($before_import) = $dbh->selectrow_array('SELECT COUNT(*) FROM integrations');
( $status ) = request('POST', "$admin_config_path/import", { source_url => 'file:///invalid' });
is($status, 400, 'import rejects non-HTTP URLs');
my ($after_import) = $dbh->selectrow_array('SELECT COUNT(*) FROM integrations');
is($after_import, $before_import, 'failed import does not create an integration');

my $server = HTTP::Daemon->new(LocalAddr => '127.0.0.1', LocalPort => 0, ReuseAddr => 1)
    or die "Cannot start local HTTP server: $!";
my $import_url = $server->url . 'form.json?token=import-test-private';
my $import_form = {
    meta => { name => 'Клиентский кабинет', version => '1.0.0', description => 'Настройки кабинета' },
    fields => [{ name => 'enabled', label => 'Enabled', type => 'checkbox', default => JSON::true }],
};
my $download_form = { %$import_form, meta => { %{ $import_form->{meta} }, version => '1.1.0' } };
my $server_pid = fork();
die "Cannot fork: $!" unless defined $server_pid;
if (!$server_pid) {
    $SIG{ALRM} = sub { POSIX::_exit(1) };
    alarm 20;
    for my $form ($import_form, { %$import_form, fields => [] }, $download_form) {
        my $connection = $server->accept or POSIX::_exit(1);
        $connection->get_request or POSIX::_exit(1);
        $connection->send_response(HTTP::Response->new(200, 'OK', ['Content-Type' => 'application/json'], $json->encode($form)));
        $connection->close;
    }
    POSIX::_exit(0);
}
my $imported;
( $status, $imported, $headers ) = request('POST', "$admin_config_path/import", { source_url => $import_url });
is($status, 200, 'administrator imports a form');
like($headers, qr/^Cache-Control:\s*no-store\s*$/mi, 'import response is not cacheable');
my $import_item = $imported->{data}->[0];
is($import_item->{name}, $import_form->{meta}->{name}, 'import initializes the integration name from form metadata');
is_deeply($import_item->{form}, $import_form, 'import response contains downloaded form');
is($import_item->{source_url}, $import_url, 'import preserves the source URL');
ok(!exists $import_item->{source_checksum}, 'import response no longer exposes a checksum');
ok($import_item->{downloaded_at} && $import_item->{access_key}, 'import stores download time and generates key');
my $import_name = uri_escape_utf8($import_item->{name});
( $status, $result ) = request('GET', "$admin_config_path/check-update?name=$import_name");
is($status, 200, 'admin checks the remote form version');
is_deeply($result->{data}->[0], { available => JSON::false }, 'changed response with the same version is current');
( $status, $result ) = request('POST', "$admin_config_path/download", { name => $import_item->{name} });
waitpid($server_pid, 0);
is($?, 0, 'local form source served the import, version check and download');
is($status, 200, 'admin can download the form from the saved source');
is_deeply($result->{data}->[0]->{form}, $download_form, 'download stores the new version and form');
( $status, $result ) = request('GET', "/integration/config/$import_name", undef, $import_item->{access_key});
is($status, 200, 'imported integration is accessible by its key');
ok($result->{enabled}, 'imported configuration contains form defaults');
ok(!exists $result->{meta}, 'external configuration excludes form metadata');
( $status ) = request('DELETE', "$admin_config_path?name=$import_name");
is($status, 200, 'imported integration can be deleted');

my $logs = $dbh->selectall_arrayref('SELECT args FROM logs_api WHERE url = ?', undef, $admin_config_path);
ok(!grep(defined $_->[0] && index($_->[0], $secret) >= 0, @$logs), 'API logs do not contain configuration values');
ok(!grep(defined $_->[0] && index($_->[0], $key) >= 0, @$logs), 'API logs do not contain access keys');
ok(!grep(defined $_->[0] && index($_->[0], $new_key) >= 0, @$logs), 'API logs do not contain the replacement key');
my $import_logs = $dbh->selectall_arrayref('SELECT args FROM logs_api WHERE url = ?', undef, "$admin_config_path/import");
ok(!grep(defined $_->[0] && index($_->[0], 'import-test-private') >= 0, @$import_logs), 'API logs do not contain import URLs');

my $meta = { form => { fields => [
    { name => 'expanded', type => 'text', label => 'Expanded', default => '', template => JSON::true },
    { name => 'literal', type => 'text', label => 'Literal', default => '' },
    { name => 'number', type => 'number', label => 'Number', default => 0, template => JSON::true },
] } };
$dbh->do('INSERT INTO templates (id, data, settings, meta) VALUES (?, ?, ?, ?)', undef,
    'integration-form-test', '{{ expanded }} / {{ literal }} / {{ number }}', '{}', $json->encode($meta));
my $execution;
( $status, $execution ) = request('POST', '/admin/template-execute', {
    id => 'integration-form-test',
    vars => { expanded => '{{ config.cli.url | upper }}', literal => '{{ config.cli.url }}', number => '{{ 6 * 7 }}' },
});
is($status, 200, 'template execution with form values succeeds');
is($execution->{data}->[0], 'HTTPS://BILL.DOMAIN.RU / {{ config.cli.url }} / 42',
    'enabled form value uses full template engine and ordinary value remains literal');

( $status ) = request('POST', "$admin_config_path/key", { name => $renamed });
is($status, 404, 'key rotation endpoint is removed');
( $status ) = request('DELETE', "$admin_config_path?name=$encoded");
is($status, 200, 'administrator deletes integration');
for my $response ($first_default, $second_default) {
    my $default_name = uri_escape_utf8($response->{data}->[0]->{name});
    ( $status ) = request('DELETE', "$admin_config_path?name=$default_name");
    is($status, 200, 'administrator deletes integration with a suggested name');
}

done_testing;
