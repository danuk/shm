package Core::Spool::WorkerMode;

use v5.14;
use Exporter 'import';
use Time::HiRes ();

our @EXPORT_OK = qw( worker_v2_enabled wait_for_v2_schema commit_worker_transactions drain_v2_outbox );

sub worker_v2_enabled {
    my $mode = $ENV{SHM_SPOOL_V2} // '1';
    $mode = '1' if $mode eq '';
    die "SHM_SPOOL_V2 must be 0 or 1\n" unless $mode eq '0' || $mode eq '1';
    return $mode eq '1';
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
            my ($outbox_index) = $db->selectrow_array(q{
                SELECT GROUP_CONCAT(column_name ORDER BY seq_in_index)
                FROM information_schema.statistics
                WHERE table_schema = DATABASE() AND table_name = 'shm_spool_accounting_outbox'
                  AND index_name = 'idx_shm_outbox_type' AND is_visible = 'YES'
            });
            ($tables // 0) == 2 &&
                ($columns // '') eq 'queue_id,prio,id,status,executed,delayed' &&
                ($outbox_index // '') eq 'event_type,id';
        };
        return 1 if $ready;

        warn "SHM spool V2: waiting for database migration\n" if $attempt == 1;
        $delay->() if $attempt < $attempts;
    }

    die "SHM spool V2: database schema is not ready; check core migration logs\n";
}

# Before switching ALL workers to legacy, apply already committed V2 accounting.
# Never delete the outbox or silently ignore a database error. A missing table
# is normal for a legacy installation that has never used V2.
sub drain_v2_outbox {
    my ($db, $flush, %opts) = @_;
    my $max_idle = $opts{max_idle} // 60;
    my $delay = $opts{delay} // sub { Time::HiRes::sleep(0.25) };
    local $db->{RaiseError} = 1;
    local $db->{PrintError} = 0;

    my ($exists) = $db->selectrow_array(q{
        SELECT COUNT(*) FROM information_schema.tables
        WHERE table_schema = DATABASE()
          AND table_name = 'shm_spool_accounting_outbox'
    });
    return 0 unless $exists;

    my $idle = 0;
    my $total = 0;
    while (1) {
        my ($pending) = $db->selectrow_array(q{
            SELECT EXISTS (SELECT 1 FROM shm_spool_accounting_outbox)
        });
        return $total unless $pending;
        die "SHM spool legacy: cannot drain V2 accounting outbox; check database and spool logs\n"
            if $idle >= $max_idle;
        my $flushed = $flush->() || 0;
        if ($flushed > 0) {
            $total += $flushed;
            $idle = 0;
        } else {
            ++$idle;
        }
        $delay->();
    }
}

sub commit_worker_transactions {
    my ($user, $spool_dbh) = @_;
    # Commit job writes and callbacks before releasing the task lock.
    $user->commit;
    $spool_dbh->commit;
}

1;
