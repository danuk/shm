use v5.14;
use utf8;
use warnings;
use Test::More;
use Router::Simple;
use Scalar::Util qw(weaken);

binmode Test::More->builder->output, ':utf8';
binmode Test::More->builder->failure_output, ':utf8';

my @tables;
my $match = \&Router::Simple::match;

{
    # Проверяем маршруты до обращения к базе.
    no warnings 'redefine';
    local *Router::Simple::match = sub {
        my ($router) = @_;
        my $route = $match->($router, 'GET:/swagger.json');
        push @tables, $route->{args}{routes};
        ok( $tables[-1]{'/healthcheck'}, 'Таблица доступна во время запроса' );
        weaken($tables[-1]);
        die "STOP\n";
    };

    # FastCGI заново загружает скрипт при каждом запросе.
    local $ENV{REQUEST_METHOD} = 'GET';
    local $ENV{PATH_INFO} = '/healthcheck';
    for (1..3) {
        do '/app/public_html/shm/v1.cgi';
        die($@ || $!) unless $@ eq "STOP\n";
    }
}

is( scalar @tables, 3, 'Обработаны три запроса' );
ok( !defined $tables[0] && !defined $tables[1], 'Таблицы прошлых запросов освобождены' );
done_testing();
