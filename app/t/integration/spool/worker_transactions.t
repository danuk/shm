use v5.14;
use warnings;
use Test::More;
use DBI;
use Core::Sql::Data;
use Core::Spool::WorkerMode qw( commit_worker_transactions );

plan skip_all => 'Set SHM_SPOOL_TEST_HOST to an isolated MySQL test database'
    unless $ENV{SHM_SPOOL_TEST_HOST};

{
    package Test::WorkerJob;
    use parent -norequire, 'Core::Sql::Data';
    sub dbh { shift->{dbh} }
}
{
    package Test::WorkerConfig;
    sub local { shift->{local} }
}

my $dsn = "DBI:mysql:database=spool_test;host=$ENV{SHM_SPOOL_TEST_HOST}";
my @credentials = ($ENV{SHM_SPOOL_TEST_USER}, $ENV{SHM_SPOOL_TEST_PASSWORD});
my $setup = DBI->connect($dsn, @credentials, { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
my @connections = map {
    my $db = DBI->connect($dsn, @credentials, { RaiseError => 1, PrintError => 0, AutoCommit => 0 });
    $db->do('SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED');
    $db;
} 1 .. 3;
my ($job_dbh, $worker_dbh, $observer) = @connections;
my $table = 'shm_worker_commit_test_' . $$;
my $created;
END {
    for my $db (@connections) {
        eval { $db->rollback; $db->disconnect; };
    }
    $setup->do("DROP TABLE `$table`") if $setup && $created;
}

$setup->do("CREATE TABLE `$table` (id INT PRIMARY KEY, value_int INT NOT NULL) ENGINE=InnoDB");
$created = 1;
$setup->do("INSERT INTO `$table` VALUES (1, 0), (3, 0)");

# Parent task (1) is locked by the worker; job creates child (2).
$worker_dbh->do("UPDATE `$table` SET value_int = 1 WHERE id = 1");
$job_dbh->do("INSERT INTO `$table` VALUES (2, 0)");
my ($hidden) = $observer->selectrow_array("SELECT COUNT(*) FROM `$table` WHERE id = 2");
is($hidden, 0, 'child is not visible before job commit');
$observer->commit;

my $user = bless { dbh => $job_dbh }, 'Test::WorkerJob';
my $config = bless { local => {} }, 'Test::WorkerConfig';
{
    no warnings qw( once redefine );
    local *Core::Sql::Data::get_service = sub { $config };
    local $ENV{SHM_TEST};
    delete $ENV{SHM_TEST};

    $user->add_post_commit_callback(sub {
        my ($visible) = $observer->selectrow_array("SELECT COUNT(*) FROM `$table` WHERE id = 2");
        is($visible, 1, 'child is visible during post-commit callback');
        my ($parent) = $observer->selectrow_array("SELECT id FROM `$table` WHERE id = 1 FOR UPDATE SKIP LOCKED");
        ok(!defined $parent, 'parent stays locked until worker commit');
        $observer->do("UPDATE `$table` SET value_int = value_int + 1 WHERE id = 3");
        $observer->commit;
    });

    commit_worker_transactions($user, $worker_dbh);
}
my ($child) = $observer->selectrow_array("SELECT COUNT(*) FROM `$table` WHERE id = 2");
is($child, 1, 'child is committed');
my ($counter) = $observer->selectrow_array("SELECT value_int FROM `$table` WHERE id = 3");
is($counter, 1, 'queue counter callback was executed');
my ($parent_value) = $observer->selectrow_array("SELECT value_int FROM `$table` WHERE id = 1 FOR UPDATE SKIP LOCKED");
is($parent_value, 1, 'parent is committed and available');
$observer->commit;

done_testing();
