use v5.14;
use Test::More;
use Core::Utils qw( decode_json );

for my $suffix ('', '/verify') {
    my $response = decode_json( qx(
        curl -s -X POST -H "Content-Type: application/json" \\
            -d '{"email":"invalid","code":"012345","password":"Password1!"}' \\
            "http://api/shm/v1/user/passwd/reset/code$suffix"
    ) );
    is( $response->{status}, 400, 'public recovery route validates input without authorization' );
    like( $response->{error}, qr/email/i, 'validates email before dispatching recovery' );
}

for my $case (
    { code => '12345', password => 'Password1!', field => 'code' },
    { code => '012345', password => 'short', field => 'password' },
) {
    my $response = decode_json( qx(
        curl -s -X POST -H "Content-Type: application/json" \\
            -d '{"email":"person\@example.com","code":"$case->{code}","password":"$case->{password}"}' \\
            "http://api/shm/v1/user/passwd/reset/code/verify"
    ) );
    is( $response->{status}, 400, 'rejects invalid confirmation input' );
    like( $response->{error}, qr/$case->{field}/i, 'validates confirmation before dispatching' );
}

done_testing();
