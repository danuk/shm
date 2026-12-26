use v5.14;
use utf8;

use Test::More;

use Core::Utils qw/
    decode_json
    encode_json
/;
use Core::System::ServiceManager qw( get_service );
use SHM;

my $user = SHM->new( user_id => 40092 );
my $balance_before = $user->balance;
my $stats = get_service('statistics');

# Своя платёжная система — своя строка счётчика, другие тесты её не меняют.
my $pay_system = "dry$$" . time;

my $pay = sub {
    my %extra = @_;
    my $data = encode_json({ user_id => 40092, pay_system_id => $pay_system, money => 5, %extra });
    my $ret = qx(
        curl -s \\
        -H "Content-Type: application/json" \\
        -H "test: 1" \\
        -H "login: admin" \\
        -H "password: admin" \\
        -X PUT \\
        -d '$data' \\
        http://api/shm/v1/admin/user/payment
    );
    return decode_json( $ret );
};
my $one = sub { ( $stats->dbh->selectrow_array( @_ ) )[0] // 0 };
my $payments = sub { $one->( 'SELECT COUNT(*) FROM pays_history WHERE pay_system_id = ?', undef, $pay_system ) };
my $counter  = sub { $one->( 'SELECT SUM(`count`) FROM statistics WHERE `kind` = ? AND `field` = ?',
    undef, 'pay', "money:in:pay_system_id=$pay_system" ) };

is $pay->( dry_run => 1 )->{status}, 200, 'пробный запуск выполнен';
is $payments->(), 0, 'платёж не создан';
is $counter->(), 0, 'статистика не изменилась';

# Процесс API обслуживает много запросов: признак не должен остаться на следующий.
for my $n ( 1 .. 3 ) {
    is $pay->()->{status}, 200, "обычный запрос $n выполнен";
}
is $payments->(), 3, 'платежи созданы';
is $counter->(), 3, 'обычные запросы учтены';

# The API has committed the payments: remove them with their spool tasks and counters.
$user->pays->_delete( where => { pay_system_id => $pay_system } );
$user->srv('spool')->_delete( where => { user_id => $user->id } );
$user->set( balance => $balance_before );
$user->commit();
$stats->dbh->do( 'DELETE FROM statistics WHERE `kind` = ? AND `field` = ?',
    undef, 'pay', "money:in:pay_system_id=$pay_system" );

done_testing();
