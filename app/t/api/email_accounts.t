use v5.14;
use utf8;

use Test::More;

use Core::Utils qw/decode_json encode_json/;

# Emails are login accounts with their own passwords: removing or adding one
# must not lock the user out.

sub api {
    my ( $method, $path, $data, $session_id ) = @_;
    my $h = $session_id ? "-H 'session-id: $session_id'" : '';
    my $d = $data ? "-d '" . encode_json( $data ) . "'" : '';
    my $ret = qx(curl -s -w '\n%{http_code}' -H 'Content-Type: application/json' $h $d -X $method 'http://api/shm/v1/$path');
    my ( $body, $status ) = $ret =~ /^(.*)\n(\d+)$/s;
    return ( $status, decode_json( $body ) );
}

sub session {
    my ( $login, $password ) = @_;
    my ( undef, $json ) = api( POST => 'user/auth', { login => $login, password => $password } );
    return $json->{id};
}

# API tests commit to the database: remove the users created here, other tests
# rely on the initial data set.
sub delete_user {
    my $user_id = shift || return;
    return 0 + qx(curl -s -o /dev/null -w '%{http_code}' -H 'login: admin' -H 'password: admin' -X DELETE 'http://api/shm/v1/admin/user?user_id=$user_id');
}

sub register {
    my $login = shift;
    my ( undef, $json ) = api( PUT => 'user', { login => $login, password => 'pass111' } );
    return $json->{data}->[0]->{user_id};
}

my @users;
my $id = sprintf( '%d-%d', time, $$ );

subtest 'Primary email cannot be deleted' => sub {
    my $email = "primary-$id\@domain.ru";
    push @users, register( $email );
    my $s = session( $email, 'pass111' );
    ok( $s, 'Signed in by primary email' ) or return;

    my ( $status, $json ) = api( DELETE => "user/email?email=$email", undef, $s );
    is( $status, 400, 'Deletion rejected' );
    is( $json->{error}, 'Primary email cannot be deleted', 'Reason returned' );
    ok( session( $email, 'pass111' ), 'User can still sign in' );

    my $second = "second-$id\@domain.ru";
    api( PUT => 'user/email', { email => $second }, $s );
    ( $status ) = api( DELETE => "user/email?email=$second", undef, $s );
    is( $status, 200, 'Secondary email is still deletable' );
    ok( !session( $second, 'pass111' ), 'Deleted email no longer signs in' );
};

subtest 'New email accepts the password of the current account' => sub {
    my $login = "emaillogin-$id";
    my $old = "old-$id\@domain.ru";
    my $new = "new-$id\@domain.ru";
    push @users, register( $login );
    api( PUT => 'user/email', { email => $old }, session( $login, 'pass111' ) );

    my $s = session( $old, 'pass111' );
    ok( $s, 'Signed in by secondary email' ) or return;
    api( POST => 'user/passwd', { old_password => 'pass111', password => 'pass222' }, $s );

    $s = session( $old, 'pass222' );
    ok( $s, 'Email has its own password now' ) or return;
    api( PUT => 'user/email', { email => $new }, $s );

    ok( session( $new, 'pass222' ), 'New email accepts the current password' );
    ok( !session( $new, 'pass111' ), 'New email does not accept the old password' );
    ok( session( $login, 'pass111' ), 'Other account is unchanged' );
};

is( delete_user( $_ ), 200, 'Test user removed' ) for @users;

done_testing();

exit 0;
