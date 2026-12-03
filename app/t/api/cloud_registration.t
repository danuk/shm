use v5.14;
use Test::More;
use Core::Utils qw( decode_json );

my $json = decode_json( qx(
    curl -s -X PUT \\
        -H "Content-Type: application/json" \\
        -H "login: admin" -H "password: admin" \\
        -d '{"login":"user\@example.com","password":"password","code":"12345678901234567"}' \\
        "http://api/shm/v1/admin/cloud/user"
) );

is( $json->{status}, 400, 'invalid code is rejected before contacting cloud' );
is( $json->{error}, "Field 'code' must be at most 16 characters", 'proxy accepts and validates the code parameter' );

for my $method ('PUT', 'POST') {
    my $email_response = decode_json( qx(
        curl -s -X $method \\
            -H "Content-Type: application/json" \\
            -H "login: admin" -H "password: admin" \\
            -d '{"email":"invalid"}' \\
            "http://api/shm/v1/admin/cloud/user/email"
    ) );
    is( $email_response->{status}, 400, "$method rejects invalid email before contacting cloud" );
    like( $email_response->{error}, qr/email/i, "$method validates the email parameter" );
}

for my $prefix ('admin/cloud/user') {
    my $headers = '-H "login: admin" -H "password: admin"';
    for my $suffix ('', '/verify') {
        my $response = decode_json( qx(
            curl -s -X POST -H "Content-Type: application/json" $headers \\
                -d '{"email":"invalid","code":"012345","password":"Password1!"}' \\
                "http://api/shm/v1/$prefix/passwd/reset/code$suffix"
        ) );
        is( $response->{status}, 400, 'recovery route validates input without cloud authorization' );
        like( $response->{error}, qr/email/i, 'validates email before dispatching recovery' );
    }
    my $response = decode_json( qx(
        curl -s -X POST -H "Content-Type: application/json" $headers \\
            -d '{"email":"person\@example.com","code":"12345","password":"Password1!"}' \\
            "http://api/shm/v1/$prefix/passwd/reset/code/verify"
    ) );
    is( $response->{status}, 400, 'rejects a short reset code' );
    like( $response->{error}, qr/code/i, 'validates recovery code before dispatching' );
    $response = decode_json( qx(
        curl -s -X POST -H "Content-Type: application/json" $headers \\
            -d '{"email":"person\@example.com","code":"012345","password":"short"}' \\
            "http://api/shm/v1/$prefix/passwd/reset/code/verify"
    ) );
    is( $response->{status}, 400, 'rejects a short new password' );
    like( $response->{error}, qr/password/i, 'validates password before dispatching' );
}

done_testing();
