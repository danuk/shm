use v5.14;
use utf8;

use Test::More;
BEGIN { $INC{'shm.conf'} = 1 }
use Core::Config;
use Core::User::Captcha;
use Core::Utils qw(encode_base64url);
use Digest::SHA qw(hmac_sha1 sha256_hex);

subtest 'auth capabilities use API settings, not billing settings' => sub {
    my $service = bless {}, 'Core::Config';
    my %config = (
        api => {
            allow_user_auth => 0,
            allow_user_register => 0,
            allow_user_register_captcha => 1,
        },
        billing => {
            allow_user_auth_api => 1,
            allow_user_register_api => 1,
            allow_user_register_captcha => 0,
        },
    );
    no warnings 'redefine';
    local *Core::Config::data_by_name = sub { return $config{$_[1]} || {} };
    my $result = $service->api_data_by_auth;
    ok( !$result->{auth}{enabled}, 'auth uses API value' );
    ok( !$result->{register}{enabled}, 'registration uses API value' );
    ok( $result->{captcha}{enabled}, 'captcha uses API value' );

    $config{api} = {};
    $config{billing} = {
        allow_user_auth_api => 0,
        allow_user_register_api => 0,
        allow_user_register_captcha => 1,
    };
    $result = $service->api_data_by_auth;
    ok( $result->{auth}{enabled}, 'auth defaults do not read billing' );
    ok( $result->{register}{enabled}, 'registration defaults do not read billing' );
    ok( !$result->{captcha}{enabled}, 'captcha defaults do not read billing' );
};

subtest 'captcha uses the API secret' => sub {
    no warnings 'redefine';
    local *Core::User::Captcha::cfg = sub {
        return $_[0] eq 'api' ? { captcha_secret => 'api-secret' } : { captcha_secret => 'billing-secret' };
    };
    my $answer = 7;
    my $timestamp = time();
    my $hash = sha256_hex("$answer|api-secret");
    my $signature = hmac_sha1("$hash|$timestamp", 'api-secret');
    my $token = encode_base64url("$hash|$timestamp|$signature");
    ok( Core::User::Captcha::verify_captcha(undef, token => $token, answer => $answer), 'verifies token signed with API secret' );
};

done_testing();
