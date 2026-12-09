use v5.14;
use warnings;

use Test::More;
use HTTP::Response;
use Core::Transport::Telegram;

{
    package Local::TelegramStatus;
    use parent -norequire, 'Core::Transport::Telegram';

    sub user { return $_[0] }
    sub profile_name { return 'test_bot' }
    sub set_settings { $_[0]->{settings} = $_[1] }
}

for my $case (
    [ 400, '{"description":"Bad Request: USER_IS_BLOCKED"}', 'kicked' ],
    [ 400, 'USER_IS_BLOCKED', 'kicked' ],
    [ 403, '{"description":"USER_IS_BLOCKED"}', 'kicked' ],
    [ 403, '{"description":"Forbidden: bot was blocked by the user"}', 'kicked' ],
    [ 403, '{"description":"Forbidden: user is deactivated"}', 'kicked' ],
    [ 400, '{"description":"Bad Request: YOU_BLOCKED_USER"}', 'member' ],
    [ 400, '{"description":"Bad Request: chat not found"}', 'chat_not_found' ],
    [ 400, '{"description":"Invalid text USER_IS_BLOCKED"}', 'member' ],
) {
    my ( $code, $body, $expected ) = @$case;
    my $transport = bless {
        settings => { telegram => { test_bot => { status => 'member' } } },
    }, 'Local::TelegramStatus';

    my $response = HTTP::Response->new( $code );
    $response->content( $body );
    $transport->set_profile_status_by_error( $response );

    is( $transport->{settings}->{telegram}->{test_bot}->{status}, $expected, "$code $body" );
}

done_testing();
