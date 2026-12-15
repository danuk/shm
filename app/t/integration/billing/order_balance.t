use v5.14;
use Test::More;
use SHM qw( get_service );
use Core::Billing;
use Core::Const;

$ENV{SHM_TEST} = 1;
my $user = SHM->new( user_id => 108 );
my $service = get_service('service')->add(
    name => 'Order balance',
    category => 'test',
    allow_to_order => 1,
    cost => 100,
    period => 1,
);
my $us = get_service('us');
my $report = get_service('report');
my $dbh = $user->dbh;
my $id = $user->id;
my $service_id = $service->id;

# Another connection owns the profile before the order starts.
my $other = $user->dbh_new( AutoCommit => 0 );
my ( $locked ) = $other->selectrow_array(
    'SELECT user_id FROM users WHERE user_id = ? FOR UPDATE', undef, $id
);
is( $locked, $id, 'second connection holds the profile' );
my ( $order, $checked_eligibility );
{
    no warnings 'redefine';
    local *Core::Service::price_list_check_allow_to_order = sub {
        $checked_eligibility = 1;
        return 0;
    };
    $order = $us->create_for_api_safe( service_id => $service_id );
}
ok( !$checked_eligibility, 'owner locked before checking eligibility' );
ok( !$order, 'busy order does not return a service' );
is( $report->status, 408, 'busy user reported as a timeout' );
ok( !$report->is_success, 'order reports an error' );
for my $table ( qw( user_services withdraw_history ) ) {
    my ( $rows ) = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM $table WHERE user_id = ? AND service_id = ?", undef, $id, $service_id
    );
    is( $rows, 0, "busy order leaves no rows in $table" );
}
$other->rollback;
# Crediting bonuses must lock the owner before updating shared statistics.
{
    my $add = $user->bonus->can('add');
    local *Core::Bonus::add = sub {
        my ( $free ) = $other->selectrow_array(
            'SELECT user_id FROM users WHERE user_id = ? FOR UPDATE SKIP LOCKED', undef, $id
        );
        $other->rollback;
        ok( !$free, 'owner locked before recording the credit' );
        return $add->( @_ );
    };
    my $before = $user->get_bonus;
    ok( $user->set_bonus( bonus => 50 ), 'credit recorded' );
    is( $user->get_bonus, $before + 50, 'credit applied once' );
}
$other->disconnect;
$report->errors;
$report->status( 200 );

# An earlier renewal spent the cached funds before we could lock the profile.
$user->set( balance => 0, bonus => 0, credit => 0, discount => 0, can_overdraft => 0 );
for my $field ( qw( balance bonus ) ) {
    $user->res->{$field} = 100;
    my $order = create_service( service_id => $service_id );
    is( $order->get_status, STATUS_WAIT_FOR_PAY, "stale $field cannot pay for an order" );
    ok( $order->withdraw->unpaid, 'withdrawal still unpaid' );
    my ( $actual ) = $dbh->selectrow_array( "SELECT $field FROM users WHERE user_id = ?", undef, $id );
    cmp_ok( $actual, '==', 0, "$field unchanged in database" );
    $user->set( balance => 0, bonus => 0 );
}
$user->set( balance => 50, bonus => 50 );
$order = $us->create_for_api_safe( service_id => $service_id );
is( $order->{status}, STATUS_ACTIVE, 'mixed payment succeeds' );
is( $user->get_balance, 0, 'spent only available money' );
is( $user->get_bonus, 0, 'spent only available bonus' );

{
    my $config = get_service('config')->local;
    local $config->{authenticated_user_id} = 1;
    local $config->{user_id} = 1;
    my $parent = get_service('service')->add(
        name => 'Admin order',
        category => 'test',
        cost => 100,
        period => 1,
        children => [ { service_id => $service_id } ],
    );
    $service->set( pay_always => 1 );
    $user->set( balance => 200 );
    my $created = create_service( user_id => $id, service_id => $parent->id );
    is( $created->get_user_id, $id, 'admin order belongs to the locked user' );
    my ( $owner ) = $dbh->selectrow_array(
        'SELECT user_id FROM user_services WHERE parent = ?', undef, $created->id
    );
    is( $owner, $id, 'child service belongs to the same user' );
    is( $user->get_balance, 0, 'parent and child paid from owner balance' );
    my $existing = get_service('us')->create(
        user_id => $id, service_id => $parent->id, check_exists => 1,
    );
    is( $existing->id, $created->id, 'admin checks existing services of the locked owner' );
    is( get_service('user')->id, 1, 'admin context restored' );
}

done_testing();
