use v5.14;

use Test::More;
use Test::MockTime;
use Test::Deep;
use Core::Billing;
use POSIX qw(tzset);

$ENV{SHM_TEST} = 1;

use Core::System::ServiceManager qw( get_service );
use Core::Utils qw(now);
use SHM;
my $user = SHM->new( user_id => 40092 );

$ENV{TZ} = 'Europe/London'; #UTC+0
tzset;

# Количество (qnt) в списании: total = cost * qnt. Возврат, неполный период,
# добавление дней за деньги и пересчёт должны считать цену за всё количество.

sub new_service {
    return get_service('service')->add(
        name => 'test qnt',
        cost => 900,
        category => 'test',
        no_discount => 1,
        @_,
    );
}

subtest 'money_back: used part is charged for all qnt' => sub {
    Test::MockTime::set_fixed_time('2019-04-01T00:00:00Z');
    $user->set( balance => 10000, bonus => 0, credit => 0, discount => 0 );

    my $us = create_service( service_id => new_service()->id, qnt => 4 );
    my $wd = $us->withdraw;
    is( $wd->get_qnt, 4, 'qnt' );
    is( $wd->get_total, 3600, 'total = cost * qnt' );
    is( $user->get_balance, 10000 - 3600, 'balance after create' );

    Test::MockTime::set_fixed_time('2019-04-03T00:00:00Z');
    $us->set( expire => now );
    money_back( $us );

    # 2 дня из 30: 60 за одну единицу (см. money_back.t), 240 за четыре
    is( $wd->get_total, 240, 'used part for 4 units' );
    is( $user->get_balance, 10000 - 240, 'refund of the unused part for 4 units' );
};

subtest 'add_period_by_money: period is priced for all qnt' => sub {
    Test::MockTime::set_fixed_time('2019-04-01T00:00:00Z');
    $user->set( balance => 10000, bonus => 0, credit => 0, discount => 0 );

    my $us = create_service( service_id => new_service()->id, qnt => 4 );
    my $wd = $us->withdraw;

    # для одной единицы 450 дают 15 дней (см. us_add_period.t), для четырёх — в 4 раза меньше
    is( $us->add_period_by_money( 450 ), 1, 'add_period_by_money' );
    is( $wd->get_total, 3600 + 450, 'total' );
    cmp_ok( $wd->get_months, '<', 1.05, 'no more than 4 days added for 450 at 3600 per month' );
    cmp_ok( $wd->get_months, '>', 1.02, 'about 3 days added' );
    note 'months = ' . $wd->get_months . ', expire = ' . $us->get_expire;
};

subtest 'partial period on prolongation: period is priced for all qnt' => sub {
    Test::MockTime::set_fixed_time('2019-04-01T00:00:00Z');
    $user->set( balance => 3600, bonus => 0, credit => 0, discount => 0 );

    my $service = new_service( config => { allow_partial_period => 1 } );
    my $us = create_service( service_id => $service->id, qnt => 4 );
    is( $us->get_status, 'ACTIVE', 'paid' );
    is( $user->get_balance, 0, 'balance after create' );

    Test::MockTime::set_fixed_time('2019-05-02T00:00:00Z');
    $user->set( balance => 1800 );
    Core::Billing::process_service_recursive( $us, 'PROLONGATE' );

    my $wd = $us->withdraw;
    is( $wd->get_qnt, 4, 'qnt kept on prolongation' );
    is( $wd->get_total, 1800, 'all money is used' );
    # 1800 при цене 3600 за месяц — половина месяца, а не два месяца
    cmp_ok( $wd->get_months, '<', 1, 'less than a month for half of the price' );
    note 'months = ' . $wd->get_months . ', expire = ' . $us->get_expire;
};

subtest 'api_set: change qnt of a paid withdraw' => sub {
    Test::MockTime::set_fixed_time('2019-04-01T00:00:00Z');
    $user->set( balance => 200, bonus => 0, credit => 0, discount => 0 );
    $user->set_bonus( bonus => 100, comment => { comment => 'test qnt' } );

    my $service = new_service( cost => 100 );
    my $us = create_service( service_id => $service->id, qnt => 3 );
    my $wd = $us->withdraw;
    is( $us->get_status, 'ACTIVE', 'paid' );
    is( $wd->get_total, 200, 'paid by money' );
    is( $wd->get_bonus, 100, 'paid by bonus' );
    is( $user->get_balance, 0, 'balance' );
    my $end_date = $wd->get_end_date;

    $wd->api_set( admin => 1, user_service_id => $us->id, service_id => $service->id, qnt => 4 );
    $wd->reload;
    is( $wd->get_total, 300, 'new total by money' );
    is( $user->get_balance, -100, 'difference for one more unit is charged' );
    is( $us->get_expire, $end_date, 'expire is not changed' );

    # клиенту добавили 7 дней к сроку услуги, затем снова меняем количество
    my $gift = '2019-05-08 01:01:59';
    $us->set( expire => $gift );
    $wd->api_set( admin => 1, user_service_id => $us->id, service_id => $service->id, qnt => 3 );
    $wd->reload;
    is( $wd->get_total, 200, 'total back' );
    is( $user->get_balance, 0, 'difference is returned' );
    is( $us->get_expire, $gift, 'added days are kept' );
};

subtest 'recalc: qnt of an unpaid withdraw is kept' => sub {
    Test::MockTime::set_fixed_time('2019-04-01T00:00:00Z');
    $user->set( balance => 0, bonus => 0, credit => 0, discount => 0 );

    my $service = new_service( cost => 100, no_discount => 0 );
    my $us = create_service( service_id => $service->id, qnt => 3 );
    is( $us->get_status, 'NOT PAID', 'not paid' );
    is( $us->wd->get_total, 300, 'total' );

    $user->set( discount => 20 );
    $us->recalc();
    is( $us->wd->get_qnt, 3, 'qnt kept' );
    is( $us->wd->get_total, 240, 'total with discount for 3 units' );
    $user->set( discount => 0 );
};

done_testing();
