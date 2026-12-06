use v5.14;
use Test::More;
use Core::Cloud;
use Core::Utils qw(encode_json);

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

@responses = (response(413, { error => 'Template, settings or metadata exceed the 1 MiB file limit' }));
ok( !defined $cloud->template_save(path => 'dir/name', version => $version, template => 'text', settings => {}, meta => { version => $version }), 'reports cloud upload size rejection' );
is( $report->{status}, 413, 'preserves upload size status' );
is( $report->{error}, 'Template, settings or metadata exceed the 1 MiB file limit', 'preserves upload size error' );

@responses = (response(404, { error => 'not found' }));
ok( !defined $cloud->template_share(path => 'dir/name', meta => { description => 'Example' }, emails => ['a@example.com']), 'share reports cloud failure' );
is( $report->{status}, 404, 'preserves share 404' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name', visibility => 'selective', meta => { description => 'Example' }, emails => ['a@example.com'] }, 'forwards selective sharing fields without version' );
like( $requests[-1]->{url}, qr{/cloud/template/shared/save\z}, 'uses shared save endpoint' );
is( $requests[-1]->{method}, 'post', 'sharing uses POST' );

my $request_count = @requests;
ok( !defined $cloud->template_share(path => 'dir/name', meta => { description => 'Example' }, emails => ['invalid']), 'rejects invalid email' );
ok( !defined $cloud->template_share(path => 'dir/name', meta => { description => ' ' }, emails => ['a@example.com']), 'rejects blank description' );
ok( !defined $cloud->template_share(path => 'dir/name', meta => { description => 'Example' }, emails => []), 'rejects empty email list' );
ok( !defined $cloud->template_share(path => 'dir/name', visibility => 'unknown', meta => { description => 'Example' }, emails => []), 'rejects unknown visibility' );
ok( !defined $cloud->template_share(path => 'dir/name', visibility => 'public', meta => { description => 'Example' }, emails => ['a@example.com']), 'rejects public sharing with recipients' );
ok( !defined $cloud->template_import(path => 'dir/name', version => '../invalid'), 'rejects invalid import version' );
ok( !defined $cloud->template_import(path => 'dir/name', version => {}), 'rejects non-string import version' );
ok( !defined $cloud->template_save(path => 'dir/name', version => $version, template => '', settings => {}, meta => { version => '1.2.4' }), 'rejects conflicting metadata version' );
ok( !defined $cloud->template_save(path => 'dir/name', version => $version, template => '', settings => {}, meta => {}), 'rejects missing metadata version' );
ok( !defined $cloud->template_save(path => 'dir/name', template => '', settings => {}, meta => { version => $version }), 'rejects missing save version' );
is( $report->{status}, 400, 'invalid version reports a client error' );
is( scalar @requests, $request_count, 'does not forward invalid requests' );

@responses = (response(200, { data => [{ success => 1 }] }));
ok( $cloud->template_share(path => 'dir/name', meta => { description => 'Example' }, emails => ['a@example.com']), 'accepts confirmed share' );
@responses = (response(200, { success => 0 }));
ok( !defined $cloud->template_share(path => 'dir/name', meta => { description => 'Example' }, emails => ['a@example.com']), 'rejects unconfirmed share' );
is( $report->{status}, 502, 'unconfirmed share is a gateway error' );
@responses = (response(200, { error => 'Cannot save share; retry may be necessary' }));
ok( !defined $cloud->template_share(path => 'dir/name', meta => { description => 'Example' }, emails => ['a@example.com']), 'reports cloud error even with HTTP success' );
is( $report->{error}, 'Cannot save share; retry may be necessary', 'preserves cloud error message' );
is( $report->{status}, 502, 'cloud error with HTTP success is a gateway error' );
@responses = (response(200, { data => [{ error => 'Cannot save share' }] }));
ok( !defined $cloud->template_share(path => 'dir/name', meta => { description => 'Example' }, emails => ['a@example.com']), 'reports wrapped cloud error' );
is( $report->{error}, 'Cannot save share', 'preserves wrapped cloud error message' );

@responses = (response(200, { success => 1 }));
ok( $cloud->template_share(path => 'dir/name', visibility => 'public', meta => { description => 'Example' }, emails => []), 'allows public sharing without recipients' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name', visibility => 'public', meta => { description => 'Example' }, emails => [] }, 'forwards public visibility' );
@responses = (response(200, { success => 1 }));
ok( $cloud->template_share(path => 'dir/name', visibility => 'public', meta => { description => 'Example', category => 'Billing/Reports', tags => ['report', 'billing'] }, emails => []), 'accepts marketplace category and tags' );
is_deeply( $requests[-1]->{content}->{meta}, { description => 'Example', category => 'Billing/Reports', tags => ['report', 'billing'] }, 'forwards marketplace metadata' );
$request_count = @requests;
ok( !defined $cloud->template_share(path => 'dir/name', visibility => 'public', meta => { description => 'Example', category => 'Billing//Reports', tags => [] }, emails => []), 'rejects empty category segments' );
ok( !defined $cloud->template_share(path => 'dir/name', visibility => 'public', meta => { description => 'Example', category => '../Reports', tags => [] }, emails => []), 'rejects parent category segments' );
ok( !defined $cloud->template_share(path => 'dir/name', visibility => 'public', meta => { description => 'Example', category => '', tags => ['valid', ' '] }, emails => []), 'rejects blank tag' );
ok( !defined $cloud->template_share(path => 'dir/name', visibility => 'public', meta => { description => 'Example', tags => 'invalid' }, emails => []), 'rejects non-array tags' );
is( scalar @requests, $request_count, 'does not forward invalid marketplace metadata' );

@responses = (response(200, { templates => [] }));
is_deeply( $cloud->template_share_list, { templates => [] }, 'returns shared templates' );
like( $requests[-1]->{url}, qr{/cloud/template/shared/list\z}, 'uses shared list endpoint' );
is( $requests[-1]->{method}, 'get', 'shared list uses GET' );
@responses = (response(200, { viewer_id => 1, templates => [] }));
is_deeply( $cloud->template_public_list, { viewer_id => 1, templates => [] }, 'returns marketplace list' );
like( $requests[-1]->{url}, qr{/cloud/template/public/list\z}, 'uses public list endpoint' );
is( $requests[-1]->{method}, 'get', 'public list uses GET' );

@responses = (response(200, { login => '' }));
is_deeply( $cloud->template_identity, { login => '' }, 'reports absent template login' );
like( $requests[-1]->{url}, qr{/cloud/template/identity/get\z}, 'uses identity get endpoint' );
@responses = (response(200, { data => [{ login => 'alice_123' }] }));
ok( $cloud->template_identity(login => 'Alice_123'), 'accepts created login' );
is_deeply( $requests[-1]->{content}, { login => 'alice_123' }, 'forwards normalized login' );
like( $requests[-1]->{url}, qr{/cloud/template/identity/set\z}, 'uses identity set endpoint' );
my $max_login = 'a' x 16;
@responses = (response(200, { login => $max_login }));
ok( $cloud->template_identity(login => $max_login), 'accepts a 16-character login' );
$request_count = @requests;
ok( !defined $cloud->template_identity(login => '../bad'), 'rejects invalid login' );
ok( !defined $cloud->template_identity(login => 'a' x 17), 'rejects a 17-character login' );
is( scalar @requests, $request_count, 'does not forward invalid login' );
@responses = (response(200, { login => 'a' x 32 }));
ok( $cloud->template_identity, 'reads an existing 32-character login' );
@responses = (response(200, { error => 'Reserved template login' }));
ok( !defined $cloud->template_identity(login => 'admin'), 'reports cloud identity error even with HTTP success' );
is( $report->{error}, 'Reserved template login', 'preserves identity error' );
@responses = (response(200, { login => 'someone_else' }));
ok( !defined $cloud->template_identity(login => 'alice'), 'rejects mismatched login confirmation' );

@responses = (response(200, { data => [{ rating => 4.5, rating_count => 2, my_rating => 5 }] }));
my $vote_response = $cloud->template_public_vote(path => 'dir/name', owner_id => 42, rating => 5);
ok( $vote_response, 'accepts rating response' );
my $vote_json = encode_json($vote_response);
like( $vote_json, qr/"rating":4\.5(?:,|\})/, 'serializes average rating as a number' );
like( $vote_json, qr/"rating_count":2(?:,|\})/, 'serializes rating count as a number' );
like( $vote_json, qr/"my_rating":5(?:,|\})/, 'serializes voter rating as a number' );
@responses = (response(200, { rating => '4', rating_count => '1', my_rating => '4' }));
$vote_response = $cloud->template_public_vote(path => 'dir/name', owner_id => 42, rating => 4);
is( encode_json($vote_response), '{"my_rating":4,"rating":4,"rating_count":1}', 'normalizes valid numeric strings in unwrapped vote response' );
like( $requests[-1]->{url}, qr{/cloud/template/public/vote\z}, 'uses public vote endpoint' );
is( $requests[-1]->{method}, 'post', 'voting uses POST' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name', owner_id => 42, rating => 4 }, 'forwards vote without voter identity' );
$request_count = @requests;
for my $invalid (0, 6, 1.5, '', {}) {
    ok( !defined $cloud->template_public_vote(path => 'dir/name', owner_id => 42, rating => $invalid), 'rejects invalid rating' );
}
ok( !defined $cloud->template_public_vote(path => '../other', owner_id => 42, rating => 5), 'rejects invalid vote path' );
ok( !defined $cloud->template_public_vote(path => 'dir/name', owner_id => 0, rating => 5), 'rejects invalid vote owner' );
is( scalar @requests, $request_count, 'does not forward invalid votes' );
@responses = (response(200, { error => 'Cannot save rating' }));
ok( !defined $cloud->template_public_vote(path => 'dir/name', owner_id => 42, rating => 5), 'rejects cloud rating error with HTTP success' );
is( $report->{error}, 'Cannot save rating', 'preserves rating error' );
@responses = (response(200, { rating => 4, rating_count => 1, my_rating => 4 }));
ok( !defined $cloud->template_public_vote(path => 'dir/name', owner_id => 42, rating => 5), 'rejects mismatched vote response' );
is( $report->{status}, 502, 'invalid vote response is a gateway error' );

@responses = (response(200, { data => [{ success => 1 }] }));
ok( $cloud->template_public_unpublish(path => 'dir/name'), 'accepts confirmed unpublication' );
like( $requests[-1]->{url}, qr{/cloud/template/public/unpublish\z}, 'uses public unpublish endpoint' );
is( $requests[-1]->{method}, 'post', 'unpublication uses POST' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name' }, 'forwards only the template path' );
@responses = (response(200, { error => 'Cannot unpublish template' }));
ok( !defined $cloud->template_public_unpublish(path => 'dir/name'), 'rejects cloud error returned with HTTP success' );
is( $report->{error}, 'Cannot unpublish template', 'preserves unpublish error' );
@responses = (response(200, { success => 0 }));
ok( !defined $cloud->template_public_unpublish(path => 'dir/name'), 'rejects unconfirmed unpublication' );
$request_count = @requests;
ok( !defined $cloud->template_public_unpublish(path => '../other'), 'rejects invalid unpublication path' );
is( scalar @requests, $request_count, 'does not forward invalid unpublication path' );

@responses = (response(200, [{ version => $version, description => 'change' }]));
is( $cloud->template_info(path => 'dir/name')->[0]->{version}, $version, 'returns version list without SHA' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name' }, 'forwards info path' );
is( $requests[-1]->{method}, 'get', 'info uses GET' );

@responses = (response(200, { template => 'text', settings => {}, meta => {} }));
is( $cloud->template_import(path => 'dir/name', version => $version)->{template}, 'text', 'returns imported template' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name', version => $version }, 'forwards import fields' );
is( $requests[-1]->{method}, 'get', 'import uses GET' );
@responses = (response(200, { template => 'text', settings => {}, meta => {} }));
ok( $cloud->template_import(path => 'dir/name', version => $version, owner_id => 42), 'imports shared version' );
is( $requests[-1]->{content}->{owner_id}, 42, 'forwards shared owner' );
$request_count = @requests;
ok( !defined $cloud->template_info(path => 'dir/name', owner_id => '../1'), 'rejects invalid owner' );
is( scalar @requests, $request_count, 'does not forward invalid owner' );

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

@responses = (response(200, { subscribed => undef, downloads => 0 }));
ok( $cloud->template_tracking(path => 'dir/name', owner_id => 42), 'reads tracking state' );
like( $requests[-1]->{url}, qr{/cloud/template/tracking\z}, 'uses tracking endpoint' );
is( $requests[-1]->{method}, 'get', 'reads tracking with GET' );
@responses = (response(200, { subscribed => 0, downloads => 3 }));
my $tracking = $cloud->template_tracking(path => 'dir/name', owner_id => 42, mode => 'subscribe', enabled => 0);
ok( $tracking, 'accepts disabled subscription' );
my $tracking_json = encode_json({ data => [$tracking] });
like( $tracking_json, qr/"subscribed"\s*:\s*0(?:\s*[,}])/, 'serializes subscription as a JSON number' );
like( $tracking_json, qr/"downloads"\s*:\s*3(?:\s*[,}])/, 'serializes download count as a JSON number' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name', owner_id => 42, mode => 'subscribe', enabled => 0 }, 'forwards subscription without actor id' );
@responses = (response(200, { data => [{ subscribed => 1, downloads => 4 }] }));
$tracking = $cloud->template_tracking(path => 'dir/name', owner_id => 42, mode => 'download');
$tracking_json = encode_json({ data => [$tracking] });
like( $tracking_json, qr/"subscribed"\s*:\s*1(?:\s*[,}])/, 'serializes wrapped subscription as a JSON number' );
like( $tracking_json, qr/"downloads"\s*:\s*4(?:\s*[,}])/, 'serializes wrapped download count as a JSON number' );
@responses = (response(200, { subscribed => 1, downloads => 3 }));
ok( !defined $cloud->template_tracking(path => 'dir/name', owner_id => 42, mode => 'subscribe', enabled => 0), 'rejects mismatched subscription confirmation' );
$request_count = @requests;
ok( !defined $cloud->template_tracking(path => '../other', owner_id => 42, mode => 'download'), 'rejects invalid tracking path' );
is( scalar @requests, $request_count, 'does not forward invalid tracking request' );
@responses = (response(200, { subscribed => 0, downloads => undef }));
ok( $cloud->template_tracking(path => 'dir/name', owner_id => 42, mode => 'subscribe', enabled => 0), 'allows unsubscribe without exposing stats after access revocation' );
@responses = (response(200, { subscribed => undef, downloads => 0 }));
ok( !defined $cloud->template_tracking(path => 'dir/name', owner_id => 42, mode => 'initialize', enabled => 1), 'rejects unconfirmed initialization' );
@responses = (response(200, { subscribed => 1, downloads => 0 }));
ok( !defined $cloud->template_tracking(path => 'dir/name', owner_id => 42, mode => 'download'), 'rejects unconfirmed download' );

@responses = (response(200, { templates => [] }));
ok( $cloud->template_own_list, 'loads own shared template status' );
like( $requests[-1]->{url}, qr{/cloud/template/own-list\z}, 'uses own list endpoint' );
@responses = (response(200, { success => 1 }));
ok( $cloud->template_delete_all(path => 'dir/name', confirmed => 1), 'accepts cloud deletion confirmation' );
is_deeply( $requests[-1]->{content}, { path => 'dir/name', confirmed => 1 }, 'forwards deletion confirmation' );
@responses = (response(200, { error => 'Cannot delete cloud template; retry may be necessary' }));
ok( !defined $cloud->template_delete_all(path => 'dir/name', confirmed => 1), 'rejects cloud deletion error with HTTP success' );
is( $report->{error}, 'Cannot delete cloud template; retry may be necessary', 'preserves deletion error' );
$request_count = @requests;
ok( !defined $cloud->template_delete_all(path => '../other', confirmed => 1), 'rejects invalid deletion path' );
is( scalar @requests, $request_count, 'does not forward invalid deletion' );

done_testing();
