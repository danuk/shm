use v5.14;
use warnings;
use Test::More;
use FindBin;
use Time::HiRes ();
use Core::Spool::WorkerMode qw(wait_for_v2_schema drain_v2_outbox);

plan skip_all => 'Set SHM_SPOOL_TEST_HOST to an isolated, empty spool_test MySQL database'
    unless $ENV{SHM_SPOOL_TEST_HOST};
require DBI;
require Core::Spool;
require Core::Statistics;

{
    package Test::V2Dispatch;
    our @ISA = ('Core::Spool');
    sub dbh_auto_commit { shift->{reader} }
    sub query {
        my ($self, $sql, @bind) = @_;
        return $self->{worker}->selectall_arrayref($sql, { Slice => {} }, @bind);
    }
    sub convert_sql_structure_data { }
}
{
    package Test::V2Accounting;
    our @ISA = ('Core::Statistics');
    sub dbh_new {
        my ($self, %attrs) = @_;
        return $self->{db}->clone(\%attrs);
    }
}

my @credentials = @ENV{qw(SHM_SPOOL_TEST_USER SHM_SPOOL_TEST_PASSWORD)};
my $dsn = "DBI:mysql:database=spool_test;host=$ENV{SHM_SPOOL_TEST_HOST}";
my $db = DBI->connect($dsn, @credentials, { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
my @tables = qw(spool_queues spool statistics shm_spool_dispatch_gate shm_spool_accounting_outbox);
my ($exists) = $db->selectrow_array(q{
    SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()
      AND table_name IN ('spool_queues','spool','statistics','shm_spool_dispatch_gate','shm_spool_accounting_outbox')
});
plan skip_all => 'Refusing to touch existing SHM tables in spool_test' if $exists;
my @created;
my @workers;
END {
    for my $worker (@workers) { eval { $worker->rollback; $worker->disconnect; }; }
    for my $table (reverse @created) { eval { $db->do("DROP TABLE `$table`"); }; }
}

sub read_source {
    my ($path) = @_;
    open my $fh, '<', "$FindBin::Bin/../../../$path" or die "$path: $!";
    local $/;
    return <$fh>;
}

my $schema = read_source('sql/shm/shm_structure.sql');
my $migration = read_source('bin/migrations/3.10.1.sql');
# Use the shipped definitions, not a separately maintained schema fixture.
sub create_tables {
    my ($legacy) = @_;
    for my $table (@tables) {
        next if $legacy && $table =~ /^shm_spool_/;
        my ($ddl) = $schema =~ /(CREATE TABLE IF NOT EXISTS `?\Q$table\E`?\s*\(.*?;)/s;
        die "No schema for $table" unless $ddl;
        $ddl =~ s/^\s*KEY idx_shm_spool_dispatch[^\n]*\n//m if $legacy && $table eq 'spool';
        $db->do($ddl);
        push @created, $table;
    }
}
sub migrate {
    my $sql = $migration;
    $sql =~ s/^\s*--[^\n]*\n//mg;
    for my $statement (grep /\S/, split /;/, $sql) { $db->do($statement);
        if ($statement =~ /CREATE TABLE IF NOT EXISTS (shm_spool_\w+)/i) {
            my $table = $1;
            push @created, $table unless grep { $_ eq $table } @created;
        }
    }
}
sub worker {
    my $conn = $db->clone({ AutoCommit => 0, RaiseError => 1, PrintError => 0 });
    $conn->do('SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED');
    push @workers, $conn;
    return $conn;
}

create_tables(1);
is(drain_v2_outbox($db, sub { die 'unexpected flush' }), 0, 'legacy without V2 tables');
{
    local $SIG{__WARN__} = sub {};
    eval { wait_for_v2_schema($db, attempts => 1) };
    like($@, qr/schema is not ready/, 'old schema does not activate V2 prematurely');
}
$db->do(q{INSERT INTO spool_queues (id,name,rate_limit,total_added,cnt_pending) VALUES (10,'legacy',5,1,1)});
$db->do(q{INSERT INTO spool (id,user_id,event,queue_id) VALUES (1,1,'{}',10)});
migrate();
ok(wait_for_v2_schema($db, attempts => 1), 'upgrade creates required V2 schema');
migrate();
ok(wait_for_v2_schema($db, attempts => 1), 'migration can replay after standalone hotfix');
is($db->selectrow_array('SELECT COUNT(*) FROM spool WHERE id=1'), 1, 'migration preserves pending work');

my ($w1, $w2) = (worker(), worker());
my $d1 = bless { reader => $db, worker => $w1 }, 'Test::V2Dispatch';
my $d2 = bless { reader => $db, worker => $w2 }, 'Test::V2Dispatch';
$db->do(q{INSERT INTO spool (id,user_id,event,queue_id) VALUES (2,1,'{}',10)});
my ($before) = $db->selectrow_array('SELECT NOW(6)');
my $task = $d1->_shm_dispatch_one();
is($task->{id}, 1, 'first rate-limited task selected');
my ($gate_ok) = $db->selectrow_array(q{
    SELECT next_at BETWEEN TIMESTAMPADD(MICROSECOND,200000,?)
                       AND TIMESTAMPADD(MICROSECOND,200000,NOW(6))
    FROM shm_spool_dispatch_gate WHERE queue_id=10
}, undef, $before);
ok($gate_ok, 'rate 5 reserves a 200ms interval');
# Make the closed gate deterministic even if the CI runner is slow.
$db->do(q{UPDATE shm_spool_dispatch_gate SET next_at=NOW(6)+INTERVAL 1 HOUR WHERE queue_id=10});
ok(!$d2->_shm_dispatch_one(), 'second worker denied while current slot is closed');
$w2->commit;
# Expire gate deterministically (no timing-sensitive sleep/assertion).
$db->do(q{UPDATE shm_spool_dispatch_gate SET next_at=NOW(6)-INTERVAL 1 SECOND WHERE queue_id=10});
$task = $d2->_shm_dispatch_one();
is($task->{id}, 2, 'SKIP LOCKED selects next task after interval opens');
$w1->commit; $w2->commit;
$db->do(q{UPDATE spool_queues SET status='paused' WHERE id=10});
ok(!$d1->_shm_dispatch_one(), 'paused queue is not dispatched');
$w1->commit;
$db->do(q{INSERT INTO spool (id,user_id,event,queue_id) VALUES (3,1,'{}',NULL)});
is($d1->_shm_dispatch_one()->{id}, 3, 'ordinary task without a queue remains runnable');
$w1->commit;
$db->do(q{DELETE FROM spool WHERE id=3});
$db->do(q{INSERT INTO spool_queues (id,name,rate_limit) VALUES (11,'unlimited',NULL)});
$db->do(q{INSERT INTO spool (id,user_id,event,queue_id,status,executed,`delayed`) VALUES
    (4,1,'{}',11,'NEW',NULL,0), (5,1,'{}',11,'NEW',NULL,0),
    (6,1,'{}',11,'STUCK',NULL,0), (7,1,'{}',11,'DELAYED',NOW(),600)});
is($d1->_shm_dispatch_one()->{id}, 4, 'unlimited queue can run independently');
is($d2->_shm_dispatch_one()->{id}, 5, 'unlimited queue admits another worker without rate gate');
$w1->commit; $w2->commit;
$db->do(q{DELETE FROM spool WHERE id IN (4,5)});
ok(!$d1->_shm_dispatch_one(), 'STUCK and not-yet-due tasks are not dispatched');
$w1->commit;

# Already committed V2 accounting must survive a switch to legacy.
$db->do(q{INSERT INTO shm_spool_accounting_outbox
    (event_type,queue_id,task_status,is_terminal,event_at) VALUES ('queue',10,'SKIPPED',1,NOW(6))});
$db->do(q{INSERT INTO shm_spool_accounting_outbox
    (event_type,stat_date,kind,field,stat_value,event_at) VALUES ('stat',CURRENT_DATE,'spool','test',2,NOW(6))});
my $stats = bless { db => $db }, 'Test::V2Accounting';
is(drain_v2_outbox($db, sub { $stats->shm_flush_outbox() }), 2, 'legacy switch drains real outbox');
is($db->selectrow_array('SELECT COUNT(*) FROM shm_spool_accounting_outbox'), 0, 'outbox empty');
is($db->selectrow_array('SELECT cnt_skipped FROM spool_queues WHERE id=10'), 1, 'queue accounting applied');
is($db->selectrow_array(q{SELECT count FROM statistics WHERE kind='spool' AND field='test'}), 1, 'statistics applied');
is(drain_v2_outbox($db, sub { $stats->shm_flush_outbox() }), 0, 'restarted legacy does not double apply');
ok(wait_for_v2_schema($db, attempts => 1), 'can reenable V2 with same schema');

# Fresh install uses the full shipped structure, with no migration required.
for my $worker (@workers) { $worker->rollback; $worker->disconnect; }
@workers = ();
for my $table (reverse @created) { $db->do("DROP TABLE `$table`"); }
@created = ();
create_tables(0);
ok(wait_for_v2_schema($db, attempts => 1), 'fresh install schema enables V2');

done_testing();
