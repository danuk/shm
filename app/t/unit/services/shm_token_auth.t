use v5.14;
use utf8;

BEGIN {
    *CORE::GLOBAL::exit = sub { die "test exit\n" };
}

use Test::More;
use Digest::SHA qw(sha256_hex);
use SHM;
use Core::User::Logins;

{
    package TestTokenLogin;
    sub get_user_id { 42 }
    sub is_expired { $_[0]->{expired} }
    sub is_ip_restricted { $_[0]->{restricted} }
}

{
    package TestTokenLogins;
    sub id {
        my ( $self, $hash, $types ) = @_;
        $self->{hash} = $hash;
        $self->{types} = $types;
        return $self->{login};
    }
}

{
    package TestTokenUser;
    sub get_user_fail_attempt { $_[0]->{attempts} // 0 }
    sub set_user_fail_attempt {
        my ( $self, $action, $interval ) = @_;
        $self->{attempts}++;
        $self->{last_attempt} = [ $action, $interval ];
    }
}

my ( $response, $connections );
my $login = bless {}, 'TestTokenLogin';
my $logins = bless { login => $login }, 'TestTokenLogins';
my $user = bless {}, 'TestTokenUser';

no warnings 'redefine';
local *SHM::db_connect = sub { $connections++ };
local *SHM::print_json = sub { $response = shift };
local *SHM::get_service = sub {
    return $user if $_[0] eq 'user';
    return $logins if $_[0] eq 'User::Logins';
    die "unexpected service $_[0]";
};

sub authenticate {
    my $token = shift;
    $response = undef;
    $connections = 0;
    delete $logins->{hash};
    my @result = eval { SHM::ext_token_auth( $token ) };
    die $@ if $@ && $@ ne "test exit\n";
    return @result;
}

my $generated;
{
    local *Core::Base::add = sub { 1 };
    my $service = bless { user_id => 42 }, 'Core::User::Logins';
    $generated = $service->add( type => 'token', user_id => 42 )->{login};
}

for my $token (
    $generated,
    'a' x 64,
    'a' x 65,
    'shm_uid_2147483647:' . 'Z' x 64,
    'other_prefix_abc:' . 'b' x 64,
    'prefix:' . 'a' x 57,
    'prefix:' . 'a' x 121,
) {
    my ( $user_id, $result ) = authenticate( $token );
    is( $user_id, 42, 'valid token authenticates' );
    is( $result, $login, 'returns the authenticated login' );
    is( $logins->{hash}, sha256_hex( $token ), 'looks up the hash of the whole token' );
    is_deeply( $logins->{types}, ['token'], 'only looks up token accounts' );
}

for my $token (
    'a' x 63,
    'a' x 129,
    'prefix:' . 'a' x 56,
    'prefix:' . 'a' x 122,
    ':' . 'a' x 64,
    'prefix:' . ':' . 'a' x 64,
    'prefix:' . 'a' x 63 . '_',
    'a' x 63 . '_',
    'prefix-foo:' . 'a' x 64,
    'shm_uid_42:' . 'a' x 63 . '-',
    'shm_uid_42:' . 'a' x 64 . "\n",
) {
    authenticate( $token );
    is_deeply( $response, { status => 401, error => 'Incorrect token' }, 'malformed token is rejected' );
    is( $connections, 0, 'malformed token does not connect to the database' );
    ok( !exists $logins->{hash}, 'malformed token is not looked up' );
}

authenticate( '' );
is_deeply( $response, { status => 401, error => 'Token is empty' }, 'empty token keeps its existing error' );
is( $connections, 0, 'empty token does not connect to the database' );

$logins->{login} = undef;
authenticate( $generated );
is_deeply( $response, { status => 401, error => 'Incorrect token' }, 'unknown valid token is rejected' );
is( $user->{attempts}, 1, 'unknown token records a failed attempt' );
is_deeply( $user->{last_attempt}, [ 'ext_token_auth', 180 ], 'records the token authentication rate limit' );
$logins->{login} = $login;
$login->{expired} = 1;
authenticate( $generated );
is_deeply( $response, { status => 401, error => 'Token expired' }, 'expired token is rejected' );
$login->{expired} = 0;
$login->{restricted} = 1;
authenticate( $generated );
is_deeply( $response, { status => 401, error => 'Token restricted' }, 'IP-restricted token is rejected' );

$user->{attempts} = 5;
authenticate( $generated );
is_deeply( $response, { status => 401, error => 'Too many failed attempts, try again later' }, 'rate limit rejects authentication' );
ok( !exists $logins->{hash}, 'rate-limited token is not looked up' );
is( $user->{attempts}, 6, 'rate-limited request records another attempt' );

done_testing();
