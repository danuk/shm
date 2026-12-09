use strict;
use warnings;

use v5.14;
use Test::More;
use Test::MockTime;
use Data::Dumper;
use Core::System::ServiceManager qw( get_service );
use Core::Const;

$ENV{SHM_TEST} = 1;

use SHM;
my $user = SHM->new( user_id => 40092 );

my $service = get_service('service')->add(
    name => 'test service 1',
    category => 'test-category-1',
    cost => 200,
    allow_to_order => 1,
);

my $service_next = get_service('service')->add(
    name => 'test service 2',
    category => 'test-category-1',
    cost => 100,
    allow_to_order => 1,
    next => 1,
);

my $service_partial = get_service('service')->add(
    name => 'test service partial',
    category => 'test-category-1',
    cost => 100,
    allow_to_order => 1,
    config => { allow_partial_period => 1 },
);

subtest 'Check WAIT_FOR_PAY -> WAIT_FOR_PAY' => sub {
    $user->set( balance => 10, credit => 0 );

    my $us = $service->reg(
        service_id => $service->id,
    );

    is ( $us->service_id, $service->id );
    is ( $us->status, STATUS_WAIT_FOR_PAY);
    is( $us->withdraw->total, $service->cost );
    is ( $us->get_next, 0 );

    $us->change( service_id => $service_next->id );

    is ( $us->service_id, $service_next->id );
    is ( $us->status, STATUS_WAIT_FOR_PAY);
    is( $us->withdraw->total, $service_next->cost );
    is ( $us->get_next, 1 );
};

subtest 'Check WAIT_FOR_PAY -> ACTIVE' => sub {
    $user->set( balance => 100, credit => 0 );

    my $us = $service->reg(
        service_id => $service->id,
    );

    is ( $us->service_id, $service->id );
    is ( $us->status, STATUS_WAIT_FOR_PAY);
    is( $us->withdraw->total, $service->cost );

    $us->change( service_id => $service_next->id );

    is ( $us->service_id, $service_next->id );
    is ( $us->status, STATUS_ACTIVE);
    is( $us->withdraw->total, $service_next->cost );
};

subtest 'Check ACTIVE -> BLOCK -> ACTIVE' => sub {
    $user->set( balance => 200, credit => 0 );

    my $us = $service->reg(
        service_id => $service->id,
    );

    is ( $us->service_id, $service->id );
    is ( $us->status, STATUS_ACTIVE);
    is( $us->withdraw->total, $service->cost );
    is ( $user->balance, 0 );

    $user->set( balance => -200, credit => 0 );
    $us->change( service_id => $service_next->id );

    is ( $us->service_id, $service_next->id );
    is ( $us->status, STATUS_BLOCK);
    is( $us->withdraw->total, $service_next->cost );
    is ( $user->balance, 0 );

    $user->set( balance => 200, credit => 0 );
    $us->change( service_id => $service->id );

    is ( $us->service_id, $service->id );
    is ( $us->status, STATUS_ACTIVE);
    is( $us->withdraw->total, $service->cost );
    is ( $user->balance, 0 );
};

subtest 'Check ACTIVE -> ACTIVE' => sub {
    $user->set( balance => 200, credit => 0 );

    my $us = $service->reg(
        service_id => $service->id,
    );

    is ( $us->service_id, $service->id );
    is ( $us->status, STATUS_ACTIVE);
    is( $us->withdraw->total, $service->cost );
    is ( $user->balance, 0 );

    $us->change( service_id => $service_next->id );

    is ( $us->service_id, $service_next->id );
    is ( $us->status, STATUS_ACTIVE);
    is( $us->withdraw->total, $service_next->cost );
    is ( $user->balance, 100 );
};

subtest 'Check WAIT_FOR_PAY -> ACTIVE with allow_partial_period' => sub {
    $user->set( balance => 50, credit => 0 );

    my $us = $service->reg(
        service_id => $service->id,
    );

    is( $us->service_id, $service->id );
    is( $us->status, STATUS_WAIT_FOR_PAY );

    $us->change( service_id => $service_partial->id, allow_partial_period => 1 );

    is( $us->service_id, $service_partial->id );
    is( $us->status, STATUS_ACTIVE );
    is( $us->withdraw->total, 50 );
    isnt( $us->withdraw->months, '0.0000' );
    is( $user->balance, 0 );
};

subtest 'Check BLOCK -> ACTIVE with allow_partial_period' => sub {
    $user->set( balance => 200, credit => 0 );

    my $us = $service->reg(
        service_id => $service->id,
    );

    is( $us->status, STATUS_ACTIVE );
    is( $user->balance, 0 );

    $user->set( balance => -200, credit => 0 );
    $us->change( service_id => $service_next->id );

    is( $us->service_id, $service_next->id );
    is( $us->status, STATUS_BLOCK );
    is( $us->withdraw->total, $service_next->cost );
    is( $user->balance, 0 );

    $user->set( balance => 50, credit => 0 );
    $us->change( service_id => $service_partial->id, allow_partial_period => 1 );

    is( $us->service_id, $service_partial->id );
    is( $us->status, STATUS_ACTIVE );
    is( $us->withdraw->total, 50 );
    isnt( $us->withdraw->months, '0.0000' );
    is( $user->balance, 0 );
};

subtest 'Check ACTIVE -> ACTIVE partial period with allow_partial_period' => sub {
    Test::MockTime::set_fixed_time('2019-10-01T00:00:00Z');

    my $partial_service = get_service('service')->add(
        name          => 'test partial period service',
        category      => 'test',
        cost          => 100,
        period        => 1,
        allow_to_order => 1,
        no_discount   => 1,
        config        => { allow_partial_period => 1 },
    );

    $user->set( balance => 100, credit => 0 );

    my $us = $partial_service->reg(
        service_id => $partial_service->id,
    );

    is( $us->status, STATUS_ACTIVE, 'Service is active after creation' );
    is( $user->balance, 0,          'Balance fully consumed after creation' );

    Test::MockTime::set_fixed_time('2019-11-02T00:00:00Z');
    $user->set( balance => 50, credit => 0 );

    $us->change( service_id => $partial_service->id, allow_partial_period => 1 );

    is( $us->status, STATUS_ACTIVE,             'Service stays active after partial renewal' );
    is( $us->withdraw->total, 50,               'Withdraw total equals available balance' );
    isnt( $us->withdraw->months, '0.0000',      'Withdraw has partial months' );
    is( $user->balance, 0,                      'Balance fully consumed after partial renewal' );

    Test::MockTime::restore_time();
};

subtest 'Skip allow-to-order checks when changing tariff' => sub {
    my $unavailable_service = get_service('service')->add(
        name          => 'test unavailable service',
        category      => 'test-category-1',
        cost          => 100,
        allow_to_order => 0,
    );

    $user->set( balance => 10, credit => 0 );

    my $us = $service->reg( service_id => $service->id );

    is(
        $us->change( service_id => $unavailable_service->id ),
        undef,
        'Change to service unavailable for ordering is denied by default',
    );
    is( $us->get_service_id, $service->id, 'Current tariff is unchanged after denial' );

    ok(
        $us->change(
            service_id                => $unavailable_service->id,
            skip_check_allow_to_order => 1,
        ),
        'Explicit flag allows change to service unavailable for ordering',
    );
    is( $us->get_service_id, $unavailable_service->id, 'Unavailable tariff is selected' );
};

subtest 'Skip free-service check when changing tariff' => sub {
    my $free_service = get_service('service')->add(
        name          => 'test free service',
        category      => 'test-category-1',
        cost          => 0,
        allow_to_order => 1,
    );

    $user->set( balance => 0, credit => 0 );

    my $us = $service->reg( service_id => $service->id );

    is(
        $us->change( service_id => $free_service->id ),
        undef,
        'Change to free service is denied by default',
    );
    is( $us->get_service_id, $service->id, 'Current tariff is unchanged after denial' );

    ok(
        $us->change(
            service_id                => $free_service->id,
            skip_check_allow_to_order => 1,
        ),
        'Explicit flag allows change to free service',
    );
    is( $us->get_service_id, $free_service->id, 'Free tariff is selected' );
};

done_testing();

