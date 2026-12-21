use v5.14;
use warnings;
use Test::More;
use DBI;
use Core::Spool;
use Core::Const;
use Core::System::ServiceManager qw( get_service );

plan skip_all => 'Set SHM_SPOOL_TEST_HOST to an isolated MySQL test database'
    unless $ENV{SHM_SPOOL_TEST_HOST};

{
    package Test::DedicatedSpool;
    use parent 'Core::Spool';
    our $table = 'shm_spool_test_' . $$;
    sub table { return $table }
    sub reset_cache {}
    sub write_history {}
}

get_service('logger');
my $dsn = "DBI:mysql:database=spool_test;host=$ENV{SHM_SPOOL_TEST_HOST}";
my @credentials = ( $ENV{SHM_SPOOL_TEST_USER}, $ENV{SHM_SPOOL_TEST_PASSWORD} );
my $setup = DBI->connect( $dsn, @credentials, { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
my @connections = map {
    my $dbh = DBI->connect( $dsn, @credentials, { RaiseError => 1, PrintError => 0, AutoCommit => 0 } );
    $dbh->do("SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED");
    $dbh;
} 1 .. 3;
my ($job_dbh, $worker_dbh, $other_dbh) = @connections;
my $table = $Test::DedicatedSpool::table;
my $table_created;

END {
    $setup->do("DROP TABLE `$table`") if $setup && $table_created;
}

$setup->do(qq{
    CREATE TABLE `$table` (
        id INT PRIMARY KEY,
        user_id INT NOT NULL,
        event JSON NOT NULL,
        settings JSON NOT NULL,
        response JSON,
        status CHAR(8),
        created DATETIME,
        executed DATETIME,
        `delayed` INT NOT NULL,
        prio INT NOT NULL,
        KEY idx_spool_select (prio, id, status, `delayed`, executed)
    ) ENGINE=InnoDB
});
$table_created = 1;
$setup->do(qq{
    INSERT INTO `$table` (id, user_id, event, settings, status, `delayed`, prio)
    VALUES (1, 1, '{"period":600}', '{}', 'NEW', 0, 0), (2, 1, '{}', '{}', 'NEW', 0, 0)
});

my $worker = Test::DedicatedSpool->new( worker_dbh => $worker_dbh );
my $other = Test::DedicatedSpool->new( worker_dbh => $other_dbh );
{
    no warnings qw( once redefine );
    local *Test::DedicatedSpool::write_history_start = sub { die "job failed\n" };
    eval { $worker->process_one };
    like( $@, qr/job failed/, 'task errors propagate to the worker' );
}

$job_dbh->commit;
my ($next) = $other->list_for_all_users( limit => 1 );
is( $next->{id}, 2, 'another worker skips the item after the job connection commits' );
$other_dbh->commit;

$worker->{claimed_task}->retry_task( status => TASK_FAIL, response => { error => 'job failed' } );
$worker_dbh->commit;
my ($status) = $setup->selectrow_array(qq{SELECT status FROM `$table` WHERE id = 1});
is( $status, TASK_FAIL, 'the locking connection updates and commits the claimed item' );

my ($available) = $other->list_for_all_users( limit => 1 );
is( $available->{id}, 2, 'the delayed retry is not immediately selected again' );
$other_dbh->commit;

$setup->do(qq{UPDATE `$table` SET status = 'NEW', executed = NULL, `delayed` = 0 WHERE id = 1});
{
    no warnings qw( once redefine );
    local *Test::DedicatedSpool::write_history_start = sub {};
    local *Core::Spool::get_service = sub { return bless {}, 'Test::SpoolUser' };
    local *Core::Spool::switch_user = sub {};
    local *Test::DedicatedSpool::make_task = sub {
        $job_dbh->commit;
        my ($concurrent) = $other->list_for_all_users( limit => 1 );
        is( $concurrent->{id}, 2, 'job-level commit does not release the active task' );
        $other_dbh->commit;
        return TASK_SUCCESS, { response => { msg => 'successful' } };
    };

    my ($finished) = $worker->process_one;
    is( $finished->id, 1, 'the selected task completes' );
}
$job_dbh->commit;
$worker_dbh->commit;
my ($finished_status, $delay) = $setup->selectrow_array(
    qq{SELECT status, `delayed` FROM `$table` WHERE id = 1}
);
is( $finished_status, TASK_DELAYED, 'the completed periodic task is rescheduled' );
is( $delay, 600, 'the task retains its configured period' );

done_testing();
