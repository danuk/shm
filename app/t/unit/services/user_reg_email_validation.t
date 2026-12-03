use v5.14;
use utf8;

use Test::More;
use Core::User;

{
    package Test::RegistrationReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}

{
    package Test::RegisteredUser;
    sub get { return { id => 42 } }
    sub email_verify_code_send { $_[0]->{sent}++; return { msg => 'Verification code sent' } }
    sub email_verify_link_send { $_[0]->{link_sent}++; return { msg => 'Verification link sent' } }
    sub email_verify_code_check { return Core::User::Auth::email_verify_code_check(@_) }
}

{
    package Test::RegistrationLogin;
    sub settings { return $_[0]->{settings} }
    sub lock { return 1 }
    sub set_settings {
        my ($self, $settings) = @_;
        for my $key (keys %$settings) {
            if (ref $settings->{$key} eq 'HASH') {
                $self->{settings}{$key} = { %{ $self->{settings}{$key} || {} }, %{ $settings->{$key} } };
            } else {
                $self->{settings}{$key} = $settings->{$key};
            }
        }
        return 1;
    }
}

my $service = bless {}, 'Core::User';
my $login = bless { settings => {} }, 'Test::RegistrationLogin';
my $user = bless { login => $login }, 'Test::RegisteredUser';
my $report = bless {}, 'Test::RegistrationReport';
my ($config, $billing, $registered, $reg_result, $existing, $authenticated);

no warnings 'redefine';
local *Core::User::Auth::cfg = sub { return $_[0] eq 'api' ? $config : $billing };
local *Core::User::Auth::report = sub { return $report };
local *Core::User::set_user_fail_attempt = sub {};
local *Core::User::check_exists_logins = sub { return $existing };
local *Core::User::auth = sub { return $authenticated };
local *Core::User::reg = sub {
    shift;
    $registered = { @_ };
    return $reg_result;
};

subtest 'email is validated before creating the user' => sub {
    $config = { allow_user_register_email => 1 };
    $billing = {};
    for my $login ('not-an-email', '') {
        $registered = undef;
        %$report = ();
        my $result = $service->reg_api_safe( login => $login, password => 'password' );
        ok( !defined $result, 'rejects invalid email' );
        is( $report->{status}, 400, 'returns a client error' );
        is( $report->{error}, 'Valid email is required for registration', 'reports the reason' );
        ok( !defined $registered, 'does not create a user' );
    }
};

subtest 'registration returns validation details and stores an email login' => sub {
    $config = { allow_user_register_email => 1, register_email_validation => 'code' };
    $billing = {};
    $reg_result = $user;
    my $result = $service->reg_api_safe(
        login => 'Person@Example.com',
        password => 'password',
        partner_id => 7,
    );
    is_deeply( $registered, {
        login => 'person@example.com',
        login_type => 'email',
        password => 'password',
        partner_id => 7,
    }, 'registers the normalized email as an email login' );
    is_deeply( $result, {
        id => 42,
        email_validation_required => 1,
        email => 'person@example.com',
        email_validation => 'code',
    }, 'preserves user data and includes validation details' );
    is( $user->{sent}, 1, 'sends a verification code' );
};

subtest 'optional email preserves existing registration behavior' => sub {
    $config = { allow_user_register_email => 0 };
    $billing = { allow_user_register_email => 1 };
    $reg_result = $user;
    my $result = $service->reg_api_safe( login => 'username', password => 'password' );
    is( $result, $user, 'returns the original user object' );
    is( $registered->{login_type}, 'login', 'keeps the normal login type' );
};

subtest 'validation defaults to code' => sub {
    $config = { allow_user_register_email => 1 };
    $billing = {};
    $reg_result = $user;
    my $result = $service->reg_api_safe( login => 'person@example.com', password => 'password' );
    is( $result->{email_validation}, 'code', 'uses code when no mode is configured' );
};

subtest 'registration failures are not reported as success' => sub {
    $config = { allow_user_register_email => 1 };
    $billing = {};
    $reg_result = undef;
    my $result = $service->reg_api_safe( login => 'person@example.com', password => 'password' );
    ok( !defined $result, 'propagates failure from reg' );
};

subtest 'confirmation requires the password and a valid code' => sub {
    $config = { allow_user_register_email => 1, register_email_validation => 'code' };
    $authenticated = undef;
    %$report = ();
    ok( !defined $service->reg_api_safe( login => 'person@example.com', password => 'wrong', code => '123456' ), 'rejects incorrect password' );
    is( $report->{status}, 401, 'returns unauthorized' );

    $authenticated = $user;
    $login->{settings} = { email_verify => { code => '123456', expires => time() + 600 } };
    %$report = ();
    ok( !defined $service->reg_api_safe( login => 'person@example.com', password => 'password', code => '000000' ), 'rejects incorrect code' );
    is( $report->{error}, 'Invalid code', 'reports incorrect code' );
    ok( !$login->{settings}{email}{verified}, 'email remains unverified' );
    is( $login->{settings}{email_verify}{attempts}, 1, 'counts the failed attempt' );

    %$report = ();
    my $result = $service->reg_api_safe( login => 'person@example.com', password => 'password', code => '123456' );
    is( $result->{email_validation_required}, 0, 'confirms email' );
    ok( $login->{settings}{email}{verified}, 'marks email verified' );
    ok( !defined $login->{settings}{email_verify}, 'invalidates the code' );
};

subtest 'expired and exhausted codes cannot be used' => sub {
    $config = { allow_user_register_email => 1 };
    $authenticated = $user;
    for my $case (
        [{ code => '123456', expires => time() - 1 }, 'Code expired'],
        [{ code => '123456', expires => time() + 600, attempts => 5 }, 'Too many verification attempts'],
    ) {
        $login->{settings} = { email_verify => $case->[0] };
        %$report = ();
        ok( !defined $service->reg_api_safe( login => 'person@example.com', password => 'password', code => '123456' ), 'rejects code' );
        is( $report->{error}, $case->[1], 'reports reason' );
    }
};

subtest 'unverified user can request another code with their password' => sub {
    $config = { allow_user_register_email => 1 };
    $existing = { user_id => 42 };
    $authenticated = $user;
    $login->{settings} = {};
    my $before = $user->{sent};
    my $result = $service->reg_api_safe( login => 'person@example.com', password => 'password' );
    is( $result->{email_validation_required}, 1, 'still requires verification' );
    is( $user->{sent}, $before + 1, 'sends another code' );
    $authenticated = undef;
    %$report = ();
    ok( !defined $service->reg_api_safe( login => 'person@example.com', password => 'wrong' ), 'rejects resend with wrong password' );
    is( $user->{sent}, $before + 1, 'does not send another code' );
    $existing = undef;
};

subtest 'confirmation cannot create a user when verification is disabled' => sub {
    $config = { allow_user_register_email => 0 };
    $registered = undef;
    %$report = ();
    ok( !defined $service->reg_api_safe( login => 'person@example.com', password => 'password', code => '123456' ), 'rejects code' );
    ok( !defined $registered, 'does not create an account' );
};

subtest 'link mode sends a link instead of a code' => sub {
    $config = { allow_user_register_email => 1, register_email_validation => 'link' };
    $billing = { url => 'https://example.test/' };
    $reg_result = $user;
    my $result = $service->reg_api_safe( login => 'person@example.com', password => 'password' );
    is( $result->{email_validation}, 'link', 'returns link mode' );
    is( $user->{link_sent}, 1, 'sends a link' );
    %$report = ();
    ok( !defined $service->reg_api_safe( login => 'person@example.com', password => 'password', code => '123456' ), 'rejects code in link mode' );
    is( $report->{status}, 400, 'reports invalid verification method' );
};

done_testing();
