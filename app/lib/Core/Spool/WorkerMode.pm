package Core::Spool::WorkerMode;

use v5.14;
use Exporter 'import';

our @EXPORT_OK = qw( worker_v2_enabled wait_for_v2_schema commit_worker_transactions );

sub worker_v2_enabled {
    return ($ENV{SHM_SPOOL_V2} // '1') eq '1';
}

sub wait_for_v2_schema {
    my ($db, %opts) = @_;
    my $attempts = $opts{attempts} // 60;
    my $delay = $opts{delay} // sub { sleep 1 };

    local $db->{RaiseError} = 1;
    local $db->{PrintError} = 0;

    for my $attempt (1 .. $attempts) {
        my $ready = eval {
            my ($tables) = $db->selectrow_array(q{
                SELECT COUNT(*)
                FROM information_schema.tables
                WHERE table_schema = DATABASE()
                  AND table_name IN ('shm_spool_dispatch_gate',
                                     'shm_spool_accounting_outbox')
            });
            my ($columns) = $db->selectrow_array(q{
                SELECT GROUP_CONCAT(column_name ORDER BY seq_in_index)
                FROM information_schema.statistics
                WHERE table_schema = DATABASE() AND table_name = 'spool'
                  AND index_name = 'idx_shm_spool_dispatch'
                  AND is_visible = 'YES'
            });
            ($tables // 0) == 2 &&
                ($columns // '') eq 'queue_id,prio,id,status,executed,delayed';
        };
        return 1 if $ready;

        warn "SHM spool V2: waiting for database migration\n" if $attempt == 1;
        $delay->() if $attempt < $attempts;
    }

    die "SHM spool V2: database schema is not ready; check core migration logs\n";
}

sub commit_worker_transactions {
    my ($user, $spool_dbh) = @_;
    # Commit job writes and callbacks before releasing the task lock.
    $user->commit;
    $spool_dbh->commit;
}

1;
