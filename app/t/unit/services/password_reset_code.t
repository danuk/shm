use v5.14;
use utf8;
use Test::More;
use Digest::SHA qw(sha256_hex);
use Core::User;

{
    package Test::ResetCodeReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
    sub is_success { !$_[0]->{error} }
}
{
    package Test::ResetCodeLogin;
    sub settings { $_[0]->{settings} }
    sub lock { !$_[0]->{busy} }
    sub get_user_id { 42 }
    sub get_login { 'person@example.com' }
    sub reload { 1 }
    sub is_expired { $_[0]->{expired} }
    sub set_settings {
        my ($self, $values) = @_;
        return undef if $self->{save_fails};
        for my $key (keys %$values) {
            $self->{settings}{$key} = ref $values->{$key} eq 'HASH'
                ? { %{ $self->{settings}{$key} || {} }, %{ $values->{$key} } }
                : $values->{$key};
        }
        return 1;
    }
}
{
    package Test::ResetCodeUser;
    sub is_blocked { $_[0]->{blocked} }
    sub is_password_auth_disabled { $_[0]->{disabled} }
    sub rollback { $_[0]->{rolled_back} = 1 }
    sub send_mail_message {
        my $self = shift;
        $self->{mail} = { @_ };
        return !$self->{mail_fails};
    }
    sub passwd {
        my $self = shift;
        $self->{password_args} = { @_ };
        return $self->{password_fails} ? undef : { user_id => 42 };
    }
}

my $service = bless {}, 'Core::User';
my ($login, $user, $lookup, %attempts, %cooldown);
my $clock = 0;
my $report = bless {}, 'Test::ResetCodeReport';
my $code = '012345';

no warnings 'redefine';
local *Core::User::Passwd::report = sub { $report };
local *Core::User::Passwd::cfg = sub { return {} };
local *Core::User::Passwd::rand = sub { 12345 };
local *Core::User::Passwd::_limit_security_email_send = sub {
    my ($self, $email) = @_;
    if ( exists $cooldown{$email} && $cooldown{$email} > $clock ) {
        $report->status(429);
        $report->add_error('Please wait');
        return undef;
    }
    $cooldown{$email} = $clock + 180;
    return 1;
};
local *Core::User::get_user_fail_attempt = sub { $attempts{$_[1]} // 0 };
local *Core::User::set_user_fail_attempt = sub { ++$attempts{$_[1]} };
local *Core::User::rollback = sub { $user->{rolled_back} = 1 };
local *Core::User::id = sub { $user };
local *Core::User::logins = sub { bless {}, 'Test::ResetCodeLogins' };
local *Test::ResetCodeLogins::id = sub {
    $lookup = [ @_[1 .. $#_] ];
    return $_[1] eq 'person@example.com' ? $login : undef;
};

sub setup {
    $login = bless { settings => { email => { verified => 1 } } }, 'Test::ResetCodeLogin';
    $user = bless {}, 'Test::ResetCodeUser';
    %$report = ();
    %attempts = ();
    %cooldown = ();
    $clock = 0;
}

sub confirm {
    return $service->passwd_reset_code_verify(
        email => 'person@example.com', code => $_[0] // $code, password => 'NewPassword1!',
    );
}

subtest 'request sends a separate hashed code, with cooldown and resend invalidation' => sub {
    setup();
    $login->{settings}{email_verify} = { code => '999999' };
    $login->{settings}{reset_password} = { token => 'existing-link' };
    my $result = $service->passwd_reset_code_request( email => 'Person@Example.com' );
    is( $result->{msg}, 'Password reset code requested', 'accepts request' );
    is_deeply( $lookup, ['person@example.com', ['email']], 'resolves only the normalized email login' );
    is( $user->{mail}{to}, 'person@example.com', 'mails the account address' );
    like( $user->{mail}{message}, qr/012345/, 'preserves leading zeroes in mailed code' );
    is( $login->settings->{reset_password_code}{code_hash}, sha256_hex($code), 'stores only the hash' );
    ok( !exists $login->settings->{reset_password_code}{code}, 'does not store plaintext code' );
    is( $login->settings->{email_verify}{code}, '999999', 'email confirmation code is separate' );
    is( $login->settings->{reset_password}{token}, 'existing-link', 'request preserves existing reset links' );
    ok( !defined $service->passwd_reset_code_request( email => 'person@example.com' ), 'prevents immediate resend' );
    is( $report->{status}, 429, 'cooldown is explicit' );
    %$report = ();
    $clock += 180;
    {
        local *Core::User::Passwd::rand = sub { 654321 };
        ok( $service->passwd_reset_code_request( email => 'person@example.com' ), 'resends after cooldown' );
    }
    ok( !defined confirm($code), 'previous code is no longer valid' );
};

subtest 'unavailable or password-disabled accounts receive no code' => sub {
    for my $case ('missing', 'unverified', 'expired', 'blocked', 'disabled') {
        setup();
        $login = undef if $case eq 'missing';
        $login->settings->{email}{verified} = 0 if $case eq 'unverified';
        $login->{expired} = 1 if $case eq 'expired';
        $user->{$case} = 1 if $case eq 'blocked' || $case eq 'disabled';
        my $result = $service->passwd_reset_code_request( email => 'person@example.com' );
        is_deeply( $result, { msg => 'Password reset code requested' }, 'does not reveal account eligibility' );
        ok( !$user->{mail}, 'does not send a code' );
        ok( !defined confirm(), 'cannot reset an ineligible account' );
        ok( !$user->{password_args}, 'does not change password' );
    }
};

subtest 'expired and exhausted codes do not change password' => sub {
    for my $case ('expired', 'exhausted') {
        setup();
        $service->passwd_reset_code_request( email => 'person@example.com' );
        $login->settings->{reset_password_code}{expires} = time() - 1 if $case eq 'expired';
        if ($case eq 'exhausted') {
            for (1 .. 5) { %$report = (); confirm('000000'); }
            is( $login->settings->{reset_password_code}{attempts}, 5, 'counts incorrect attempts' );
            %attempts = ();
        }
        %$report = ();
        ok( !defined confirm(), 'rejects unusable code' );
        ok( !$user->{password_args}, 'does not call password change' );
    }
};

subtest 'successful reset consumes code and uses the existing password change flow' => sub {
    setup();
    $service->passwd_reset_code_request( email => 'person@example.com' );
    $login->settings->{reset_password} = { token => 'old-link' };
    is( confirm()->{msg}, 'Password reset successful', 'resets password' );
    is_deeply( $user->{password_args}, { login => 'person@example.com', password => 'NewPassword1!', admin => 1 }, 'targets the verified email without requiring forgotten old password' );
    ok( !defined $login->settings->{reset_password_code}, 'consumes code' );
    ok( !defined $login->settings->{reset_password}, 'invalidates the same accounts reset link' );
    ok( !defined confirm(), 'rejects code reuse' );
};

subtest 'link recovery changes only the identity tied to the token' => sub {
    setup();
    $login->settings->{reset_password} = { token => 'test-token', expires => time() + 60 };
    my $args;
    local *Core::User::passwd = sub { shift; $args = { @_ }; return { user_id => 42 } };
    my $result = $service->passwd_reset_verify(
        login => 'person@example.com', token => 'test-token', password => 'NewPassword1!',
    );
    is( $result->{msg}, 'Password reset successful', 'accepts the token' );
    is_deeply( $args, {
        login => 'person@example.com', user_id => 42, password => 'NewPassword1!', admin => 1,
    }, 'passes the token account to the password helper' );
};

subtest 'rate limits, busy accounts and persistence failures are explicit' => sub {
    setup();
    $attempts{passwd_reset_code_request} = 5;
    ok( !defined $service->passwd_reset_code_request( email => 'person@example.com' ), 'limits request attempts' );
    is( $report->{status}, 429, 'reports rate limit' );
    for my $case ('busy', 'save_fails', 'mail_fails') {
        setup();
        $login->{$case} = 1 if $case ne 'mail_fails';
        $user->{mail_fails} = 1 if $case eq 'mail_fails';
        ok( !defined $service->passwd_reset_code_request( email => 'person@example.com' ), 'propagates failure' );
        ok( $report->{error}, 'reports failure reason' );
    }
    setup();
    $service->passwd_reset_code_request( email => 'person@example.com' );
    $user->{password_fails} = 1;
    ok( !defined confirm(), 'does not report success when changing password fails' );
    is( $report->{error}, 'Password reset failed', 'reports password persistence failure' );
    ok( $user->{rolled_back}, 'rolls back partial password and code changes' );
    for my $code ('000000', '012345') {
        setup();
        $service->passwd_reset_code_request( email => 'person@example.com' );
        $login->{save_fails} = 1;
        ok( !defined confirm($code), 'rejects failed attempt or code invalidation persistence' );
        ok( !$user->{password_args}, 'never changes password when code update fails' );
    }
};

subtest 'reset code accepts passwords of 6 to 128 characters' => sub {
    for my $length (6, 7, 128) {
        setup();
        $service->passwd_reset_code_request( email => 'person@example.com' );
        my $password = 'a' x $length;
        $service->passwd_reset_code_verify(
            email => 'person@example.com', code => $code, password => $password,
        );
        is( $user->{password_args}{password}, $password, "passes $length characters unchanged" );
    }
};

subtest 'invalid inputs cannot change password or send mail' => sub {
    setup();
    ok( !defined $service->passwd_reset_code_request( email => 'invalid' ), 'rejects invalid email' );
    ok( !$user->{mail}, 'does not mail an invalid address' );
    for my $case (
        { code => '12345', password => 'Password1!' },
        { code => 'abcdef', password => 'Password1!' },
        { code => '012345', password => 'short' },
        { code => '012345', password => 'a' x 129 },
    ) {
        %$report = ();
        ok( !defined $service->passwd_reset_code_verify(email => 'person@example.com', %$case), 'rejects invalid code or password' );
        is( $report->{status}, 400, 'reports invalid input' );
    }
    ok( !$user->{password_args}, 'does not change password' );
};

{
    package Test::ResetPasswordUser;
    our @ISA = ('Core::User::Passwd');
    sub user_id { 42 }
    sub logins { $_[0] }
    sub items { [ values %{ $_[0]->{accounts} } ] }
    sub id {
        my ($self, $name, $types, %args) = @_;
        return undef unless $args{user_id} == 42;
        return $self->{accounts}{lc $name};
    }
    sub get_login { 'primary' }
    sub rollback { $_[0]->{rolled_back} = 1 }
    sub delete_user_sessions { $_[0]->{fail} && $_[0]->{fail} eq 'sessions' ? undef : 0 }
    sub set {
        my ($self, %values) = @_;
        return undef if ($self->{fail} // '') eq 'user';
        $self->{password} = $values{password};
        return 1;
    }
    sub make_password { "hash:$_[1]" }
    sub verify_password { $_[2] eq "hash:$_[1]" }
    sub get { { user_id => 42, password => $_[0]->{password} } }
}
{
    package Test::ResetPasswordAccount;
    sub get_login { $_[0]->{name} }
    sub get_type { $_[0]->{type} }
    sub get_password { $_[0]->{password} }
    sub set_password {
        my ($self, $password) = @_;
        return undef if $self->{fail};
        $self->{password} = "hash:$password";
        return 1;
    }
    sub set_settings {
        my ($self, $settings) = @_;
        return undef if $self->{fail};
        $self->{password} = $settings->{password}{hash};
        return 1;
    }
}

sub password_target {
    my $primary = bless { name => 'primary', type => 'login', password => 'hash:primary-old' }, 'Test::ResetPasswordAccount';
    my $email = bless { name => 'person@example.com', type => 'email', password => 'hash:email-old' }, 'Test::ResetPasswordAccount';
    return bless {
        password => 'hash:primary-old',
        accounts => { primary => $primary, 'person@example.com' => $email },
        login => $email,
    }, 'Test::ResetPasswordUser';
}

subtest 'password changes are restricted to the selected identity' => sub {
    my $target = password_target();
    local *Core::User::Passwd::get_service = sub { $_[0] eq 'report' ? $report : $target };
    %$report = ();
    ok( $target->passwd( password => 'new', old_password => 'email-old' ), 'uses authenticated email when login is omitted' );
    is( $target->{accounts}{'person@example.com'}{password}, 'hash:new', 'updates email account' );
    is( $target->{password}, 'hash:primary-old', 'does not update user password' );
    is( $target->{accounts}{primary}{password}, 'hash:primary-old', 'does not update another account' );

    %$report = ();
    ok( !$target->passwd( login => 'primary', password => 'new', old_password => 'new' ), 'another identity password cannot authorize the change' );
    is( $report->{error}, 'INVALID_OLD_PASSWORD', 'reports incorrect old password' );

    %$report = ();
    ok( $target->passwd( password => 'main-new', admin => 1 ), 'admin defaults to primary login' );
    is( $target->{password}, 'hash:main-new', 'updates user password for primary login' );
    is( $target->{accounts}{primary}{password}, 'hash:main-new', 'synchronizes existing primary account password' );
    is( $target->{accounts}{'person@example.com'}{password}, 'hash:new', 'leaves secondary email unchanged' );

    $target->{accounts}{'person@example.com'}{password} = undef;
    $target->{accounts}{primary}{password} = undef;
    ok( $target->passwd( login => 'PRIMARY', password => 'again', admin => 1 ), 'matches primary login case insensitively' );
    is( $target->{password}, 'hash:again', 'updates primary user password' );
    is( $target->{accounts}{primary}{password}, 'hash:again', 'creates the primary account password when absent' );
    is( $target->{accounts}{'person@example.com'}{password}, 'hash:main-new', 'preserves inherited password for a secondary identity' );

    delete $target->{login};
    %$report = ();
    ok( !$target->passwd( password => 'new', old_password => 'again' ), 'requires an identity if the session has none' );
    is( $report->{error}, 'Login is required', 'reports missing identity' );
};

subtest 'password helper propagates storage failures and allows zero existing sessions' => sub {
    for my $case ('account', 'preserve', 'sessions', 'user', 'none') {
        %$report = ();
        my $target = password_target();
        $target->{fail} = $case;
        $target->{accounts}{primary}{fail} = 1 if $case eq 'account';
        if ( $case eq 'preserve' ) {
            $target->{accounts}{'person@example.com'}{password} = undef;
            $target->{accounts}{'person@example.com'}{fail} = 1;
        }
        local *Core::User::Passwd::get_service = sub {
            return $_[0] eq 'report' ? $report : $target;
        };
        my $result = $target->passwd( password => 'Password1!', admin => 1 );
        if ($case eq 'none') {
            ok( $result, 'succeeds when there are no existing sessions' );
        } else {
            ok( !defined $result, 'does not hide storage failure' );
            ok( $report->{error}, 'reports storage failure' );
            ok( $target->{rolled_back}, 'rolls back partial changes' );
        }
    }
};

done_testing();
