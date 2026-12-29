package Core::Statistics;

use v5.14;
use utf8;
use Time::HiRes ();
use parent 'Core::Base';
use Core::Base;
use Core::Utils qw(
    now
);
use Core::System::ServiceManager qw( get_service logger );

sub table { return 'statistics' };

# Счётчики дня — общие строки для всех клиентов. Внутри транзакции операции такая строка
# занята до commit: параллельные оплаты и заказы ждут друг друга и попадают во взаимоблокировку.
sub dbh { shift->dbh_auto_commit };

sub structure {
    return {
        date => {
            type => 'date',
            key => 1,
            title => 'дата',
        },
        kind => {
            type => 'text',
            title => 'контроллер',
        },
        field => {
            type => 'text',
            title => 'тип',
        },
        count => {
            type => 'number',
            title => 'кол-во',
        },
        sum => {
            type => 'number',
            title => 'сумма',
        },
        min => {
            type => 'number',
            title => 'минимальная сумма',
        },
        max => {
            type => 'number',
            title => 'максимальная сумма',
        },
        avg => {
            type => 'number',
            title => 'средняя сумма',
        },
    };
}

our $WORKER_V2 = 0;

sub add {
    my ($self, $kind, $field, $value) = @_;
    return unless defined $value;
    return if get_service('config')->local('dry_run');

    if ($WORKER_V2) {
        return $self->do(q{
            INSERT INTO shm_spool_accounting_outbox
              (event_type, stat_date, kind, field, stat_value, event_at)
            VALUES ('stat', ?, ?, ?, ?, NOW(6))
        }, now(), lc $kind, lc $field, $value + 0);
    }

    return $self->do(q{
        INSERT INTO statistics
        (`date`,`kind`,`field`,`count`,`sum`,`min`,`max`,`avg`)
        VALUES (?, ?, ?, 1, ?, ?, ?, ?)
        ON DUPLICATE KEY UPDATE
            count = count + 1,
            sum = sum + VALUES(sum),
            min = LEAST(min, VALUES(min)),
            max = GREATEST(max, VALUES(max)),
            avg = sum / count
    },
        now(),
        lc $kind,
        lc $field,
        $value + 0,
        $value + 0,
        $value + 0,
        $value + 0,
    );
}

# This connection is independent of the transaction that executed the task.
# Only committed events are visible. An event and its accounting update
# are deleted/committed atomically, so a failed batch can safely be replayed.
my %SHM_QUEUE_COL = (
    SUCCESS => 'cnt_success', FAIL => 'cnt_fail',
    DELAYED => 'cnt_delayed', STUCK => 'cnt_stuck',
    PAUSED => 'cnt_paused', SKIPPED => 'cnt_skipped',
);

sub _shm_apply_outbox_batch {
    my ($self, $db, $type) = @_;
    my $rows = $db->selectall_arrayref(q{
        SELECT id, queue_id, task_status, is_terminal, event_at
        FROM shm_spool_accounting_outbox FORCE INDEX (idx_shm_outbox_type)
        WHERE event_type = ?
        ORDER BY id LIMIT 64 FOR UPDATE SKIP LOCKED
    }, {Slice => {}}, $type);
    unless (@$rows) {
        $db->commit;
        return 0;
    }
    my @ids = map { $_->{id} } @$rows;
    my $ph = join(',', ('?') x @ids);
    if ($type eq 'stat') {
        my $groups = $db->selectall_arrayref(qq{
            SELECT stat_date, kind, field, COUNT(*) AS n,
                   SUM(stat_value) AS total,
                   MIN(stat_value) AS min_v, MAX(stat_value) AS max_v
            FROM shm_spool_accounting_outbox
            WHERE id IN ($ph)
            GROUP BY stat_date, kind, field
            ORDER BY stat_date, kind, field
        }, {Slice => {}}, @ids);
        for my $g (@$groups) {
            $db->do(q{
                INSERT INTO statistics
                (`date`,`kind`,`field`,`count`,`sum`,`min`,`max`,`avg`)
                VALUES (?, ?, ?, ?, ?, ?, ?, ? / ?)
                ON DUPLICATE KEY UPDATE
                    count = count + VALUES(count),
                    sum = sum + VALUES(sum),
                    min = LEAST(min, VALUES(min)),
                    max = GREATEST(max, VALUES(max)),
                    avg = sum / count
            }, undef, @$g{qw(stat_date kind field n total min_v max_v total n)});
        }
    } elsif ($type eq 'queue') {
        for my $r (@$rows) {
            my $col = $SHM_QUEUE_COL{$r->{task_status}}
                or die "SHM outbox: unknown task status";
            my $set = "last_executed_at = GREATEST(COALESCE(last_executed_at, ?), ?), $col = $col + 1";
            $set .= ', cnt_pending = GREATEST(cnt_pending - 1, 0)' if $r->{is_terminal};
            $db->do("UPDATE spool_queues SET $set WHERE id = ?",
                undef, $r->{event_at}, $r->{event_at}, $r->{queue_id});
            if ($r->{is_terminal}) {
                $db->do(q{
                    UPDATE spool_queues SET finished_at = COALESCE(finished_at, NOW())
                    WHERE id = ? AND cnt_pending = 0 AND cnt_stuck = 0
                      AND total_added > 0 AND finished_at IS NULL
                }, undef, $r->{queue_id});
            }
        }
    } else {
        die "SHM outbox: unexpected event type";
    }
    $db->do("DELETE FROM shm_spool_accounting_outbox WHERE id IN ($ph)", undef, @ids);
    $db->commit;
    return scalar @ids;
}

sub shm_flush_outbox {
    my $self = shift;
    # Throttle empty/contended polls. One batch of each kind per invocation.
    state $last_try = 0;
    state $db;
    state $last_warn = 0;
    my $t = Time::HiRes::time();
    return 0 if $t - $last_try < 0.075;
    $last_try = $t;
    my $lock = "CONCAT('shm.outbox.', LEFT(SHA2(DATABASE(),256),24))";
    my $held = 0;
    my $flushed = 0;
    my $ok = eval {
        if (!$db || !$db->ping) {
            eval { $db->disconnect if $db };
            $db = $self->dbh_new(AutoCommit => 0, RaiseError => 1,
                                 PrintError => 0, InactiveDestroy => 0);
            $db->do('SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED');
            $db->do('SET SESSION innodb_lock_wait_timeout = 1');
            $db->do('SET SESSION lock_wait_timeout = 2');
        }
        ($held) = $db->selectrow_array("SELECT GET_LOCK($lock,0)");
        if ($held) {
            # Do not hold statistics and spool_queues locks in the same transaction.
            for my $type ('queue','stat') {
                my $n = eval { $self->_shm_apply_outbox_batch($db, $type) };
                if ($@) {
                    my $err = $@;
                    $db->rollback;
                    if ($t - $last_warn >= 10) {
                        warn "SHM outbox deferred ($type): $err";
                        $last_warn = $t;
                    }
                } else {
                    $flushed += $n || 0;
                }
            }
            my ($released) = $db->selectrow_array("SELECT RELEASE_LOCK($lock)");
            die "SHM outbox cannot release advisory lock" unless $released;
            $held = 0;
        }
        $db->rollback; # leave the auxiliary connection without an open transaction
        1;
    };
    unless ($ok) {
        my $err = $@;
        eval { $db->rollback if $db };
        eval { $db->disconnect if $db }; # releases advisory lock on connection failure
        undef $db;
        if ($t - $last_warn >= 10) {
            warn "SHM outbox deferred: $err";
            $last_warn = $t;
        }
    }
    return $flushed;
}

my %PERIOD = (
    day   => '`date`',
    week  => 'DATE_SUB(`date`, INTERVAL WEEKDAY(`date`) DAY)',
    month => "DATE_FORMAT(`date`, '%Y-%m-01')",
    total => 'NULL',
);

# GET /admin/statistics?kind=pay&field=money:in:%&from=2026-01-01&to=2026-01-31&group=day
# без group — обычный список строк таблицы (limit/offset/filter/sort), как у логов
sub api_series {
    my ( $self, %args ) = @_;

    unless ( $args{group} ) {
        my $filter = ref $args{filter} eq 'HASH' ? $args{filter} : {};
        my $kind  = delete $args{kind};
        my $field = delete $args{field};    # в списке `field` — колонка даты для start/stop
        $filter->{kind}  = lc $kind  if length( $kind // '' );
        $filter->{field} = lc $field if length( $field // '' );
        $args{start} //= delete $args{from};
        $args{stop}  //= delete $args{to};
        return $self->SUPER::list_for_api( %args, filter => $filter );
    }

    my $period = $PERIOD{ $args{group} } // $PERIOD{day};

    my @where = (
        $args{from} ? '`date` >= ?' : '`date` >= CURDATE() - INTERVAL 30 DAY',
        $args{to}   ? '`date` <= ?' : '`date` <= CURDATE()',
    );
    my @bind = grep { defined } @args{qw(from to)};
    if ( length( $args{kind} // '' ) ) {
        push @where, '`kind` = ?';
        push @bind, lc $args{kind};
    }
    if ( length( $args{field} // '' ) ) {
        push @where, $args{field} =~ /%/ ? '`field` LIKE ?' : '`field` = ?';
        push @bind, lc $args{field};
    }

    my $rows = $self->dbh->selectall_arrayref( sprintf( q{
        SELECT %s AS `date`, `kind`, `field`,
               SUM(`count`) AS `count`, SUM(`sum`) AS `sum`, MIN(`min`) AS `min`, MAX(`max`) AS `max`,
               ROUND(SUM(`sum`) / NULLIF(SUM(`count`), 0), 2) AS `avg`
        FROM statistics
        WHERE %s
        GROUP BY 1, `kind`, `field`
        ORDER BY 1, `kind`, `field`
    }, $period, join( ' AND ', @where ) ), { Slice => {} }, @bind );

    $self->{_series_rows} = scalar @$rows;
    return @$rows;
}

sub found_rows {
    my $self = shift;
    return exists $self->{_series_rows} ? delete $self->{_series_rows} : $self->SUPER::found_rows();
}

sub put {
    my ( $self, %args ) = @_;
    my $count = $args{count} || 0;
    return $self->do(q{
        REPLACE INTO statistics
        (`date`,`kind`,`field`,`count`,`sum`,`min`,`max`,`avg`)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
    },
        $args{date},
        lc $args{kind},
        lc $args{field},
        $count,
        $args{sum} || 0,
        $args{min} || 0,
        $args{max} || 0,
        $count ? ( $args{sum} || 0 ) / $count : 0,
    );
}

sub cleanup {
    my $self = shift;
    my $days = cfg('billing')->{cleanup}->{Statistics} // 0;
    return $self unless $days;

    $self->_delete( where => {
        date => { '<', \[ 'NOW() - INTERVAL ? DAY', $days ] },
    });

    return $self;
}

1;