use v5.14;
use Test::More;
use Core::Cloud;

{
    package Test::CloudResetResponse;
    sub is_success { $_[0]->{code} == 200 }
    sub code { $_[0]->{code} }
    sub json_content { $_[0]->{answer} }
    sub decoded_content { 'Upstream failure' }
}
{
    package Test::CloudResetReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}

my $cloud = bless {}, 'Core::Cloud';
my $report = bless {}, 'Test::CloudResetReport';
my ($response, @requests);
no warnings 'redefine';
local *Core::Cloud::report = sub { $report };
local *Core::Cloud::http = sub {
    shift;
    push @requests, { @_ };
    return $response;
};
local *Core::Cloud::cloud_request = sub { die 'Recovery must not require cloud authentication' };
local *Core::Cloud::save_auth_basic = sub { die 'Recovery must not log in' };
local *Core::Cloud::save_auth_token = sub { die 'Recovery must not log in' };

sub response {
    $response = bless { answer => $_[0], code => $_[1] // 200 }, 'Test::CloudResetResponse';
    %$report = ();
}

subtest 'request and confirmation use public endpoints without saved credentials' => sub {
    response({ data => [{ msg => 'Password reset code requested' }] });
    is( $cloud->passwd_reset_code_request( email => 'person@example.com' )->{msg},
        'Password reset code requested', 'normalizes wrapped response' );
    response({ msg => 'Password reset successful' });
    is( $cloud->passwd_reset_code_verify(
        email => 'person@example.com', code => '012345', password => 'NewPassword1!', user_id => 999,
    )->{msg}, 'Password reset successful', 'confirms password reset' );
    is_deeply( \@requests, [
        {
            url => Core::Cloud::CLOUD_URL() . '/shm/v1/user/passwd/reset/code',
            method => 'post',
            content => { email => 'person@example.com' },
        },
        {
            url => Core::Cloud::CLOUD_URL() . '/shm/v1/user/passwd/reset/code/verify',
            method => 'post',
            content => { email => 'person@example.com', code => '012345', password => 'NewPassword1!' },
        },
    ], 'forwards only required fields and preserves leading zeroes' );
};

subtest 'failures never look like successful recovery' => sub {
    for my $status (400, 429, 503) {
        response({ error => 'Recovery failed' }, $status);
        ok( !defined $cloud->passwd_reset_code_request( email => 'person@example.com' ), 'propagates HTTP failure' );
        is( $report->{status}, $status, 'preserves HTTP status' );
        is( $report->{error}, 'Recovery failed', 'preserves upstream error' );
    }
    response({ msg => 'Invalid or expired password reset code' });
    ok( !defined $cloud->passwd_reset_code_verify( email => 'person@example.com', code => '000000', password => 'Password1!' ),
        'rejects application error in a successful HTTP response' );
    is( $report->{status}, 400, 'returns application failure status' );
    response({ data => [] });
    ok( !defined $cloud->passwd_reset_code_request( email => 'person@example.com' ), 'rejects malformed success' );
    is( $report->{status}, 502, 'identifies invalid upstream response' );
    $response = undef;
    ok( !defined $cloud->passwd_reset_code_request( email => 'person@example.com' ), 'reports transport failure' );
    is( $report->{status}, 502, 'reports unavailable upstream' );
};

done_testing();
