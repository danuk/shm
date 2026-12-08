use v5.14;
use utf8;

use Test::More;
use Data::Dumper;
use Core::Utils;

is( Core::Utils::days_in_months('2016-02'), 29, 'Test days_in_months 1' );
is( Core::Utils::days_in_months('2017-02'), 28, 'Test days_in_months 2' );
is( Core::Utils::days_in_months('2017-02-05 10:12:43'), 28, 'Test days_in_months 3' );

is_deeply( scalar Core::Utils::parse_date('2017-02-05 10:12:43'), {
    year => 2017,
    month => 2,
    day => 5,
    hour => 10,
    min => 12,
    sec => 43,
}, 'Test parse_date' );

is( Core::Utils::start_of_month('2017-01-15 15:14:13'),'2017-01-01 00:00:00','Test start start_of_month');
is( Core::Utils::start_of_month('2017-01-15'),'2017-01-01 00:00:00','Test start_of_month');
is( Core::Utils::end_of_month('2017-01-15'),'2017-01-31 23:59:59','Test end_of_month');
is( Core::Utils::end_of_month('2017-02-13'),'2017-02-28 23:59:59','Test end_of_month');

{
    local $ENV{REQUEST_METHOD} = 'POST';
    local $ENV{CONTENT_TYPE} = 'application/json';
    local $ENV{QUERY_STRING} = 'path=%D0%A2%D0%B5%D1%81%D1%82';
    my $body = '{"value":"ok"}';
    local $ENV{CONTENT_LENGTH} = length $body;
    open local *STDIN, '<', \$body or die $!;
    CGI::initialize_globals();
    my %params = Core::Utils::parse_args();
    is_deeply( \%params, { value => 'ok', path => 'Тест' }, 'decodes query parameters alongside a JSON body' );
    CGI::initialize_globals();
}

done_testing();
