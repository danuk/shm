use v5.14;
use Test::More;
use SHM qw( get_service );
use Core::Billing;
use Core::Const;

$ENV{SHM_TEST} = 1;
my $user = SHM->new( user_id => 108 );
my ( $old, $next ) = map {
    get_service('service')->add(
        name => "Payment $_", category => 'test',
        cost => 100, period => 1, allow_to_order => 1,
    );
} 1..2;
my $report = get_service('report');
$user->set( balance => 0, bonus => 0, credit => 0, discount => 0, can_overdraft => 0 );

for my $method ( qw( change activate_force recalc touch_api ) ) {
    subtest $method => sub {
        my $us = create_service( service_id => $old->id );
        $us->set( status => STATUS_BLOCK, auto_bill => 0, expire => '2020-01-01 00:00:00' );
        my $wd = $us->withdraw;
        my @args = $method eq 'change' ? ( service_id => $next->id ) :
                   $method eq 'activate_force' ? ( auto_bill => 1 ) : ();
        {
            local *Core::User::lock = sub { 0 };
            $us->$method( @args );
            is( $report->status, 408, 'busy profile reported' );
            is( $us->get_service_id, $old->id, 'tariff unchanged' );
            is( $us->get_auto_bill, 0, 'auto billing unchanged' );
            ok( $wd->unpaid, 'withdrawal still unpaid' );
            is( $us->get_status, STATUS_BLOCK, 'status unchanged' );
        }
        $report->errors;
        $report->status( 200 );

        # Another service has spent the cached funds.
        $user->res->{balance} = 50;
        $user->res->{bonus} = 50;
        $us->$method( @args );
        if ( $method eq 'activate_force' ) {
            is( $us->get_auto_bill, 1, 'activation was attempted' );
            like( join(' ', @{ $report->errors }), qr/Not enough money/, 'insufficient funds reported' );
        } else {
            ok( $report->is_success, 'no technical failure after retry' );
        }
        is( $us->get_service_id, $next->id, 'tariff switched' ) if $method eq 'change';
        ok( $us->withdraw->unpaid, 'cannot pay with stale funds' );
        is( $us->get_status, STATUS_BLOCK, 'service not activated' );
        my ( $balance, $bonus ) = $user->dbh->selectrow_array(
            'SELECT balance, bonus FROM users WHERE user_id = ?', undef, $user->id
        );
        cmp_ok( $balance, '==', 0, 'no cash overdraft' );
        cmp_ok( $bonus, '==', 0, 'no bonus overdraft' );
        $report->errors;
        $report->status( 200 );
        $user->set( balance => 0, bonus => 0 );
    };
}

my $us = create_service( service_id => $old->id );
$us->set( status => STATUS_BLOCK, auto_bill => 0, expire => '2020-01-01 00:00:00' );
$user->set( balance => 50, bonus => 50 );
$us->activate_force( auto_bill => 1 );
is( $us->get_status, STATUS_ACTIVE, 'forced activation succeeds with funds' );
is( $user->get_balance, 0, 'balance spent' );
is( $user->get_bonus, 0, 'bonus spent' );
my $wd = $us->withdraw;
my $paid = $user->dbh->selectrow_hashref(
    'SELECT * FROM withdraw_history WHERE withdraw_id = ?', undef, $wd->id
);
$wd->res->{withdraw_date} = undef;
$user->set( balance => 100, discount => 50 );
$us->recalc;
ok( $wd->paid, 'recalculation refreshes a paid withdrawal' );
is_deeply( $user->dbh->selectrow_hashref(
    'SELECT * FROM withdraw_history WHERE withdraw_id = ?', undef, $wd->id
), $paid, 'paid withdrawal preserved' );
is( $user->get_balance, 100, 'no second debit' );

$user->set( balance => 0, discount => 0 );
my $unpaid = create_service( service_id => $old->id );
my $withdraw = $unpaid->withdraw;
{
    local *Core::User::lock = sub { 0 };
    $withdraw->api_set( service_id => $old->id, user_service_id => $unpaid->id, cost => 80, months => 1 );
    is( $report->status, 408, 'busy owner prevents an edit before writing' );
    $withdraw->reload;
    cmp_ok( $withdraw->get_cost, '==', 100, 'amount unchanged after refused edit' );
    $us->block_force( auto_bill => 0 );
    is( $us->get_auto_bill, 1, 'busy owner prevents an overlapping stop' );
    $us->delete_force;
    $us->reload;
    is( $us->get_status, STATUS_ACTIVE, 'busy owner prevents deletion' );
    is( $user->get_balance, 0, 'no refund on failed deletion' );
}

subtest 'busy component defers payment of the whole bundle' => sub {
    $report->errors;
    $report->status( 200 );
    $user->set( balance => 0, bonus => 0, discount => 0 );
    my $part = get_service('service')->add(
        name => 'Paid component', category => 'component', pay_always => 1,
        cost => 40, period => 1,
    );
    my $bundle = get_service('service')->add(
        name => 'Bundle', category => 'bundle', is_composite => 1,
        cost => 60, period => 1, children => [ { service_id => $part->id } ],
    );
    my $parent = create_service( service_id => $bundle->id );
    my ( $child ) = @{ $parent->children };
    $user->set( balance => 100 );
    {
        my $lock = $parent->can('lock');
        local *Core::USObject::lock = sub { $_[0]->id == $child->id ? 0 : $lock->( @_ ) };
        ok( !$parent->touch, 'cannot start while a child is busy' );
        is( $user->get_balance, 100, 'no partial payment' );
        ok( $parent->withdraw->unpaid, 'parent still unpaid' );
        ok( $child->withdraw->unpaid, 'child still unpaid' );
    }
    $report->errors;
    $report->status( 200 );
    $parent->touch;
    is( $user->get_balance, 0, 'paid exactly once on retry' );
    is( $parent->get_status, STATUS_ACTIVE, 'parent active' );
    is( $user->us( $child->id )->get_status, STATUS_ACTIVE, 'child active' );
};

subtest 'API edit pays the updated amount' => sub {
    $user->set( balance => 0, bonus => 0, discount => 0 );
    my $pending = create_service( service_id => $old->id );
    my $item = get_service('Withdraw')->id( $pending->get_withdraw_id );
    $user->set( balance => 80 );
    $item->api_set( service_id => $old->id, user_service_id => $pending->id, cost => 80, months => 1 );
    is( $pending->get_status, STATUS_ACTIVE, 'edited service activated' );
    is( $user->get_balance, 0, 'charged the new price' );
    ok( $pending->withdraw->paid, 'withdrawal paid' );
};

subtest 'busy prepaid period' => sub {
    $user->set( balance => 100 );
    my $paid = create_service( service_id => $old->id );
    my $before = $paid->get_withdraw_id;
    $paid->set( expire => '2020-01-01 00:00:00' );
    my ( $next, $later ) = map { $paid->withdraw->add( service_id => $old->id, user_service_id => $paid->id,
        cost => 100, total => 100, months => 1, withdraw_date => '2019-12-01 00:00:00' ) } 1..2;
    ok( $next, 'next period exists' );
    my $lock = $paid->withdraw->can('lock');
    my $busy = $next;
    local *Core::Withdraw::lock = sub { $_[0]->id == $busy ? 0 : $lock->( @_ ) };
    ok( !$paid->touch, 'retry before switching to locked period' );
    is( $paid->get_withdraw_id, $before, 'current period unchanged' );
    $report->errors;
    $report->status( 200 );
    $busy = $later;
    ok( $paid->touch, 'a lock on a later period does not block this one' );
    is( $paid->get_withdraw_id, $next, 'switched to the closest prepaid period' );
};

subtest 'invalid withdrawal does not trigger a retry or debit' => sub {
    $user->set( balance => 0, bonus => 0 );
    my ( $left, $right ) = map { create_service( service_id => $old->id ) } 1..2;
    $left->set( withdraw_id => $right->get_withdraw_id );
    $user->set( balance => 100 );
    ok( !$left->touch, 'reject a withdrawal belonging to another service' );
    isnt( $report->status, 408, 'invalid reference is not a lock timeout' );
    is( $user->get_balance, 100, 'no debit' );
    ok( $right->withdraw->unpaid, 'referenced withdrawal untouched' );
};

done_testing();
