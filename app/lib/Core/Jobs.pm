package Core::Jobs;

use v5.14;
use parent 'Core::Base';
use Core::Base;
use Core::Const;
use Core::Utils qw(
    now
    add_period
);

sub job_prolongate {
    my $self = shift;
    my $task = shift;

    return undef, { error => 'This task must be run under admin' } unless $self->user->authenticated->is_admin;
    my $spool = get_service('spool');

    my @arr = get_service('UserService')->list_expired_services( admin => 1 );

    for ( @arr ) {
        say sprintf("%d %d %s %s",
            $_->{user_id},
            $_->{user_service_id},
            $_->{created},
            $_->{expire},
        );

        delete $_->{settings}; # do not save settings into event

        $spool->add(
            user_id => $_->{user_id},
            prio => 50,
            event => {
                name => 'SYSTEM',
                title => 'user service prolongate event',
                kind => 'Jobs',
                method => 'job_prolongate_event',
                task_id => $task->id,
            },
            settings => {
                %{ $_ },
            },
        );
    }

    return SUCCESS, { msg => 'successful', affected_count => scalar @arr };
}

sub job_prolongate_event {
    my $self = shift;
    my $task = shift;

    unless ( $task && $task->settings && $task->settings->{user_service_id} ) {
        return undef, { error => 'No user_service_id in settings' };
    }

    my $us = $self->user->us->id( $task->settings->{user_service_id} );
    unless ( $us->lock() ) {
        return FAIL, { error => 'UserService is locked' };
    }
    $us->touch;
    $us->commit;

    return SUCCESS, { msg => 'successful' };
}

sub job_cleanup {
    my $self = shift;
    my $task = shift;

    get_service('us')->cleanup();
    get_service('SpoolHistory')->cleanup()->commit();
    get_service('Sessions')->cleanup()->commit();

    return SUCCESS, { msg => 'successful' };
}

sub job_make_forecasts {
    my $self = shift;
    my $task = shift;

    return undef, { error => 'This task must be run under admin' } unless $self->user->authenticated->is_admin;

    my $check_period = '1d';
    my %settings;
    if ( $task ) {
        $settings{days_before_notification} = $task->settings->{days} || $task->settings->{days_before_notification};
        $settings{blocked} = $task->settings->{blocked};
        $check_period = $task->settings->{check_period} || '1d';
    }

    my $spool = get_service('spool');
    my $users = $self->user->items;

    my @affected;
    for my $u ( @$users ) {

        next if $self->_should_skip_forecast($u, $check_period);

        my $ret = $u->pays->forecast(
            $settings{days_before_notification} ? ( days => $settings{days_before_notification} ) : (),
            $settings{blocked} ? ( blocked => $settings{blocked} ) : (),
        );

        next unless $ret->{total};

        $spool->add(
            user_id => $u->id,
            prio => 110,
            event => {
                name => 'SYSTEM',
                title => 'user forecast event',
                kind => 'Jobs',
                method => 'job_make_forecast_event',
                task_id => $task->id,
            },
            settings => {
                check_period => $check_period,
            },
        );
        $spool->commit;

        push @affected, $u->id;
    }
    return SUCCESS, { msg => 'successful', user_matches => \@affected };
}

sub job_make_forecast_event {
    my $self = shift;
    my $task = shift;
    my $user = $self->user;

    return SUCCESS, { msg => 'forecast period has not elapsed' }
        if $self->_should_skip_forecast($user, $task && $task->settings->{check_period});

    $user->set_settings({
        forecast => {
            last_check_date => now(),
        },
    });
    $user->make_event( 'forecast' );
    return SUCCESS, { msg => 'successful' };
}

sub _should_skip_forecast {
    my $self = shift;
    my $user = shift;
    my $check_period = shift || '1d';

    $check_period = '1d' unless $check_period =~ /^\d+[dmyHM]$/;

    if ( my $last_check_date = $user->get_settings->{forecast}->{last_check_date} ) {
        my $next_check_date = add_period( $last_check_date, $check_period );
        if ( now() lt $next_check_date ) {
            $self->logger->info("Пропускаем forecast для " . $user->id . ": следующий forecast разрешен после $next_check_date");
            return 1;
        }
    }

    return 0;
}

sub job_users {
    my $self = shift;
    my $task = shift;

    return undef, { error => 'This task must be run under admin' } unless $self->user->authenticated->is_admin;

    my %settings = (
        %{ $task->event_settings },
        %{ $task->settings },
    );

    my @users = $self->user->list(
        where => {
            $settings{user_id} ? ( user_id => $settings{user_id} ) : (),
        },
    );

    my $spool = get_service('spool');
    for my $user ( @users ) {
        $spool->add(
            user_id => $user->{user_id},
            prio => $settings{prio} || $task->get_prio || 100,
            event => {
                name => 'TASK',
                title => $task->event->{title},
                server_gid => $task->event->{server_gid},
                task_id => $task->id,
            },
            settings => \%settings,
        );
    }
    return SUCCESS, { msg => 'successful' };
}

1;
