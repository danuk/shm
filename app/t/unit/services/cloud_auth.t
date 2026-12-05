use v5.14;
use Test::More;
use Core::Cloud;
use Core::Transport::Http;
use HTTP::Response;

{
    package Test::CloudAuthConfig;
    sub get_data { $_[0]->{data} }
    sub set_value {
        my ($self, $values) = @_;
        @{$self->{data}->{cloud}}{keys %{$values->{cloud}}} = values %{$values->{cloud}};
    }
}
{
    package Test::CloudAuthJobs;
    sub startup { $_[0]->{started}++ }
}
{
    package Test::CloudAuthReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}

my $cloud = bless {}, 'Core::Cloud';
my $config = bless { data => { cloud => {} } }, 'Test::CloudAuthConfig';
my $jobs = bless {}, 'Test::CloudAuthJobs';
my $report = bless {}, 'Test::CloudAuthReport';
my ($request, $response);

no warnings 'redefine';
local *Core::Cloud::config = sub { $config };
local *Core::Cloud::srv = sub { $jobs };
local *Core::Cloud::report = sub { $report };
local *Core::Cloud::cloud_headers = sub { {} };
local *Core::Cloud::http = sub { shift; $request = { @_ }; return $response };

subtest 'bearer token is preferred and used for Cloud requests' => sub {
    $config->{data}->{cloud}->{auth} = 'legacy';
    $cloud->save_auth_token( token => 'test-token' );
    is( $cloud->get_auth_header, 'Bearer test-token', 'uses decoded bearer token' );
    ok( !defined $config->{data}->{cloud}->{auth}, 'clears legacy credentials' );
    $response = HTTP::Response->new(200, 'OK', ['Content-Type' => 'application/json'], '{}');
    $cloud->cloud_request( url => '/cloud/info', method => 'get' );
    is( $request->{headers}->{Authorization}, 'Bearer test-token', 'sends bearer token' );
};

subtest 'basic authentication fallback replaces any old token' => sub {
    $cloud->save_auth_basic( login => 'user', password => 'password' );
    like( $cloud->get_auth_header, qr/^Basic /, 'uses basic credentials' );
    ok( !defined $config->{data}->{cloud}->{token}, 'clears old bearer token' );
    ok( $jobs->{started} >= 2, 'starts Cloud jobs after saving credentials' );
};

subtest 'unavailable Cloud is reported' => sub {
    $response = undef;
    for my $method (qw(auth reg reset_user_ip)) {
        ok( !defined $cloud->$method( login => 'user', password => 'password' ), "$method fails" );
        is( $report->{status}, 502, "$method reports an unavailable service" );
    }
};

subtest 'Cloud authorization failures reach the UI without invalidating the local session' => sub {
    $response = HTTP::Response->new(401, 'Unauthorized', ['Content-Type' => 'application/json'], '{"error":"restricted"}');
    ok( !defined $cloud->get_user, 'user lookup fails' );
    is( $report->{status}, 400, 'maps upstream 401 to 400' );
    is( $report->{error}, 'IP prohibited', 'preserves the IP reset signal' );
    local $ENV{REQUEST_METHOD} = 'GET';
    ok( !defined $cloud->proxy( uri => 'test' ), 'proxy request fails' );
    is( $report->{status}, 400, 'proxy also maps upstream 401 to 400' );
};

subtest 'JSON is decoded even with a wrong content type' => sub {
    my $json = HTTP::Response->new(200, 'OK', ['Content-Type' => 'text/plain'], '{"token":"abc"}');
    is_deeply( $json->json_content, { token => 'abc' }, 'decodes JSON object' );
    my $text = HTTP::Response->new(200, 'OK', ['Content-Type' => 'text/plain'], 'plain text');
    ok( !defined $text->json_content, 'does not try to decode plain text' );
};

done_testing();
