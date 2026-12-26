use v5.14;

use Test::More;

$ENV{SHM_TEST} = 1;

use Core::System::ServiceManager qw( get_service );
use SHM;
my $user = SHM->new( user_id => 40092 );

my $stats = get_service('statistics');
my $kind  = "lock_test_$$";
my $count = sub {
    my ($n) = $stats->dbh->selectrow_array( 'SELECT `count` FROM statistics WHERE `kind` = ?', undef, $kind );
    return $n // 0;
};

ok( $stats->dbh->{AutoCommit}, 'счётчики пишутся вне транзакции операции' );
isnt( $stats->dbh, $user->dbh, 'у статистики отдельное соединение' );

$stats->add( $kind, 'money', 10 );
is( $count->(), 1, 'счётчик записан' );

$stats->add( $kind, 'money', 5 );
is( $count->(), 2, 'повторная запись увеличивает счётчик' );

my $local = get_service('config')->local;
$local->{dry_run} = 1;
$stats->add( $kind, 'money', 5 );
is( $count->(), 2, 'пробный запуск (dry_run) счётчик не меняет' );
delete $local->{dry_run};

# Вторая сессия меняет ту же строку, не дожидаясь commit первой.
my $other = $user->dbh->clone( { AutoCommit => 0, RaiseError => 0, PrintError => 0 } );
$other->do('SET SESSION innodb_lock_wait_timeout = 1');
ok( $other->do( 'UPDATE statistics SET `count` = `count` + 1 WHERE `kind` = ?', undef, $kind ),
    'строка не занята до конца операции' );
$other->rollback;
$other->disconnect;

$stats->dbh->do( 'DELETE FROM statistics WHERE `kind` = ?', undef, $kind );

done_testing();
