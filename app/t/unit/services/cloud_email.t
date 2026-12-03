use v5.14;
use Test::More;
use Core::Cloud;

{
    package Test::CloudEmailResponse;
    sub is_success { $_[0]->{success} // 1 }
    sub json_content { $_[0]->{answer} }
}
{
    package Test::CloudEmailReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}

my $cloud = bless {}, 'Core::Cloud';
my $report = bless {}, 'Test::CloudEmailReport';
my (@responses, @requests);
no warnings 'redefine';
local *Core::Cloud::report = sub { $report };
local *Core::Cloud::cloud_request = sub {
    shift;
    push @requests, { @_ };
    die 'Unexpected cloud request' unless @responses;
    return shift @responses;
};

sub response {
    return bless { answer => $_[0] }, 'Test::CloudEmailResponse';
}

subtest 'binding an email sends a verification code without changing login' => sub {
    @requests = ();
    @responses = (
        response({ msg => 'Successful' }),
        response({ data => [{ msg => 'Verification code sent' }] }),
    );
    is_deeply( $cloud->set_email( email => 'person@example.com' ), { msg => 'Verification code sent' }, 'returns code dispatch result' );
    is_deeply( \@requests, [
        { url => '/shm/v1/user/email', method => 'put', content => { email => 'person@example.com' } },
        { url => '/shm/v1/user/email', method => 'post', content => { email => 'person@example.com' } },
    ], 'uses authenticated email endpoints without setting a primary login' );
};

subtest 'an existing email must belong to the authenticated cloud user' => sub {
    @responses = (
        response({ msg => 'already in use' }),
        response({ msg => 'email not found' }),
    );
    ok( !defined $cloud->set_email( email => 'other@example.com' ), 'rejects another users email' );
    is( $report->{status}, 400, 'returns a client error' );
    is( $report->{error}, 'email not found', 'propagates ownership failure' );
};

subtest 'binding can retry sending a code for an already attached email' => sub {
    @responses = (
        response({ msg => 'already in use' }),
        response({ msg => 'Verification code sent' }),
    );
    is( $cloud->set_email( email => 'person@example.com' )->{msg}, 'Verification code sent', 'resends only after the user-scoped API accepts the email' );
};

subtest 'code verification and resend forward only supplied parameters' => sub {
    @requests = ();
    @responses = (
        response({ data => { msg => 'Email verified successfully' } }),
        response({ msg => 'Verification code sent' }),
    );
    is( $cloud->verify_email( email => 'person@example.com', code => '012345' )->{msg}, 'Email verified successfully', 'confirms code' );
    is( $cloud->verify_email( email => 'person@example.com' )->{msg}, 'Verification code sent', 'resends code' );
    is_deeply( $requests[0]->{content}, { email => 'person@example.com', code => '012345' }, 'preserves leading zeroes' );
    is_deeply( $requests[1]->{content}, { email => 'person@example.com' }, 'omits absent code' );
};

subtest 'application errors and malformed responses cannot look successful' => sub {
    for my $message ('Invalid code', 'Code expired', 'Too many verification attempts') {
        @responses = (response({ msg => $message }));
        ok( !defined $cloud->verify_email( email => 'person@example.com', code => '000000' ), 'rejects invalid confirmation' );
        is( $report->{error}, $message, 'preserves failure reason' );
    }
    @responses = (response({ data => [] }));
    ok( !defined $cloud->verify_email( email => 'person@example.com' ), 'rejects malformed response' );
    is( $report->{status}, 502, 'reports an invalid upstream response' );
    @responses = (undef);
    ok( !defined $cloud->verify_email( email => 'person@example.com' ), 'propagates transport failure' );
    @requests = ();
    @responses = (response({ msg => 'is not email' }));
    ok( !defined $cloud->set_email( email => 'invalid' ), 'propagates binding failure' );
    is( scalar @requests, 1, 'does not send a code after binding failure' );
};

done_testing();
