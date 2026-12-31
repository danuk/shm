use v5.14;
use Test::More;
use Core::Spool::WorkerMode qw( worker_v2_enabled wait_for_v2_schema );

{
    local $ENV{SHM_SPOOL_V2};
    delete $ENV{SHM_SPOOL_V2};
    ok(worker_v2_enabled(), 'V2 is enabled without an environment variable');
    $ENV{SHM_SPOOL_V2} = '1';
    ok(worker_v2_enabled(), 'explicit V2');
    $ENV{SHM_SPOOL_V2} = '0';
    ok(!worker_v2_enabled(), 'explicit legacy opt-out');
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

subtest 'ready schema' => sub {
    my $db = Test::SpoolSchema->new([2, $index]);
    ok(wait_for_v2_schema($db, delay => sub { fail('unexpected wait') }));
    is($db->{RaiseError}, 0, 'RaiseError restored');
    is($db->{PrintError}, 1, 'PrintError restored');
};

subtest 'wait for migrations and transient database errors' => sub {
    my $db = Test::SpoolSchema->new(['ERROR', 1, undef, 2, $index]);
    my $waits = 0;
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    ok(wait_for_v2_schema($db, attempts => 3, delay => sub { ++$waits }));
    is($waits, 2, 'retried instead of falling back to legacy');
    is(scalar @warnings, 1, 'logs waiting once');
};

subtest 'missing or incorrect index fails with clear error' => sub {
    my $db = Test::SpoolSchema->new([2, undef, 2, 'prio,id']);
    my $waits = 0;
    local $SIG{__WARN__} = sub {};
    eval { wait_for_v2_schema($db, attempts => 2, delay => sub { ++$waits }) };
    like($@, qr/database schema is not ready/, 'does not silently use legacy mode');
    is($waits, 1, 'bounded retry');
};

done_testing();
