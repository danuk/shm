use v5.14;
use Test::More;
use JSON ();
use SHM qw( get_service );
use Core::Billing;
use Core::Const;
use Core::SpoolQueue;
use Core::SpoolHistory;

$ENV{SHM_TEST} = 1;
my $user = SHM->new( user_id => 1 );
$user->set( balance => 300, bonus => 0, credit => 0, discount => 0, can_overdraft => 0 );
my $service = get_service('service')->add(
    name => 'Renewal order',
    category => 'test',
    cost => 100,
    period => 1,
);
my ( $first, $middle, $last ) = map { create_service( service_id => $service->id ) } 1..3;
$first->set( expire => '2020-01-02 00:00:00' );
$middle->set( expire => '2020-01-02 00:00:00' );
$last->set( expire => '2020-01-01 00:00:00' );
$user->set( bonus => 100 );

my $jobs = get_service('Jobs');
my $spool = get_service('spool');
my $services = get_service('UserService');

# Keep the queue and history in the test transaction.
local *Core::SpoolQueue::dbh = sub { $user->dbh };
local *Core::SpoolHistory::dbh = sub { $user->dbh };
my $info;
{
    no warnings 'redefine';
    my %ids = map { $_->id => 1 } ( $first, $middle, $last );
    my $expired = $services->can('list_expired_services');
    local *Core::UserService::list_expired_services = sub {
        grep { $ids{ $_->{user_service_id} } } $expired->( shift );
    };
    ( my $status, $info ) = $jobs->job_prolongate( $spool->id(1) );
    is( $status, SUCCESS, 'enqueued expired services' );
}
my ( $one, $two, $three ) = map { $spool->id( $_->{id} ) } $spool->_list(
    where => { queue_id => $info->{queue_id} },
    order => [ id => 'ASC' ],
);
$two->set( status => TASK_PAUSED );

is( $one->settings->{user_service_id}, $first->id, 'smaller ID first even if it expired later' );
{
    local $three->event->{wait_for_user_tasks_since};
    ok( !$three->user_queue_delay, 'unmarked tasks run independently' );
    $three->event->{wait_for_user_tasks_since} = 'invalid';
    ok( !$three->user_queue_delay, 'ignore invalid start ID' );
    $three->event->{wait_for_user_tasks_since} = JSON::true;
    ok( !$three->user_queue_delay, 'a boolean is not a task ID' );
}
{
    local $three->res->{queue_id};
    ok( !$three->user_queue_delay, 'ordering applies only inside a queue' );
}
is( $three->event->{wait_for_user_tasks_since}, $one->id, 'wait across all earlier tasks for this user' );
is( $one->event->{wait_for_user_tasks_since}, undef, 'first task has no dependency' );
$one->set( status => TASK_STUCK );
ok( !$three->user_queue_delay, 'stuck and paused tasks do not block later tasks' );
$one->set( status => TASK_NEW );
my $queue = get_service('SpoolQueue', _id => $info->{queue_id} );
{
    local *Core::USObject::lock = sub { die 'later service was locked before its turn' };
    for ( 1..2 ) {
        my ( $retry ) = $spool->process_one( scalar $three->get );
        is( $retry->get_status, TASK_DELAYED, 'last task waits across a paused task' );
        is( $retry->get_delayed, 1, 'waiting does not increase the delay' );
    }
}
$queue->reload;
is( $queue->get_cnt_fail, 0, 'waiting is not a failure' );
is( $queue->get_cnt_delayed, 2, 'queue accounts for both waits' );
my ( $history ) = $user->dbh->selectrow_array(
    'SELECT COUNT(*) FROM spool_history WHERE spool_id = ? AND status = ?',
    undef, $three->id, TASK_DELAYED
);
is( $history, 2, 'both attempts recorded as delayed' );
is( $user->get_bonus, 100, 'no early withdrawal' );

# A rate-limited queue must not repeatedly spend its slots on waiting children.
$one->set( status => TASK_FAIL, delayed => 900, executed => Core::Utils::now() );
my ( $waiting ) = $spool->process_one( scalar $three->get );
cmp_ok( $waiting->get_delayed, '>=', 895, 'wait for the scheduled retry of the first service' );
$one->set( status => TASK_NEW, delayed => 0, executed => undef );

{
    local *Core::User::lock = sub { 0 };
    is( ( $jobs->job_prolongate_event( $one ) )[0], FAIL, 'renewal retries a locked user' );
    is( ( $services->activate_services )[0], FAIL, 'activation retries a locked user' );
}

my ( $done ) = $spool->process_one( scalar $one->get );
is( $done->get_status, TASK_SUCCESS, 'first renewal completes' );
is( $first->get_status, STATUS_ACTIVE, 'first service renewed' );
is( $user->get_bonus, 0, 'bonus spent once' );

# The next worker loaded this user before the first worker spent the bonus.
$user->res->{bonus} = 100;
( $done ) = $spool->process_one( scalar $three->get );
is( $done->get_status, TASK_SUCCESS, 'paused task does not block the queue' );
is( $last->get_status, STATUS_BLOCK, 'stale bonus cannot fund another renewal' );
is( $user->get_bonus, 0, 'user balance refreshed under lock' );
{
    local *Core::Withdraw::lock = sub { 0 };
    is( ( $jobs->job_prolongate_event( $three ) )[0], SKIP, 'stale renewal ignores busy withdrawal' );
    is( ( $jobs->job_prolongate_event( $two ) )[0], FAIL, 'current renewal retries busy withdrawal' );
}

$first->set( status => STATUS_BLOCK, expire => '2020-01-02 00:00:00' );
$user->set( balance => 100 );
{
    my $lock = $first->can('lock');
    local *Core::USObject::lock = sub { $_[0]->id == $first->id ? 0 : $lock->( @_ ) };
    is( ( $services->activate_services )[0], FAIL, 'activation waits for first service' );
    is( $user->get_balance, 100, 'later service cannot take the balance' );
}
is( ( $services->activate_services )[0], SUCCESS, 'activation retries in ID order' );
is( $first->get_status, STATUS_ACTIVE, 'first service activated' );
is( $last->get_status, STATUS_BLOCK, 'last service still blocked' );
is( $user->get_balance, 0, 'money spent once' );

$first->set( status => STATUS_BLOCK, expire => '2020-01-02 00:00:00' );
$first->withdraw->set( cost => 150, total => 150 );
$user->set( balance => 100 );
is( ( $services->activate_services )[0], SUCCESS, 'insufficient funds do not stop activation' );
is( $first->get_status, STATUS_BLOCK, 'first service too expensive' );
is( $last->get_status, STATUS_ACTIVE, 'later affordable service activated' );
is( $user->get_balance, 0, 'only the affordable service was paid' );

done_testing();
