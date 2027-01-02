#!/usr/bin/perl

use v5.14;
use SHM;
use Core::Sql::Data;
use Core::System::ServiceManager qw( get_service unregister_all );
use Try::Tiny;
use Core::Const;
use Core::Spool;
use Core::Utils qw(
    encode_json_perl
);
no warnings;

POSIX::setgid(33); # www-data
POSIX::setuid(33); # www-data

$| = 1;

my $TASK_TIMEOUT = $ENV{TASK_TIMEOUT} || 300; # 5 min

# SIGALRM handler: fires when a task exceeds $TASK_TIMEOUT seconds.
# The die is caught by Try::Tiny's catch block.
$SIG{ALRM} = sub { die "Task timeout: execution exceeded ${TASK_TIMEOUT}s\n" };

my $user = SHM->new( user_id => 1 );
$user->dbh->{RaiseError} = 1;
# Core::System::ServiceManager::setup();

sub connect_spool_dbh {
    return $user->dbh_new( AutoCommit => 0, RaiseError => 1, InactiveDestroy => 0 );
}

sub ensure_db_connections {
    my $spool_dbh = shift;
    my $config = get_service('config');
    my $local = $config->local;

    my $main_dbh = $local->{dbh};
    if ( !$main_dbh || !eval { $main_dbh->ping } ) {
        eval { $main_dbh->disconnect } if $main_dbh;
        if ( my $dbh_auto_commit = delete $local->{dbh_auto_commit} ) {
            eval { $dbh_auto_commit->disconnect };
        }

        my $new_dbh = Core::Sql::Data::db_connect(
            %{ $config->file->{config}{database} },
            attr => {
                RaiseError => 1,
                AutoCommit => 0,
                mysql_enable_utf8mb4 => 1,
                InactiveDestroy => 1,
            },
        ) or die "Can't reconnect to database\n";

        $config->local('dbh', $new_dbh );
    }

    if ( !$spool_dbh || !eval { $spool_dbh->ping } ) {
        eval { $spool_dbh->disconnect } if $spool_dbh;
        $spool_dbh = connect_spool_dbh();
    }

    return $spool_dbh;
}

my $task;
my $request_count = 0;
my $max_requests = 10000;
my $random_factor = int rand(11);
my $last_task_time = time();

say "SHM spool started at: " . localtime;

# Keep the queue row locked across commits performed by job code.
my $spool_dbh = connect_spool_dbh();
my $spool = Core::Spool->new( worker_dbh => $spool_dbh );

for (;;) {
    my $task_exists = 0;
    do {
        $task = undef;
        my $had_db_error = 0;
        try {
            $spool_dbh = ensure_db_connections( $spool_dbh );
            $spool->{worker_dbh} = $spool_dbh;

            alarm($TASK_TIMEOUT);
            ( $task ) = $spool->process_one();
            alarm(0);

            if ( ref $task ) {
                $task_exists = 1;
                $last_task_time = time();
                $request_count++;
                say encode_json_perl( $task );
            }
        } catch {
            alarm(0);
            my $error = $_;
            warn $error;

            if ( my $claimed = $spool->{claimed_task} ) {
                try {
                    $claimed->retry_task(
                        status => TASK_FAIL,
                        response => { error => $error },
                    );
                } catch {
                    warn "Failed to retry task: $_";
                    eval { $spool_dbh->disconnect } if $spool_dbh;
                    $spool_dbh = undef;
                    $had_db_error = 1;
                };
            }

            if ( $spool_dbh && !eval { $spool_dbh->ping } ) {
                eval { $spool_dbh->disconnect };
                $spool_dbh = undef;
                $had_db_error = 1;
            } elsif ( !$spool_dbh ) {
                $had_db_error = 1;
            }

            if ( !eval { $user->dbh->ping } ) {
                $had_db_error = 1;
            }
        };

        try {
            $user->commit;
        } catch {
            warn "Failed to commit job connection: $_";
            $had_db_error = 1;
        };

        if ( $spool_dbh ) {
            try {
                $spool_dbh->commit;
            } catch {
                warn "Failed to commit spool connection: $_";
                eval { $spool_dbh->disconnect };
                $spool_dbh = undef;
                $had_db_error = 1;
            };
        }

        unregister_all();
        sleep 1 if $had_db_error && !defined $task;
    } while defined $task;

    if ( $request_count >= $max_requests ) {
        say "SHM spool restarting after $request_count requests at: " . localtime;
        exec $0 or die "Cannot restart: $!";
    }

    unless ($task_exists) {
        if ( time() - $last_task_time >= 60 ) {
            try {
                $user->dbh->selectrow_array(
                    "SELECT SLEEP(?)",
                    undef, 10 + $random_factor
                );
            } catch {
                warn "Idle sleep interrupted: $_";
                sleep 1;
            };
        } else {
            sleep 1;
        }
    }
}

exit 0;
