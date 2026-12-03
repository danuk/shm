use v5.14;
use utf8;

use Test::More;
use Core::User;

{
    package Test::UnverifiedEmailUser;
    sub is_password_auth_disabled { 0 }
    sub settings { {} }
    sub id { 42 }
    sub logins {
        my $self = shift;
        $self->{logins} ||= bless { user => $self }, 'Test::AuthEmailLogins';
        return $self->{logins};
    }
    sub gen_session { return { id => 'test-session' } }
    sub set { $_[0]->{updated} = 1 }
}

{
    package Test::AuthEmailLogins;
    sub id {
        my ( $self, $email, $types, %args ) = @_;
        $self->{lookup} = [ $email, $types, \%args ];
        return $self->{user}{emails}{lc $email};
    }
}

{
    package Test::AuthEmailLogin;
    sub get_login { $_[0]->{email} }
    sub settings { return { email => { verified => $_[0]->{verified} } } }
}

{
    package Test::AuthOTP;
    sub get_enabled { $_[0]->{enabled} }
    sub get_secret { 'secret' }
    sub verify_token { $_[2] eq 'valid-token' }
    sub get_backup_codes { return undef }
    sub set_settings {}
}

{
    package Test::AuthReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}

subtest 'auth API requires email validation before creating a session' => sub {
    my $user = bless {
        emails => {
            'pending@example.com' => bless({ email => 'pending@example.com', verified => 0 }, 'Test::AuthEmailLogin'),
        },
    }, 'Test::UnverifiedEmailUser';
    my $service = bless {}, 'Core::User';

    no warnings 'redefine';
    local *Core::User::auth = sub { return $user };
    local *Core::User::Auth::cfg = sub {
        return { allow_user_register_email => 1, register_email_validation => 'link' }
            if $_[0] eq 'api';
        return {};
    };

    my $result = $service->auth_api_safe(
        login => 'pending@example.com',
        password => 'password',
    );

    is_deeply(
        $result,
        {
            email_validation_required => 1,
                email => 'pending@example.com',
            email_validation => 'link',
        },
        'returns the required email validation details without authenticating',
    );
};

subtest 'auth API checks only the email used to log in' => sub {
    my $service = bless {}, 'Core::User';
    my $otp = bless { enabled => 0 }, 'Test::AuthOTP';
    my $user = bless {
        emails => {
            'pending@example.com' => bless({ email => 'pending@example.com', verified => 0 }, 'Test::AuthEmailLogin'),
            'verified@example.com' => bless({ email => 'verified@example.com', verified => 1 }, 'Test::AuthEmailLogin'),
        },
    }, 'Test::UnverifiedEmailUser';

    no warnings 'redefine';
    local *Core::User::auth = sub { return $user };
    local *Core::User::Auth::cfg = sub { return { allow_user_register_email => 1 } };
    local *Core::User::Auth::get_service = sub { return $otp };

    my $result = $service->auth_api_safe( login => 'Pending@Example.com', password => 'password' );
    is_deeply( $result, {
        email_validation_required => 1,
        email => 'Pending@Example.com',
        email_validation => 'code',
    }, 'another verified email does not allow login' );
    is_deeply( $user->{logins}{lookup}, [ 'Pending@Example.com', ['email'], { user_id => 42 } ], 'looks up the requested email for the authenticated user' );
    ok( !$user->{updated}, 'does not create a session for an unverified email' );

    $result = $service->auth_api_safe( login => 'Verified@Example.com', password => 'password' );
    is_deeply( $result, { id => 'test-session' }, 'allows login with the verified email' );
    ok( $user->{updated}, 'creates a session for the verified email' );

    $user->{updated} = 0;
    $result = $service->auth_api_safe( login => 'missing@example.com', password => 'password' );
    is_deeply( $result, {
        email_validation_required => 1,
        email => 'missing@example.com',
        email_validation => 'code',
    }, 'missing email is not substituted with another email' );
    ok( !$user->{updated}, 'does not create a session for a missing email' );
};

subtest 'non-email login follows the usual authentication flow' => sub {
    my $service = bless {}, 'Core::User';
    my $otp = bless { enabled => 0 }, 'Test::AuthOTP';

    no warnings 'redefine';
    local *Core::User::Auth::cfg = sub { return { allow_user_register_email => 1 } };
    local *Core::User::Auth::get_service = sub { return $otp };

    for my $no_email ( 0, 1 ) {
        my $user = bless { no_email => $no_email }, 'Test::UnverifiedEmailUser';
        local *Core::User::auth = sub { return $user };
        my $result = $service->auth_api_safe( login => 'existing-login', password => 'password' );
        is_deeply( $result, { id => 'test-session' }, 'creates a session regardless of associated unverified email' );
        ok( $user->{updated}, 'updates last login' );
    }

    my $user = bless {}, 'Test::UnverifiedEmailUser';
    local *Core::User::auth = sub { return $user };
    $otp->{enabled} = 1;
    my $result = $service->auth_api_safe( login => 'existing-login', password => 'password', otp_token => 'invalid' );
    is_deeply( $result, { msg => 'INVALID_OTP_TOKEN', status => 'fail' }, 'still requires a valid OTP' );
    ok( !$user->{updated}, 'does not create a session after invalid OTP' );
};

subtest 'non-email login still requires valid credentials' => sub {
    my $service = bless {}, 'Core::User';
    my $report = bless {}, 'Test::AuthReport';
    no warnings 'redefine';
    local *Core::User::auth = sub { return undef };
    local *Core::User::Auth::report = sub { return $report };
    local *Core::User::set_user_fail_attempt = sub {};
    my $result = $service->auth_api_safe( login => 'existing-login', password => 'wrong' );
    ok( !defined $result, 'rejects incorrect credentials' );
    is( $report->{status}, 401, 'returns unauthorized' );
};

done_testing();
