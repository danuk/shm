#!/usr/bin/perl

use v5.14;
use SHM;
use Time::HiRes ();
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

my $task;
my $request_count = 0;
my $max_requests = 10000;
my $random_factor = int rand(11);
my $last_task_time = time();

say "SHM spool started at: " . localtime;

# Keep the queue row locked across commits performed by job code.
my $spool_dbh = $user->dbh_new( AutoCommit => 0, RaiseError => 1, InactiveDestroy => 0 );
my $spool = Core::Spool->new( worker_dbh => $spool_dbh );

# Opt-in until the new dispatch and accounting paths are integration-tested.
my $worker_v2 = ($ENV{SHM_SPOOL_V2} // '') eq '1';
if ($worker_v2) {
    get_service('statistics');
    $Core::Spool::WORKER_V2 = 1;
    $Core::Statistics::WORKER_V2 = 1;
}

for (;;) {
    my $task_exists = 0;
    do {
        $task = undef;
        try {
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
                $claimed->retry_task(
                    status => TASK_FAIL,
                    response => { error => $error },
                );
            }
        };

        if ($worker_v2) {
            # Keep accounting failures outside the delivery retry path.
            my $flushed = eval { get_service('statistics')->shm_flush_outbox() };
            warn "SHM outbox: $@" if $@;
            $last_task_time = time() if $flushed;
        }

        $spool_dbh->commit;
        unregister_all();
    } while defined $task;

    if ( $request_count >= $max_requests ) {
        say "SHM spool restarting after $request_count requests at: " . localtime;
        exec $0 or die "Cannot restart: $!";
    }

    unless ($task_exists) {
        if ( time() - $last_task_time >= 60 ) {
            $user->dbh->selectrow_array(
                "SELECT SLEEP(?)",
                undef, 10 + $random_factor
            );
        } else {
            $worker_v2 ? Time::HiRes::sleep(0.020 + rand(0.030)) : sleep 1;
        }
    }
}

exit 0;
