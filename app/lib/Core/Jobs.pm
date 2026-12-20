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

    my %settings = $task ? %{ $task->settings } : ();

    my @arr = get_service('UserService')->list_expired_services( admin => 1 );
    unless ( scalar @arr ) {
        return SKIP, { msg => 'Нет задач в данный момент' };
    }

    my $queue_id = get_service('SpoolQueue')->add(
        name       => 'Продление услуг',
        $settings{rate_limit} ? ( rate_limit => $settings{rate_limit} ) : (),
    );

    # list_expired_services orders by user_id, then user_service_id.
    my ( $user_id, $first_task_id );
    for ( @arr ) {
        say sprintf("%d %d %s %s",
            $_->{user_id},
            $_->{user_service_id},
            $_->{created},
            $_->{expire},
        );

        delete $_->{settings}; # do not save settings into event

        if ( !defined $user_id || $user_id != $_->{user_id} ) {
            $user_id = $_->{user_id};
            $first_task_id = undef;
        }
        my $id = $spool->add(
            user_id => $_->{user_id},
            prio => 50,
            queue_id => $queue_id,
            event => {
                name => 'SYSTEM',
                title => sprintf("Продление услуги (us_id=%d)", $_->{user_service_id} ),
                kind => 'Jobs',
                method => 'job_prolongate_event',
                task_id => $task->id,
                $first_task_id ? ( wait_for_user_tasks_since => $first_task_id ) : (),
            },
            settings => $_,
        );
        $first_task_id //= $id;
    }

    return SUCCESS, { msg => 'Задачи созданы', queue_id => $queue_id };
}

sub job_prolongate_event {
    my $self = shift;
    my $task = shift;

    unless ( $task && $task->settings && $task->settings->{user_service_id} ) {
        return undef, { error => 'No user_service_id in settings' };
    }

    my $user = $self->user;
    return FAIL, { error => 'User is locked' } unless $user->lock();
    my $us = $user->us( $task->settings->{user_service_id} );
    return SKIP, { msg => 'Service no longer exists' } unless $us;
    return FAIL, { error => 'UserService is locked' } unless $us->lock();
    return SKIP, { msg => 'Service no longer due for renewal' }
        unless $us->get_user_id == $user->id && $us->get_auto_bill
            && $us->get_status eq STATUS_ACTIVE && $us->has_expired;

    my $status = $us->lock_billing_dependencies;
    return $status, { error => 'Cannot lock service dependencies' } unless $status;
    $us->_touch;

    return SUCCESS, { msg => sprintf("Услуга продлена (us_id=%d)", $us->id) };
}

sub job_cleanup {
    my $self = shift;
    my $task = shift;

    get_service('us')->cleanup()->commit();
    get_service('SpoolHistory')->cleanup(); #auto commit
    get_service('SpoolQueue')->cleanup(); #auto commit
    get_service('Sessions')->cleanup(); # auto commit
    get_service('Statistics')->cleanup()->commit();
    get_service('Logs::Api')->cleanup(); # auto commit

    return SUCCESS, { msg => 'successful' };
}

sub job_make_forecasts {
    my $self = shift;
    my $task = shift;

    return undef, { error => 'This task must be run under admin' } unless $self->user->authenticated->is_admin;

    my $notify_cooldown = '1d';
    my %settings = $task ? %{ $task->settings } : ();

    $settings{days_before_notification} //= delete $settings{days};

    # check_period is a legacy alias for notify_cooldown
    my $cooldown = $settings{notify_cooldown} || $settings{check_period};
    if ( $cooldown && $cooldown =~ /^\d+[dmyHM]$/ ) {
        $notify_cooldown = $cooldown;
    }

    my $spool = get_service('spool');

    my $user_candidates = $self->user->pays->forecast_candidates(
        distinct_users => 1,
        $settings{days_before_notification} ? ( days => $settings{days_before_notification} ) : (),
        $settings{blocked} ? ( blocked => $settings{blocked} ) : (),
    );

    unless ( scalar @$user_candidates ) {
        return SKIP, { msg => 'Нет задач в данный момент' };
    }

    my $queue_id = get_service('SpoolQueue')->add(
        name       => 'Прогноз оплаты',
        $settings{rate_limit} ? ( rate_limit => $settings{rate_limit} ) : (),
    );

    for my $u ( @$user_candidates ) {
        $spool->add(
            user_id => $u->{user_id},
            prio => 110,
            queue_id => $queue_id,
            event => {
                name => 'SYSTEM',
                title => sprintf("Прогноз оплаты (user_id=%d)", $u->{user_id}),
                kind => 'Jobs',
                method => 'job_make_forecast_event',
                task_id => $task->id,
            },
            settings => {
                notify_cooldown => $notify_cooldown,
                days         => $settings{days_before_notification},
                blocked      => $settings{blocked},
            },
        );
    }

    return SUCCESS, { msg => 'Задачи созданы', queue_id => $queue_id };
}

sub job_make_forecast_event {
    my $self = shift;
    my $task = shift;

    my $u = $self->user;
    unless ( $u->lock() ) {
        return FAIL, { error => 'User is locked' };
    }

    # check_period is a legacy alias for notify_cooldown
    my $notify_cooldown = $task && ( $task->settings->{notify_cooldown} || $task->settings->{check_period} ) || '1d';

    if ( my $last_check_date = $u->get_settings->{forecast}->{last_check_date} ) {
        my $next_check_date = add_period( $last_check_date, $notify_cooldown );
        if ( now() lt $next_check_date ) {
            $self->logger->info("Пропускаем forecast для " . $u->id . ": следующий forecast разрешен после $next_check_date");
            return SKIP, { msg => 'Защита от частых уведомлений. Отложено до: ' . $next_check_date };
        }
    }

    my $ret = $u->pays->forecast(
        $task->settings->{days}    ? ( days    => $task->settings->{days}    ) : (),
        $task->settings->{blocked} ? ( blocked => $task->settings->{blocked} ) : (),
    );

    $u->set_settings({
        forecast => {
            last_check_date => now(),
        },
    });

    if ( $ret->{total} ) {
        $u->make_event( 'forecast', settings => { forecast => $ret } );
        return SUCCESS, { msg => 'Событе активировано. К оплате: '. $ret->{total} };
    }

    return SKIP, { msg => 'Пропуск, оплата не требуется' };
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

    unless ($settings{queue_id} || $settings{user_id}) {
        $settings{queue_id} = get_service('SpoolQueue')->add(
            name       => $settings{queue_name} || $task->event->{title},
            $settings{rate_limit} ? ( rate_limit => $settings{rate_limit} ) : (),
        );
    }

    for my $user ( @users ) {
        $spool->add(
            user_id => $user->{user_id},
            prio => $settings{prio} || $task->get_prio || 100,
            $settings{queue_id} ? ( queue_id => $settings{queue_id} ) : (),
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
