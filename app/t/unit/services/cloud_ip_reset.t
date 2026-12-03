use v5.14;
use Test::More;
use Core::Cloud;

{
    package Test::CloudIpResetResponse;
    sub is_success { $_[0]->{code} == 200 }
    sub code { $_[0]->{code} }
    sub json_content { $_[0]->{answer} }
    sub decoded_content { $_[0]->{body} // '' }
}
{
    package Test::CloudIpResetReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}

my $cloud = bless {}, 'Core::Cloud';
my $report = bless {}, 'Test::CloudIpResetReport';
my ($response, $request, $saved_token);
no warnings 'redefine';
local *Core::Cloud::report = sub { $report };
local *Core::Cloud::http = sub {
    shift;
    $request = { @_ };
    return $response;
};
local *Core::Cloud::cloud_request = sub { die 'IP reset must not require saved cloud authentication' };
local *Core::Cloud::save_auth_token = sub { shift; $saved_token = { @_ } };

subtest 'reset uses supplied credentials before cloud authentication' => sub {
    $response = bless { code => 200, answer => { token => 'new-token' } }, 'Test::CloudIpResetResponse';
    is_deeply( $cloud->reset_user_ip( login => 'user', password => 'password' ),
        { successful => 1 }, 'returns success' );
    is_deeply( $request, {
        url => Core::Cloud::CLOUD_URL() . '/cloud/user/reset',
        method => 'post',
        content => { login => 'user', password => 'password' },
    }, 'sends credentials to the public reset endpoint' );
    is_deeply( $saved_token, { token => 'new-token' }, 'saves the returned token' );
};

subtest 'upstream and transport failures are reported' => sub {
    $saved_token = undef;
    $response = bless { code => 401, answer => { error => 'Invalid credentials' } }, 'Test::CloudIpResetResponse';
    ok( !defined $cloud->reset_user_ip( login => 'user', password => 'wrong' ), 'rejects upstream failure' );
    is( $report->{status}, 400, 'maps upstream 401 to a client error' );
    is( $report->{error}, 'Invalid credentials', 'preserves upstream error' );
    ok( !defined $saved_token, 'does not save a token on failure' );

    $response = undef;
    ok( !defined $cloud->reset_user_ip( login => 'user', password => 'password' ), 'rejects transport failure' );
    is( $report->{status}, 502, 'reports unavailable cloud' );
    is( $report->{error}, 'Cloud service unavailable', 'provides an error message' );
};

done_testing();
