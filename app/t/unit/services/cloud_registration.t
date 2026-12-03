use v5.14;
use Test::More;
use Core::Cloud;

{
    package Test::CloudRegistrationResponse;
    sub is_success { 1 }
    sub json_content { $_[0]->{answer} }
}

my $cloud = bless {}, 'Core::Cloud';
my ($answer, $request, $saved_basic, $saved_token);

no warnings 'redefine';
local *Core::Cloud::http = sub {
    shift;
    $request = { @_ };
    return bless { answer => $answer }, 'Test::CloudRegistrationResponse';
};
local *Core::Cloud::save_auth_basic = sub { shift; $saved_basic = { @_ } };
local *Core::Cloud::save_auth_token = sub { shift; $saved_token = { @_ } };

for my $mode (qw(code link)) {
    subtest "pending $mode verification is forwarded without authentication" => sub {
        my $details = {
            email_validation_required => 1,
            email_validation => $mode,
            email => 'user@example.com',
        };
        $answer = $mode eq 'code' ? $details : { data => [$details] };
        ($saved_basic, $saved_token) = ();

        my $result = $cloud->reg( login => 'user@example.com', password => 'password' );
        is_deeply( $result, $details, 'returns verification information' );
        ok( !defined $saved_basic && !defined $saved_token, 'does not save authentication while pending' );
    };
}

subtest 'confirmation forwards code and saves authentication after success' => sub {
    $answer = { email_validation_required => 0, token => 'test-token' };
    ($saved_basic, $saved_token) = ();
    my $result = $cloud->reg( login => 'user@example.com', password => 'password', code => '123456' );
    is( $request->{content}->{code}, '123456', 'forwards confirmation code' );
    is_deeply( $result, { successful => 1 }, 'returns successful registration' );
    is_deeply( $saved_token, { token => 'test-token' }, 'saves the returned token' );
    ok( !defined $saved_basic, 'does not save basic credentials when a token is returned' );
};

subtest 'registration without verification preserves existing behavior' => sub {
    $answer = {};
    ($saved_basic, $saved_token) = ();
    my $result = $cloud->reg( login => 'user@example.com', password => 'password' );
    is_deeply( $result, { successful => 1 }, 'returns successful registration' );
    is_deeply( $saved_basic, { login => 'user@example.com', password => 'password' }, 'saves basic credentials' );
};

done_testing();
