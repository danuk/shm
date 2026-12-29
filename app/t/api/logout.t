use v5.14;
use utf8;

use Test::More;

use Core::Utils qw/decode_json/;

# DELETE /v1/user/auth: logout terminates the session the request came with
# and expires the HttpOnly `session_id` cookie set by OAuth2/Telegram logins.

sub login {
    my $ret = qx(
        curl -s \\
        -H "Content-Type: application/json" \\
        -d '{"login":"admin","password":"admin"}' \\
        -X POST \\
        http://api/shm/v1/user/auth
    );
    return decode_json( $ret )->{id};
}

# API tests commit to the database: remove the users created here, other tests
# rely on the initial data set.
sub delete_user {
    my $user_id = shift || return;
    return 0 + qx(curl -s -o /dev/null -w '%{http_code}' -H 'login: admin' -H 'password: admin' -X DELETE 'http://api/shm/v1/admin/user?user_id=$user_id');
}

sub status_of {
    my @headers = @_;
    my $h = join ' ', map { "-H '$_'" } @headers;
    return 0 + qx(curl -s -o /dev/null -w '%{http_code}' $h http://api/shm/v1/user);
}

# headers + body of DELETE /v1/user/auth
sub logout {
    my @headers = @_;
    my $h = join ' ', map { "-H '$_'" } @headers;
    my $ret = qx(curl -s -i $h -X DELETE http://api/shm/v1/user/auth);
    my ( $head, $body ) = split /\r?\n\r?\n/, $ret, 2;
    return ( $head, $body );
}

subtest 'Logout by session-id header' => sub {
    my $session_id = login();
    ok( $session_id, 'Got a session' );
    is( status_of("session-id: $session_id"), 200, 'Session works before logout' );

    my ( $head, $body ) = logout("session-id: $session_id");
    like( $head, qr{^HTTP/\S+ 200}, 'Logout returns 200' );
    is( decode_json( $body )->{msg}, 'Successful', 'Logout message' );
    is( decode_json( $body )->{sessions_deleted}, 1, 'One session deleted' );
    like( $head, qr/^Set-Cookie: session_id=;[^\n]*expires=/mi, 'session_id cookie is expired' );
    like( $head, qr/^Set-Cookie: session_id=;[^\n]*HttpOnly/mi, 'Expired cookie keeps HttpOnly' );

    is( status_of("session-id: $session_id"), 401, 'Session is gone after logout' );
};

subtest 'Logout by session_id cookie (OAuth2/Telegram login)' => sub {
    my $session_id = login();
    is( status_of("Cookie: session_id=$session_id"), 200, 'Cookie session works before logout' );

    my ( $head ) = logout("Cookie: session_id=$session_id");
    like( $head, qr{^HTTP/\S+ 200}, 'Logout returns 200' );

    is( status_of("Cookie: session_id=$session_id"), 401, 'Cookie session is gone after logout' );
};

subtest 'Logout keeps other sessions of the user' => sub {
    my $first  = login();
    my $second = login();

    logout("session-id: $first");
    is( status_of("session-id: $first"), 401, 'Logged out session is gone' );
    is( status_of("session-id: $second"), 200, 'Other session still works' );

    logout("session-id: $second");
};

subtest 'Stale cookie of another user is not deleted, only expired' => sub {
    my $login = sprintf( 'logout-%d', time );
    my $user_id = decode_json( qx(curl -s -H "Content-Type: application/json" -d '{"login":"$login","password":"pass123"}' -X PUT http://api/shm/v1/user) )->{data}->[0]->{user_id};
    my $other = decode_json( qx(curl -s -H "Content-Type: application/json" -d '{"login":"$login","password":"pass123"}' -X POST http://api/shm/v1/user/auth) )->{id};
    ok( $other, 'Second user has a session' );

    my $admin = login();
    my ( $head, $body ) = logout( "session-id: $admin", "Cookie: session_id=$other" );
    like( $head, qr{^HTTP/\S+ 200}, 'Logout returns 200' );
    is( decode_json( $body )->{sessions_deleted}, 1, 'Only the own session deleted' );
    like( $head, qr/^Set-Cookie: session_id=;/mi, 'Cookie is expired anyway' );

    is( status_of("session-id: $admin"), 401, 'Own session is gone' );
    is( status_of("session-id: $other"), 200, 'Session of the other user survives' );

    is( delete_user( $user_id ), 200, 'Test user removed' );
};

subtest 'Logout without a session is rejected' => sub {
    my ( $head ) = logout();
    like( $head, qr{^HTTP/\S+ 401}, 'Unauthenticated logout returns 401' );
};

done_testing();

exit 0;
