use v5.14;
use utf8;
use Test::More;
use Core::User;

{
    package Test::CooldownReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
    sub is_success { !$_[0]->{error} }
}
{
    package Test::CooldownRedis;
    sub eval {
        my ($self, $script, $numkeys, $key, $ttl) = @_;
        $self->{last} = [$script, $numkeys, $key, $ttl];
        return undef if $self->{unavailable};
        return 0 if ($self->{keys}{$key} // 0) > $self->{now};
        $self->{keys}{$key} = $self->{now} + $ttl;
        return 1;
    }
}
{
    package Test::CooldownCache;
    sub redis { $_[0]->{redis} }
}
{
    package Test::CooldownLogins;
    sub id { $_[0]->{login} }
}
{
    package Test::CooldownLogin;
    sub get_login { 'person@example.com' }
    sub settings { $_[0]->{settings} }
    sub set_settings {
        my ($self, $values) = @_;
        for my $key (keys %$values) {
            $self->{settings}{$key} = $values->{$key};
        }
        return 1;
    }
}

my $service = bless {}, 'Core::User';
my $login = bless { settings => { email => { verified => 1 } } }, 'Test::CooldownLogin';
my $report = bless {}, 'Test::CooldownReport';
my $redis = bless { keys => {}, now => 1000 }, 'Test::CooldownRedis';
my $cache = bless { redis => $redis }, 'Test::CooldownCache';
my ($mail_count, $event_count, $mail_fails, $rolled_back) = (0, 0, 0, 0);
my $cli = { url => 'https://example.com', use_for_reset_password => 1 };

no warnings 'redefine';
local *Core::User::cache = sub { $cache };
local *Core::User::Passwd::report = sub { $report };
local *Core::User::Auth::report = sub { $report };
local *Core::User::Passwd::cfg = sub { $_[0] eq 'cli' ? $cli : {} };
local *Core::User::Auth::cfg = sub { $_[0] eq 'cli' ? $cli : {} };
local *Core::User::Passwd::rand = sub { 12345 };
local *Core::User::Auth::rand = sub { 12345 };
local *Core::User::send_mail_message = sub { $mail_count++; return !$mail_fails };
local *Core::User::rollback = sub { $rolled_back++ };
local *Core::User::Passwd::_passwd_reset_code_rate_limit = sub { 1 };
local *Core::User::Passwd::_passwd_reset_code_account = sub { return ($login, $service) };
local *Core::User::check_exists_logins = sub { return { user_id => 42 } };
local *Core::User::id = sub { $service };
local *Core::User::logins = sub { bless { login => $login }, 'Test::CooldownLogins' };
local *Core::User::get_email = sub { return { email => 'person@example.com' } };
local *Core::User::email = sub { 'person@example.com' };
local *Core::User::user_id = sub { 42 };
local *Core::User::is_blocked = sub { 0 };
local *Core::User::make_event = sub { $event_count++ };

ok( $service->email_verify_code_send($login), 'sends verification code' );
my $code = $login->settings->{email_verify}{code};
my ($script, $numkeys, $key, $ttl) = @{ $redis->{last} };
like( $script, qr/SET.*NX.*EX/, 'uses atomic Redis SET with expiration' );
is( $numkeys, 1, 'uses one key' );
is( $ttl, 180, 'cooldown is exactly three minutes' );
unlike( $key, qr/person/, 'does not store the email in the Redis key' );

ok( !defined $service->passwd_reset_code_request( email => 'PERSON@example.com' ), 'verification blocks recovery code for same address regardless of case' );
is( $report->{status}, 429, 'returns too many requests' );
is( $mail_count, 1, 'does not send another email' );
%$report = ();
is( $service->email_verify_code_check($login, $code)->{msg}, 'Email verified successfully', 'code verification remains available during cooldown' );

$redis->{now} += 179;
ok( !defined $service->email_verify_link_send($login), 'link is blocked before three minutes' );
is( $report->{status}, 429, 'blocked link reports rate limit' );
%$report = ();
$redis->{now}++;
ok( $service->email_verify_link_send($login), 'link is allowed at three minutes' );
my $link_hash = $login->settings->{email_verify_link}{token_hash};
ok( !defined $service->email_verify_code_send($login), 'link blocks verification code' );
is( $login->settings->{email_verify_link}{token_hash}, $link_hash, 'blocked request does not invalidate the existing link' );
%$report = ();

$redis->{now} += 180;
ok( $service->passwd_reset_code_request(email => 'person@example.com'), 'recovery code is allowed after cooldown' );
my $reset_hash = $login->settings->{reset_password_code}{code_hash};
ok( !defined $service->passwd_reset_request(email => 'person@example.com'), 'recovery code blocks recovery link' );
is( $report->{status}, 429, 'recovery link reports rate limit' );
is( $login->settings->{reset_password_code}{code_hash}, $reset_hash, 'blocked request leaves recovery code intact' );
%$report = ();

$redis->{now} += 180;
ok( $service->passwd_reset_request(email => 'person@example.com'), 'recovery link is allowed after cooldown' );
my $reset_token = $login->settings->{reset_password}{token};
ok( !defined $service->email_verify_code_send($login), 'recovery link blocks verification code' );
is( $login->settings->{reset_password}{token}, $reset_token, 'blocked request leaves recovery link intact' );
%$report = ();

$redis->{now} += 180;
$cli->{use_for_reset_password} = 0;
ok( $service->passwd_reset_request(login => 'person@example.com'), 'legacy reset event is allowed after cooldown' );
is( $event_count, 1, 'queues legacy reset event' );
ok( !defined $service->email_verify_code_send($login), 'legacy reset shares the address cooldown' );
is( $report->{status}, 429, 'legacy cooldown reports rate limit' );
%$report = ();

$redis->{now} += 180;
$redis->{unavailable} = 1;
ok( !defined $service->email_verify_code_send($login), 'does not send without Redis' );
is( $report->{status}, 503, 'reports Redis failure explicitly' );
is( $mail_count, 4, 'Redis failure does not send email' );

$redis->{unavailable} = 0;
%$report = ();
ok( $service->_limit_security_email_send('other@example.com'), 'a different address has a separate cooldown' );
ok( $service->_limit_security_email_send('person@example.com'), 'the original address is unaffected' );
%$report = ();
$redis->{now} += 180;
$cli->{use_for_reset_password} = 1;
$mail_fails = 1;
ok( !defined $service->passwd_reset_request(email => 'person@example.com'), 'reports failure to queue a recovery link' );
is( $report->{error}, 'Unable to send password reset link', 'exposes the delivery error' );
is( $rolled_back, 1, 'rolls back the new reset token' );

done_testing();
