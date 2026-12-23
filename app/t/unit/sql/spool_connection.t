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

{
    no warnings 'redefine';
    my @calls;
    local *Core::Spool::_list = sub {
        my ( $self, %args ) = @_;
        push @calls, \%args;
        if ( $args{fields} ) {
            return ( { id => 1 }, { id => 2 } );
        }
        return () if $args{where}{id} == 1;
        return ( { id => $args{where}{id}, user_id => 1, event => {}, settings => {} } );
    };

    my ( $claimed ) = $worker->list_for_all_users( limit => 1 );
    is( $claimed->{id}, 2, 'skips a locked candidate and claims the next ready row' );
    is( $calls[0]{fields}, '`id`', 'candidate query selects only ids' );
    ok( !defined $calls[0]{extra}, 'candidate query runs without FOR UPDATE' );
    is( $calls[1]{where}{id}, 1, 'first lock targets candidate 1 by primary key' );
    is( $calls[1]{extra}, 'FOR UPDATE SKIP LOCKED', 'row lock uses SKIP LOCKED' );
    is( $calls[2]{where}{id}, 2, 'second lock targets candidate 2 by primary key' );
}

{
    no warnings 'redefine';
    my @calls;
    local *Core::Spool::_list = sub {
        my ( $self, %args ) = @_;
        push @calls, \%args;
        if ( $args{fields} ) {
            if ( !$args{where}{id} ) {
                return map { { id => $_ } } 1 .. 10;
            }
            return ( { id => 11 } );
        }
        return () if $args{where}{id} <= 10;
        return ( { id => 11, user_id => 1, event => {}, settings => {} } );
    };

    my ( $claimed ) = $worker->list_for_all_users( limit => 1 );
    is( $claimed->{id}, 11, 'fetches a second batch when the first 10 candidates are locked' );
    is_deeply(
        $calls[11]{where}{id},
        { -not_in => [ 1 .. 10 ] },
        'second candidate batch excludes previously tried ids',
    );
}

done_testing();
