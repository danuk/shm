use v5.14;
use Test::More;
use Core::Spool::WorkerMode qw( worker_v2_enabled wait_for_v2_schema commit_worker_transactions drain_v2_outbox );

{
    local $ENV{SHM_SPOOL_V2};
    delete $ENV{SHM_SPOOL_V2};
    ok(worker_v2_enabled(), 'V2 is enabled without an environment variable');
    $ENV{SHM_SPOOL_V2} = '';
    ok(worker_v2_enabled(), 'empty environment value uses default V2');
    $ENV{SHM_SPOOL_V2} = '1';
    ok(worker_v2_enabled(), 'explicit V2');
    $ENV{SHM_SPOOL_V2} = '0';
    ok(!worker_v2_enabled(), 'explicit legacy opt-out');
    $ENV{SHM_SPOOL_V2} = 'typo';
    eval { worker_v2_enabled() };
    like($@, qr/must be 0 or 1/, 'invalid setting is not silently treated as legacy');
}

{
    package Test::SpoolSchema;
    sub new { bless { results => $_[1], RaiseError => 0, PrintError => 1 }, $_[0] }
    sub selectrow_array {
        my $self = shift;
        my $value = shift @{ $self->{results} };
        die "simulated database error" if defined $value && $value eq 'ERROR';
        return $value;
    }
}

my $index = 'queue_id,prio,id,status,executed,delayed';
my $outbox_index = 'event_type,id';

subtest 'ready schema' => sub {
    my $db = Test::SpoolSchema->new([2, $index, $outbox_index]);
    ok(wait_for_v2_schema($db, delay => sub { fail('unexpected wait') }));
    is($db->{RaiseError}, 0, 'RaiseError restored');
    is($db->{PrintError}, 1, 'PrintError restored');
};

subtest 'wait for migrations and transient database errors' => sub {
    my $db = Test::SpoolSchema->new(['ERROR', 1, undef, undef, 2, $index, $outbox_index]);
    my $waits = 0;
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    ok(wait_for_v2_schema($db, attempts => 3, delay => sub { ++$waits }));
    is($waits, 2, 'retried instead of falling back to legacy');
    is(scalar @warnings, 1, 'logs waiting once');
};

subtest 'missing or incorrect index fails with clear error' => sub {
    my $db = Test::SpoolSchema->new([2, undef, $outbox_index, 2, 'prio,id', $outbox_index]);
    my $waits = 0;
    local $SIG{__WARN__} = sub {};
    eval { wait_for_v2_schema($db, attempts => 2, delay => sub { ++$waits }) };
    like($@, qr/database schema is not ready/, 'does not silently use legacy mode');
    is($waits, 1, 'bounded retry');
};

{
    package Test::CommitConnection;
    sub commit {
        my $self = shift;
        push @{ $self->{calls} }, $self->{name};
        die "commit failed\n" if $self->{fail};
        return 1;
    }
}

subtest 'commit job transaction before releasing task lock' => sub {
    my @calls;
    my $user = bless { name => 'job', calls => \@calls }, 'Test::CommitConnection';
    my $worker = bless { name => 'worker', calls => \@calls }, 'Test::CommitConnection';
    commit_worker_transactions($user, $worker);
    is_deeply(\@calls, ['job', 'worker']);
};

subtest 'failed job commit does not acknowledge the task' => sub {
    my @calls;
    my $user = bless { name => 'job', calls => \@calls, fail => 1 }, 'Test::CommitConnection';
    my $worker = bless { name => 'worker', calls => \@calls }, 'Test::CommitConnection';
    eval { commit_worker_transactions($user, $worker) };
    like($@, qr/commit failed/);
    is_deeply(\@calls, ['job']);
};

subtest 'missing outbox index prevents V2 startup' => sub {
    my $db = Test::SpoolSchema->new([2, $index, undef]);
    local $SIG{__WARN__} = sub {};
    eval { wait_for_v2_schema($db, attempts => 1) };
    like($@, qr/database schema is not ready/);
};

subtest 'legacy can start without V2 tables' => sub {
    my $db = Test::SpoolSchema->new([0]);
    is(drain_v2_outbox($db, sub { fail('unexpected flush') }), 0);
};

subtest 'legacy drains pending V2 accounting before starting' => sub {
    my $db = Test::SpoolSchema->new([1, 1, 1, 1, 0]);
    my @batches = (0, 64, 2);
    my $waits = 0;
    is(drain_v2_outbox($db, sub { shift @batches }, delay => sub { ++$waits }), 66);
    is($waits, 3);
    is($db->{RaiseError}, 0, 'RaiseError restored');
};

subtest 'parallel worker can drain the remaining events' => sub {
    my $db = Test::SpoolSchema->new([1, 1, 0]);
    is(drain_v2_outbox($db, sub { 0 }, max_idle => 1, delay => sub {}), 0);
};

subtest 'stalled outbox blocks rollback instead of losing accounting' => sub {
    my $db = Test::SpoolSchema->new([1, 1, 1, 1]);
    my $calls = 0;
    eval { drain_v2_outbox($db, sub { ++$calls; 0 }, max_idle => 2, delay => sub {}) };
    like($@, qr/cannot drain V2 accounting outbox/);
    is($calls, 2);
};

subtest 'database error is not misinterpreted as empty outbox' => sub {
    my $db = Test::SpoolSchema->new([1, 'ERROR']);
    eval { drain_v2_outbox($db, sub { fail('unexpected flush') }) };
    like($@, qr/simulated database error/);
};

done_testing();
