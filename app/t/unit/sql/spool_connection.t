use v5.14;
use warnings;
use Test::More;
use Core::Spool;

my $dbh = bless {}, 'Test::SpoolConnection';
my $worker = Core::Spool->new( worker_dbh => $dbh );
my $task = {
    id => 123,
    user_id => 1,
    event => {},
    settings => {},
};

is( $worker->dbh, $dbh, 'worker uses its own database connection' );

{
    no warnings 'redefine';
    local *Core::Spool::list_for_all_users = sub { return $task };
    local *Core::Spool::write_history_start = sub { die "job failed\n" };

    eval { $worker->process_one };
    like( $@, qr/job failed/, 'task errors propagate to the worker' );
}

is( $worker->{claimed_task}->id, 123, 'worker retains the failed task for retry' );
is( $worker->{claimed_task}->dbh, $dbh, 'task updates use the locking connection' );

{
    no warnings 'redefine';
    local *Core::Spool::list_for_all_users = sub { return () };
    ok( !defined $worker->process_one, 'empty queue returns no task' );
}
ok( !defined $worker->{claimed_task}, 'a previous claim is not retried on a later error' );

done_testing();
