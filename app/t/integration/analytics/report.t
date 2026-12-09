use v5.14;
use strict;
use warnings;
use Test::More;
use DBI;
use Core::Analytics;
use Core::Utils ();

{
    package Test::Analytics::Cache;
    sub get { $_[0]->{$_[1]} }
    sub get_json { Core::Utils::decode_json( shift->get( @_ ) ) }
    sub delete { delete $_[0]->{$_[1]} }
    sub set {
        my ( $self, $key, $value ) = @_;
        $self->{$key} = ref $value ? Core::Utils::encode_json( $value ) : $value;
    }
    sub set_json { shift->set( @_ ) }
}

{
    package Test::Analytics::Report;
    use parent -norequire, 'Core::Analytics';
    sub dbh { $_[0]->{dbh} }
    sub cache { $_[0]->{cache} }
    sub user { $_[0] }
    sub active_count { 0 }
}

my $dsn = $ENV{SHM_ANALYTICS_TEST_DSN}
    or plan skip_all => 'requires an empty MySQL database with shm_structure.sql loaded';
$dsn =~ /\ADBI:mysql:database=shm_analytics_test(?:;|\z)/
    or BAIL_OUT('use a dedicated shm_analytics_test database');

my $dbh = DBI->connect(
    $dsn, $ENV{SHM_ANALYTICS_TEST_USER}, $ENV{SHM_ANALYTICS_TEST_PASSWORD},
    { RaiseError => 1, PrintError => 0, AutoCommit => 0 },
);
BAIL_OUT('connected database must be shm_analytics_test')
    unless $dbh->selectrow_array('SELECT DATABASE()') eq 'shm_analytics_test';
$dbh->do(q{SET SESSION sql_mode = 'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES'});
$dbh->do(q{SET time_zone = '+00:00'});
$dbh->do(q{SET timestamp = UNIX_TIMESTAMP('2026-03-20 12:00:00')});

for my $table (qw( users user_services services pays_history withdraw_history bonus_history )) {
    BAIL_OUT("fixture table $table must be empty")
        if $dbh->selectrow_array("SELECT EXISTS(SELECT 1 FROM $table)");
}

my $analytics = bless {
    dbh   => $dbh,
    cache => bless({}, 'Test::Analytics::Cache'),
}, 'Test::Analytics::Report';

$dbh->do(q{
    INSERT INTO pays_history (user_id, date, pay_system_id, money)
    VALUES
        (1, '2026-02-01 10:00:00', 'test', 640),
        (1, '2026-02-15 10:00:00', 'test', 200),
        (1, '2026-02-21 10:00:00', 'test', 100),
        (2, '2026-03-05 10:00:00', 'test', 230),
        (2, '2026-03-20 10:00:00', 'test', 400),
        (3, '2026-03-20 10:00:00', 'manual', 500),
        (4, '2026-03-20 10:00:00', NULL, 400),
        (4, '2026-03-20 10:00:00', 'test', -400),
        (5, '2026-03-21 00:00:00', 'test', 580)
});
$dbh->do(q{
    INSERT INTO services (service_id, name) VALUES (10, 'Paid service')
});
$dbh->do(q{
    INSERT INTO withdraw_history
        (withdraw_id, user_id, user_service_id, service_id, withdraw_date, total, bonus)
    VALUES
        (1, 1, 11, 10, '2026-02-01 09:00:00', 640, 0),
        (2, 1, 11, 10, '2026-03-20 10:00:00', 400, 100),
        (3, 2, 22, 10, '2026-03-05 10:00:00', 230, 0),
        (4, 7, 77, 10, NULL, 400, 0),
        (11, 6, 66, 10, '2026-02-15 10:00:00', 0, 100),
        (12, 8, 88, 10, '2026-02-15 10:00:00', 200, 0)
});
$dbh->do(q{
    INSERT INTO user_services
        (user_service_id, user_id, service_id, status, status_before, expire, withdraw_id)
    VALUES
        (11, 1, 10, 'ACTIVE', 'ACTIVE', '2026-04-20 10:00:00', 2),
        (66, 6, 10, 'ACTIVE', 'ACTIVE', '2026-04-20 10:00:00', 11),
        (88, 8, 10, 'ACTIVE', 'ACTIVE', '2026-03-16 10:00:00', 12),
        (77, 7, 10, 'NOT PAID', 'INIT', NULL, 4)
});
$dbh->do(q{
    INSERT INTO bonus_history (user_id, date, bonus)
    VALUES (1, '2026-03-20 10:00:00', 100), (1, '2026-03-21 00:00:00', 50)
});

subtest 'Current-month summaries include today and exclude tomorrow' => sub {
    my $revenue = $analytics->revenue( months => -1, no_cache => 1 );
    is( $revenue->{total_revenue}, 630, 'includes a payment from today' );
    is_deeply( $analytics->revenue( months => -1 ), $revenue, 'cached revenue is a report object' );
    my ($monthly) = @{ $analytics->revenue_by_month( months => -1, no_cache => 1 ) };
    is( 0 + $monthly->{revenue}, 630, 'monthly series uses the same end date as the summary' );

    my ($service) = @{ $analytics->service_profitability( months => -1, no_cache => 1 ) };
    is( 0 + $service->{total_revenue}, 730, 'service value includes the charge from today and its bonus portion' );
    is( 0 + $service->{net_revenue}, 630, 'per-service net is the monetary part' );

    my $bonus = $analytics->bonus_metrics( months => -1, no_cache => 1 );
    is( $bonus->{total_bonuses}, 100, 'includes only bonuses through today' );
    is( $bonus->{used_bonuses}, 100, 'includes the bonus used today' );
};

subtest 'Money spent is independent of the bonus portion' => sub {
    my ($today) = grep { $_->{day} eq '2026-03-20' }
        @{ $analytics->charges_by_day( current_month => 1, no_cache => 1 ) };
    is( $today->{net_charged}, 400, 'daily net for 400 money and 100 bonus is 400' );
    is( $today->{total_charged}, 500, 'daily gross includes both payment portions' );
    is( $today->{bonuses_used}, 100, 'bonus is reported separately' );
    my $charges = $analytics->charges_volume( months => -1, no_cache => 1 );
    is( 0 + $charges->{charges_by_month}[0]{net_charged}, 630, 'monthly net uses the same calculation' );
    is( 0 + $charges->{charges_by_month}[0]{total_charged}, 730, 'monthly gross includes bonuses' );
    my ($comparison) = @{ $charges->{revenue_vs_charges} };
    is( 0 + $comparison->{total_charged}, 730, 'comparison shows the full cost of services' );
    is( 0 + $comparison->{bonuses_used}, 100, 'comparison shows the bonus portion separately' );
    is( 0 + $comparison->{charges}, 630, 'comparison only counts money debited from the balance' );
    is( 0 + $comparison->{difference}, 0, 'comparison subtracts monetary debits from payments' );
};

subtest 'A service paid for entirely with bonuses has a gross value' => sub {
    $dbh->do('SAVEPOINT bonus_only');
    $dbh->do(q{INSERT INTO services (service_id, name) VALUES (20, 'Bonus-only service')});
    $dbh->do(q{
        INSERT INTO withdraw_history
            (withdraw_id, user_id, user_service_id, service_id, withdraw_date, total, bonus)
        VALUES (20, 2, 20, 20, '2026-03-20 10:00:00', 0, 100)
    });
    my ($service) = grep { $_->{service_id} == 20 }
        @{ $analytics->service_profitability( months => -1, no_cache => 1 ) };
    is( 0 + $service->{total_revenue}, 100, 'the gross value used by the UI filter is positive' );
    is( 0 + $service->{net_revenue}, 0, 'the wallet debit is zero' );
    $dbh->do('ROLLBACK TO SAVEPOINT bonus_only');
};

subtest 'Rolling comparison uses the selected interval in both months' => sub {
    my $report = $analytics->charges_volume( months => 1, no_cache => 1 );
    my %months = map { $_->{month} => $_ } @{ $report->{revenue_vs_charges} };
    is_deeply( [sort keys %months], ['2026-02', '2026-03'], 'rolling month crosses two calendar months' );
    is( 0 + ( $months{'2026-02'}{revenue} // 0 ), 100, 'excludes older payments from the partial month' );
    is( 0 + ( $months{'2026-02'}{charges} // 0 ), 0, 'excludes older charges from the partial month' );
};

subtest 'Report counts distinct paying customers in the selected period' => sub {
    my $current = $analytics->api_report( months => -1, no_cache => 1 );
    my $rolling = $analytics->api_report( months => 1, no_cache => 1 );
    is( $current->{overview}{active_paying_users}, 1, 'current-month unique payment accounts' );
    is( $rolling->{overview}{active_paying_users}, 2, 'rolling-month count includes the earlier account' );
    is_deeply( [map { $_->{day} } @{ $rolling->{revenue_timeline} }],
        ['2026-02-21', '2026-03-05', '2026-03-20'], 'daily revenue uses the same rolling interval' );
    is_deeply( [map { $_->{day} } @{ $rolling->{charges_timeline} }],
        ['2026-03-05', '2026-03-20'], 'daily charges use the same rolling interval' );
    is_deeply( [sort keys %{ $current->{revenue} }], [qw( avg_payment payments_count total_revenue )],
        'existing revenue fields are preserved' );
    is( $current->{billing_efficiency}{services_waiting_for_pay}, 1, 'uses the actual waiting status' );
};

subtest 'Weekly aggregates work with MySQL strict grouping' => sub {
    my $rows = eval { $analytics->charges_by_week( months => 1, no_cache => 1 ) };
    ok( defined $rows, 'weekly charges query succeeds' ) or diag $@;
    my ($week) = grep { $_->{week_start} eq '2026-03-20' } @{ $rows // [] };
    is( ($week // {})->{net_charged}, 400, 'weekly net uses the same calculation' );
    is( ($week // {})->{total_charged}, 500, 'weekly gross includes bonuses' );

    $rows = eval { $analytics->revenue_by_week( months => 1, no_cache => 1 ) };
    ok( defined $rows, 'weekly revenue query succeeds' ) or diag $@;
};

subtest 'Renewal can cross the period boundary and counts each service once' => sub {
    my $renewal = $analytics->renewal_metrics( months => -1, no_cache => 1 );
    is( $renewal->{total_services}, 2, 'two services billed in March' );
    is( $renewal->{renewed_services}, 1, 'earlier charge is visible from the selected period' );
    like( Core::Utils::encode_json( $renewal ), qr/"renewed_services":"1"/,
        'positive renewal count retains the JSON representation of the old SUM' );
    is( $renewal->{renewal_rate}, 50, 'one of the two services has a previous charge' );

    $dbh->do('SAVEPOINT without_previous_charge');
    $dbh->do(q{UPDATE withdraw_history SET withdraw_date = NULL WHERE withdraw_id = 1});
    my $first_charges = $analytics->renewal_metrics( months => -1, no_cache => 1 );
    like( Core::Utils::encode_json( $first_charges ), qr/"renewed_services":0[,}]/,
        'zero renewal count retains the numeric JSON fallback' );
    $dbh->do('ROLLBACK TO SAVEPOINT without_previous_charge');

    $dbh->do(q{
        INSERT INTO withdraw_history
            (withdraw_id, user_id, user_service_id, service_id, withdraw_date, total)
        VALUES
            (5, 1, 11, 10, '2026-03-20 10:00:00', 300),
            (6, 3, 33, 10, '2026-03-20 10:00:00', 150),
            (7, 3, 33, 10, '2026-03-20 10:00:00', 250)
    });
    $renewal = $analytics->renewal_metrics( months => -1, no_cache => 1 );
    is( $renewal->{renewed_services}, 2, 'repeat charges count once per service, even with tied timestamps' );
    is( $renewal->{renewal_rate}, 66.67, 'numerator and denominator use the same unit' );
};

subtest 'Original cache keys are reused without serving outdated totals' => sub {
    my $cache = $analytics->cache;
    my $report_key = 'analytics_full_report_-1';
    my $billing_key = 'analytics_billing_efficiency';
    my $old = { overview => { active_paying_users => 3 } };

    $cache->set_json( $report_key, $old );
    my $report = $analytics->api_report( months => -1 );
    is( $report->{overview}{active_paying_users}, 1, 'a stale report is refreshed under its original key' );
    ok( !exists $report->{_analytics_corrected}, 'cache metadata is private' );
    is_deeply( $analytics->api_report( months => -1 ), $report, 'the refreshed report is served from cache' );

    $cache->delete($report_key);
    $cache->set_json( $billing_key, { services_waiting_for_pay => 0 } );
    $report = $analytics->api_report( months => -1 );
    is( $report->{billing_efficiency}{services_waiting_for_pay}, 1, 'outdated fragments are refreshed on a cache miss' );

    $analytics->clear_cache;
    is( $cache->get( $_ ), undef, "cleared $_" ) for ($report_key, $billing_key);
};

subtest 'Client and partner rankings follow the selected period' => sub {
    $dbh->do(q{
        INSERT INTO users (user_id, login, balance, credit, bonus, partner_id, created)
        VALUES (1001, 'partner-a', 0, 0, 300, NULL, '2026-02-01'),
               (1002, 'partner-b', 0, 0, 700, NULL, '2026-02-01'),
               (1101, 'client-a', 50, 0, 0, 1001, '2026-02-01'),
               (1102, 'client-b', 60, 0, 0, 1002, '2026-02-01'),
               (1103, 'client-previous-month', 0, 0, 0, 1001, '2026-02-01')
    });
    $dbh->do(q{
        INSERT INTO pays_history (user_id, date, pay_system_id, money)
        VALUES (1101, '2026-02-21 12:00:00', 'test', 900),
               (1101, '2026-03-19 12:00:00', 'test', 100),
               (1102, '2026-03-19 12:00:00', 'test', 200),
               (1103, '2026-02-25 12:00:00', 'test', 40),
               (1102, '2026-03-21 00:00:00', 'test', 5000)
    });
    $dbh->do(q{
        INSERT INTO withdraw_history
            (user_id, user_service_id, service_id, withdraw_date, total)
        VALUES (1101, 1101, 10, '2026-02-21 12:00:00', 300),
               (1101, 1101, 10, '2026-03-19 12:00:00', 60)
    });
    $dbh->do(q{
        INSERT INTO user_services (user_service_id, user_id, service_id, status, status_before)
        VALUES (1101, 1101, 10, 'ACTIVE', 'ACTIVE')
    });
    $dbh->do(q{
        INSERT INTO bonus_history (user_id, date, bonus, comment)
        VALUES (1001, '2026-02-21 12:00:00', 90, JSON_OBJECT('from_user_id', 1101)),
               (1001, '2026-03-19 12:00:00', 10, JSON_OBJECT('from_user_id', 1101)),
               (1002, '2026-03-19 12:00:00', 20, JSON_OBJECT('from_user_id', 1102)),
               (1002, '2026-03-21 00:00:00', 500, JSON_OBJECT('from_user_id', 1102))
    });

    my $current = $analytics->api_report( months => -1, no_cache => 1 );
    my $rolling = $analytics->api_report( months => 1 );
    is_deeply( [map { [$_->{user_id}, 0 + $_->{total_payments}] } @{ $current->{top_clients} }],
        [[1102, 200], [1101, 100]], 'current-month clients are ranked by payments in March' );
    is_deeply( [map { [$_->{user_id}, 0 + $_->{total_payments}] } @{ $rolling->{top_clients} }],
        [[1101, 1000], [1102, 200], [1103, 40]], 'rolling month includes part of February' );

    my ($client) = grep { $_->{user_id} == 1101 } @{ $current->{top_clients} };
    is_deeply( [map { 0 + $client->{$_} } qw(payments_count total_spent balance active_services)],
        [1, 60, 50, 1], 'client transactions follow the period and current state is preserved' );

    is_deeply( [map { [$_->{user_id}, $_->{total_earned_bonuses}] } @{ $current->{top_partners} }],
        [[1002, 20], [1001, 10]], 'current-month partners are ranked by bonuses earned in March' );
    is_deeply( [map { [$_->{user_id}, $_->{total_earned_bonuses}] } @{ $rolling->{top_partners} }],
        [[1001, 100], [1002, 20]], 'rolling month includes February bonuses' );

    my ($partner) = grep { $_->{user_id} == 1001 } @{ $current->{top_partners} };
    is_deeply( [map { 0 + $partner->{$_} } qw(earnings_count paying_referrals referrals_revenue current_bonus referrals_count)],
        [1, 1, 100, 300, 2], 'partner transactions follow the period and the referral network stays intact' );

    is_deeply( $analytics->api_report( months => -1 )->{top_clients}, $current->{top_clients},
        'switching periods preserves the cached client ranking' );
    is_deeply( $analytics->api_report( months => -1 )->{top_partners}, $current->{top_partners},
        'switching periods preserves the cached partner ranking' );

    $analytics->cache->set_json( 'analytics_full_report_-1', {
        %$current, _analytics_corrected => 1, top_clients => [], top_partners => [],
    } );
    is_deeply( $analytics->api_report( months => -1 )->{top_clients}, $current->{top_clients},
        'an older cached report is rebuilt with the period rankings' );
};

$dbh->rollback;
$dbh->disconnect;
done_testing;
