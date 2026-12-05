use v5.14;
use utf8;

use Test::More;
use URI;
use URI::Escape qw(uri_unescape);
use Core::User;

{
    package Test::LinkReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}
{
    package Test::LinkLogin;
    sub get_login { 'person+tag@example.com' }
    sub settings { $_[0]->{settings} }
    sub lock { 1 }
    sub set_settings {
        my ($self, $new) = @_;
        for my $key (keys %$new) {
            if (ref $new->{$key} eq 'HASH') {
                $self->{settings}{$key} = { %{ $self->{settings}{$key} || {} }, %{ $new->{$key} } };
            } else {
                delete $self->{settings}{$key};
            }
        }
        return 1;
    }
}

my $service = bless {}, 'Core::User';
my $login = bless { settings => {} }, 'Test::LinkLogin';
my $report = bless {}, 'Test::LinkReport';
my $message;

no warnings 'redefine';
local *Core::User::Auth::cfg = sub {
    return { url => 'https://example.com/client/' } if $_[0] eq 'cli';
    return { name => 'Test' } if $_[0] eq 'company';
    return {};
};
local *Core::User::Auth::report = sub { $report };
local *Core::User::Passwd::_limit_security_email_send = sub { 1 };
local *Core::User::send_mail_message = sub { my ($self, %args) = @_; $message = $args{message}; return 1 };
local *Core::User::logins = sub { return bless {}, 'Test::LinkLogins' };
local *Test::LinkLogins::id = sub { return $_[1] eq 'person+tag@example.com' ? $login : undef };

ok( $service->email_verify_link_send($login), 'sends a link' );
like( $message, qr{https://example\.com/client/\#}, 'uses client URL with a fragment' );
my ($link) = $message =~ m{(https://\S+)};
my $fragment = URI->new($link)->fragment;
my %params = map { split /=/, $_, 2 } split /&/, $fragment;
my $token = $params{token};
is( uri_unescape($params{verify_email}), 'person+tag@example.com', 'encodes email in the link' );
like( $token, qr/^[a-zA-Z0-9]{48}$/, 'uses a long random token' );
isnt( $login->{settings}{email_verify_link}{token_hash}, $token, 'does not store the bearer token' );

ok( !defined $service->email_verify_link_check( email => 'person+tag@example.com', token => 'x' x 48 ), 'rejects wrong token' );
ok( !$login->{settings}{email}{verified}, 'wrong token does not verify email' );
ok( $service->email_verify_link_send($login), 'can resend a link' );
ok( !defined $service->email_verify_link_check( email => 'person+tag@example.com', token => $token ), 'resending invalidates the previous link' );
($link) = $message =~ m{(https://\S+)};
$fragment = URI->new($link)->fragment;
%params = map { split /=/, $_, 2 } split /&/, $fragment;
$token = $params{token};
my $expires = $login->{settings}{email_verify_link}{expires};
$login->{settings}{email_verify_link}{expires} = time() - 1;
ok( !defined $service->email_verify_link_check( email => 'person+tag@example.com', token => $token ), 'rejects expired token' );
$login->{settings}{email_verify_link}{expires} = $expires;
ok( !defined $service->email_verify_link_check( email => 'other@example.com', token => $token ), 'rejects a different email' );
my $result = $service->email_verify_link_check( email => 'person+tag@example.com', token => $token );
is( $result->{msg}, 'Email verified successfully', 'accepts valid link' );
ok( $login->{settings}{email}{verified}, 'marks email verified' );
ok( !defined $service->email_verify_link_check( email => 'person+tag@example.com', token => $token ), 'rejects reused token' );

done_testing();
