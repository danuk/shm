use v5.14;
use warnings;
use utf8;
use open ':std', ':encoding(UTF-8)';

use Test::More;
use Test::Deep;
use HTTP::Request;
use HTTP::Response;
use Core::System::ServiceManager qw( get_service );
use Core::Transport::Telegram;
use Core::Utils;

{
    package Local::TelegramEdit;
    use parent -norequire, 'Core::Transport::Telegram';

    sub user { return $_[0] }
    sub set_settings { $_[0]->{settings} = $_[1] }
    sub profile_name { return 'test_bot' }
    sub telegram_server { return 'http://tg' }
    sub token { return 'TOKEN' }
    sub chat_id { return 100 }
    sub message { return $_[0]->{message} || {} }
    sub cmd { return '/menu' }
    sub template { return $_[0] }
    sub get_script { return $_[0]->{script} }
    sub response_from_cache { return $_[0]->{cached} }
    sub response {
        my $self = shift;
        $self->{response} = shift if @_;
        return $self->{response};
    }

    sub http_transport { return bless { tg => $_[0] }, 'Local::TelegramApi' }
}

# Вместо Telegram: отвечает по очереди заготовленными ответами и запоминает запросы
{
    package Local::TelegramApi;

    sub http {
        my ( $self, %args ) = @_;
        my $tg = $self->{tg};

        my ( $method ) = $args{url} =~ m{/([^/]+)$};
        push @{ $tg->{sent} }, [ $method, Core::Utils::decode_json( $args{content} ) ];

        my ( $code, $answer ) = @{ shift @{ $tg->{answers} } };
        my $response = HTTP::Response->new(
            $code, undef, [ 'Content-Type' => 'application/json' ], Core::Utils::encode_json( $answer ),
        );
        $response->request( HTTP::Request->new( POST => $args{url} ) );
        return $response;
    }
}

get_service('logger');

my %keyboard = ( inline_keyboard => [ [ { text => 'Меню', callback_data => '/menu' } ] ] );
my %rich = ( blocks => [ { type => 'paragraph', text => 'Привет' } ] );

sub ok_answer { return [ 200, { ok => 1, result => { message_id => shift } } ] }
sub error_answer {
    my ( $code, $description ) = @_;
    return [ $code, { ok => 0, error_code => $code, description => $description } ];
}

my $NOT_MODIFIED = 'Bad Request: message is not modified: specified new message content and reply markup are exactly the same';
my $NOT_FOUND = 'Bad Request: message to edit not found';

sub transport {
    my %args = @_;
    return bless {
        deny_answer_direct => 1,
        message => { message_id => 7 },
        sent => [],
        %args,
    }, 'Local::TelegramEdit';
}

# Оба способа вызова из шаблона: tg_api( method = {...} ) и JSON-ответ { "method": {...} }
sub call {
    my ( $tg, $way, $method, $data ) = @_;

    if ( $way eq 'tg_api' ) {
        $tg->tg_api( $method => $data );
        return $tg->response;
    }

    $tg->{script} = [ { $method => $data } ];
    return $tg->exec_template->[-1];
}

for my $way (qw( tg_api json )) {
    subtest "$way: sendRichMessage правит текущее сообщение" => sub {
        my $tg = transport( answers => [ ok_answer(7) ] );
        my $response = call( $tg, $way, sendRichMessage => {
            try_to_edit => 1,
            rich_message => \%rich,
            reply_markup => \%keyboard,
            disable_notification => 1,
            protect_content => 1,
            message_effect_id => '5',
        });

        cmp_deeply( $tg->{sent}, [
            [ editMessageText => { chat_id => 100, message_id => 7, rich_message => \%rich, reply_markup => \%keyboard } ],
        ], 'один запрос: без text, parse_mode и параметров отправки' );
        is( $response->{result}->{message_id}, 7, 'message_id в ответе' );
    };

    subtest "$way: sendRichMessage отправляет новое, если правка невозможна" => sub {
        my $tg = transport( answers => [ error_answer( 400, $NOT_FOUND ), ok_answer(8) ] );
        my $response = call( $tg, $way, sendRichMessage => {
            try_to_edit => 1,
            message_id => 5,
            rich_message => \%rich,
            reply_markup => \%keyboard,
            disable_notification => 1,
        });

        cmp_deeply( $tg->{sent}, [
            [ editMessageText => { chat_id => 100, message_id => 5, rich_message => \%rich, reply_markup => \%keyboard } ],
            [ sendRichMessage => { chat_id => 100, rich_message => \%rich, reply_markup => \%keyboard, disable_notification => 1 } ],
        ], 'правка по явному message_id, затем отправка с теми же данными' );
        is( $response->{result}->{message_id}, 8, 'в ответе новое сообщение' );
    };

    subtest "$way: sendMessage правит текущее сообщение" => sub {
        my $tg = transport( answers => [ ok_answer(7) ] );
        call( $tg, $way, sendMessage => { try_to_edit => 1, text => 'Привет', protect_content => 1 } );

        cmp_deeply( $tg->{sent}, [
            [ editMessageText => {
                chat_id => 100, message_id => 7, text => 'Привет', parse_mode => 'HTML', disable_web_page_preview => 'True',
            } ],
        ] );
    };

    for my $case ( [ sendMessage => { text => 'Привет' } ], [ sendRichMessage => { rich_message => \%rich } ] ) {
        my ( $method, $data ) = @$case;

        subtest "$way: $method, сообщение не изменилось" => sub {
            my $tg = transport( answers => [ error_answer( 400, $NOT_MODIFIED ) ] );
            my $response = call( $tg, $way, $method => { %$data, try_to_edit => 1 } );

            is( scalar @{ $tg->{sent} }, 1, 'новое сообщение не отправлено' );
            ok( $response->{ok}, 'ответ успешный' );
            is( $response->{result}->{message_id}, 7, 'message_id текущего сообщения' );
            is( $response->{result}->{chat}->{id}, 100, 'chat.id' );
        };

        for my $code ( 403, 429, 500 ) {
            subtest "$way: $method, ошибка $code не приводит к отправке" => sub {
                my $tg = transport( answers => [ error_answer( $code, 'error' ) ] );
                my $response = call( $tg, $way, $method => { %$data, try_to_edit => 1 } );

                is( scalar @{ $tg->{sent} }, 1, 'только правка' );
                is( $response->{error_code}, $code, 'ошибка видна в ответе' );
            };
        }

        subtest "$way: $method без try_to_edit" => sub {
            my $tg = transport( answers => [ ok_answer(9) ] );
            call( $tg, $way, $method => { %$data, disable_notification => 1 } );

            my %defaults = $method eq 'sendMessage' ? ( parse_mode => 'HTML', disable_web_page_preview => 'True' ) : ();
            cmp_deeply( $tg->{sent}, [ [ $method => { chat_id => 100, %$data, %defaults, disable_notification => 1 } ] ] );
        };

        subtest "$way: $method, править нечего" => sub {
            my $tg = transport( message => {}, answers => [ ok_answer(9) ] );
            call( $tg, $way, $method => { %$data, try_to_edit => 1 } );
            is_deeply( [ map { $_->[0] } @{ $tg->{sent} } ], [ $method ], 'сразу отправка' );
        };

        subtest "$way: $method, пустой message_id" => sub {
            my $tg = transport( answers => [ ok_answer(7) ] );
            call( $tg, $way, $method => { %$data, try_to_edit => 1, message_id => '' } );
            is( $tg->{sent}->[0]->[1]->{message_id}, 7, 'берется текущее сообщение' );
        };

        subtest "$way: $method вне диалога" => sub {
            my $tg = transport( message => {}, cached => { result => { message_id => 3 } }, answers => [ ok_answer(3) ] );
            call( $tg, $way, $method => { %$data, try_to_edit => 1 } );
            is( $tg->{sent}->[0]->[1]->{message_id}, 3, 'берется message_id прошлого ответа' );
        };
    }
}

done_testing();
