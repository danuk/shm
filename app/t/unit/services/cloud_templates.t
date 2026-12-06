use v5.14;
use Test::More;
use Core::Cloud;

{
    package Test::CloudTemplateResponse;
    sub is_success { $_[0]->{code} == 200 }
    sub code { $_[0]->{code} }
    sub json_content { $_[0]->{body} }
    sub decoded_content { '' }
}
{
    package Test::CloudTemplateReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}

my $cloud = bless {}, 'Core::Cloud';
my $report = bless {}, 'Test::CloudTemplateReport';
my (@requests, @responses);
no warnings 'redefine';
local *Core::Cloud::report = sub { $report };
local *Core::Cloud::get_auth_header = sub { 'Bearer token' };
local *Core::Cloud::cloud_headers = sub { {} };
local *Core::Cloud::http = sub {
    shift;
    push @requests, { @_ };
    return shift @responses;
};

my $version = '1.2.3';
sub response {
    return bless { code => $_[0], body => $_[1] }, 'Test::CloudTemplateResponse';
}

@responses = (response(200, { ok => 1 }));
is_deeply(
    $cloud->template_save(
        path => 'dir/name', version => $version, template => 'text', settings => { x => 1 },
        meta => { version => $version, description => 'change', rating => 5, installs => 99, owner => 'other' },
    ),
    { ok => 1 }, 'returns cloud response',
);
is_deeply( $requests[-1]->{content}, {
    path => 'dir/name', version => $version, template => 'text', settings => { x => 1 },
    meta => { version => $version, description => 'change' },
}, 'does not forward cloud-owned metadata' );
like( $requests[-1]->{url}, qr{/cloud/template/save\z}, 'uses save endpoint' );
@responses = (response(200, { ok => 1 }));
ok( $cloud->template_save(path => 'dir/name', version => $version, template => '', settings => {}, meta => { version => $version }), 'allows empty template code' );
is( $requests[-1]->{content}->{template}, '', 'forwards empty template code' );

@responses = (response(404, { error => 'not found' }));
ok( !defined $cloud->template_share(path => 'dir/name', version => $version, emails => ['a@example.com']), 'share reports cloud failure' );
is( $report->{status}, 404, 'preserves share 404' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name', version => $version, emails => ['a@example.com'] }, 'forwards sharing fields' );

my $request_count = @requests;
ok( !defined $cloud->template_share(path => 'dir/name', version => $version, emails => ['invalid']), 'rejects invalid email' );
ok( !defined $cloud->template_share(path => 'dir/name', emails => []), 'rejects missing version for share' );
ok( !defined $cloud->template_import(path => 'dir/name', version => '../invalid'), 'rejects invalid import version' );
ok( !defined $cloud->template_import(path => 'dir/name', version => {}), 'rejects non-string import version' );
ok( !defined $cloud->template_save(path => 'dir/name', version => $version, template => '', settings => {}, meta => { version => '1.2.4' }), 'rejects conflicting metadata version' );
ok( !defined $cloud->template_save(path => 'dir/name', version => $version, template => '', settings => {}, meta => {}), 'rejects missing metadata version' );
ok( !defined $cloud->template_save(path => 'dir/name', template => '', settings => {}, meta => { version => $version }), 'rejects missing save version' );
is( $report->{status}, 400, 'invalid version reports a client error' );
is( scalar @requests, $request_count, 'does not forward invalid requests' );

@responses = (response(200, [{ version => $version, description => 'change' }]));
is( $cloud->template_info(path => 'dir/name')->[0]->{version}, $version, 'returns version list without SHA' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name' }, 'forwards info path' );
is( $requests[-1]->{method}, 'get', 'info uses GET' );

@responses = (response(200, { template => 'text', settings => {}, meta => {} }));
is( $cloud->template_import(path => 'dir/name', version => $version)->{template}, 'text', 'returns imported template' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name', version => $version }, 'forwards import fields' );
is( $requests[-1]->{method}, 'get', 'import uses GET' );

@responses = (response(200, { success => 1 }));
is_deeply( $cloud->template_delete(path => 'dir/name', version => $version), { success => 1 }, 'returns successful deletion' );
like( $requests[-1]->{url}, qr{/cloud/template/delete\z}, 'uses cloud deletion endpoint' );
is( $requests[-1]->{method}, 'post', 'deletion uses POST' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name', version => $version }, 'forwards path and version for deletion' );

@responses = (response(200, { data => [{ success => 1 }] }));
ok( $cloud->template_delete(path => 'dir/name', version => $version), 'accepts wrapped cloud response' );
@responses = (response(404, { error => 'not found' }));
ok( !defined $cloud->template_delete(path => 'dir/name', version => $version), 'reports version not found' );
is( $report->{status}, 404, 'preserves deletion 404' );
@responses = (response(200, { success => 0 }));
ok( !defined $cloud->template_delete(path => 'dir/name', version => $version), 'rejects unsuccessful deletion response' );
is( $report->{status}, 502, 'invalid deletion response is a gateway error' );
$request_count = @requests;
ok( !defined $cloud->template_delete(path => 'dir/name', version => '../invalid'), 'rejects invalid deletion version' );
ok( !defined $cloud->template_delete(path => '', version => $version), 'rejects empty deletion path' );
is( $report->{status}, 400, 'invalid deletion arguments report a client error' );
is( scalar @requests, $request_count, 'does not forward invalid deletion requests' );

@responses = (undef);
ok( !defined $cloud->template_info(path => 'dir/name'), 'reports transport failure' );
is( $report->{status}, 502, 'transport failure is not successful' );

done_testing();
