use v5.14;

use Test::More;

use Core::Const;
use Core::Billing;
use Core::System::ServiceManager qw( get_service );

$ENV{SHM_TEST} = 1;

use SHM;
my $user = SHM->new( user_id => 40092 );

$user->set( balance => 1000, credit => 0, bonus => 0, can_overdraft => 0 );

subtest 'Balance was spent by a parallel request' => sub {
    is( $user->get_balance, 1000, 'Balance is cached in the object' );

    # Параллельный запрос потратил деньги: в базе баланс уже другой, а объект об этом не знает
    $user->do( 'UPDATE users SET balance=0 WHERE user_id=?', $user->id );
    is( $user->get_balance, 1000, 'Cached balance is stale' );

    my $us = create_service( service_id => 1, cost => 1000, months => 1 );

    is( $us->get_status, STATUS_WAIT_FOR_PAY, 'Service is not paid' );
    is( $user->reload->{balance}, 0, 'Balance is not negative' );
};

subtest 'Withdraw was paid by a parallel request' => sub {
    my $us = create_service( service_id => 1, cost => 1000, months => 1 );
    my $wd = $us->withdraw;
    is( $wd->get_withdraw_date, undef, 'Withdraw is not paid' );

    $wd->do( 'UPDATE withdraw_history SET withdraw_date=NOW() WHERE withdraw_id=?', $wd->id );
    $user->set( balance => 1000 );

    is( Core::Billing::is_pay( $us ), 1, 'Already paid' );
    is( $user->reload->{balance}, 1000, 'Not charged twice' );
};

done_testing();
