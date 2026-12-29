package Core::USObject;

use v5.14;
use parent 'Core::Base';
use Core::Base;
use Core::Const;
use Core::Utils qw(
    now
    passgen
    switch_user
    sum_period
    round
);

use Core::Billing;

sub table { return 'user_services' };

sub structure {
    return {
        user_service_id => {
            type => 'number',
            key => 1,
            title => 'id услуги пользоватея',
        },
        user_id => {
            type => 'number',
            auto_fill => 1,
            hide_for_user => 1,
            title => 'id пользователя услуги',
        },
        service_id => {
            type => 'number',
            required => 1,
            title => 'id услуги',
        },
        service => {
            type => 'json',
            virtual => 1,
        },
        auto_bill => {
            type => 'number',
            default => 1,
            hide_for_user => 1,
            enum => [0,1],
            title => 'флаг работы биллинг',
            description => '0 - биллинг выключен для услуги, 1 - включен',
        },
        withdraw_id => {
            type => 'number',
            hide_for_user => 1,
            title => 'id списания',
        },
        created => {
            type => 'now',
            title => 'дата создания услуги пользователя',
            readOnly => 1,
            use_for_stats => 1,
            stats_mode => 'inc',
            stats_use_when_add => 1,
            stats_group_by => 'service_id',
        },
        expire => {
            type => 'date',
            title => 'дата истечения услуги пользователя',
        },
        status_before => {
            type => 'text',
            default => STATUS_INIT,
            hide_for_user => 1,
            title => 'предыдущий статус услуги',
            readOnly => 1,
        },
        status => {
            type => 'text',
            default => STATUS_INIT,
            enum => [
                STATUS_INIT,
                STATUS_WAIT_FOR_PAY,
                STATUS_PROGRESS,
                STATUS_ACTIVE,
                STATUS_BLOCK,
                STATUS_REMOVED,
                STATUS_ERROR,
            ],
            title => 'статус услуги',
            readOnly => 1,
        },
        next => {
            type => 'number',
            title => 'id следующей услуги',
            description => '-1 - услуга будет удалена',
        },
        parent => {
            type => 'number',
            title => 'id родительской услуги',
        },
        category => { # virtual field (gets from join)
            type => 'text',
            allow_update_by_user => 0,
            hide_for_user => 1,
            title => 'категория услуги',
        },
        settings => {
            type => 'json',
            value => {},
            hide_for_user => 1,
            title => 'произвольные настройки услуги',
        },
        description => { # virtual field
            type => 'text',
            virtual => 1,
            title => 'заметка пользователя об услуге',
        },
    };
}

sub _list {
    my $self = shift;
    my %args = (
        @_,
    );

    unless ( exists $args{where}{ sprintf("%s.%s", $self->table, $self->get_table_key ) } ||
             exists $args{where}{ $self->get_table_key }
    ) {
        $args{where}{status} //= {'!=', STATUS_REMOVED};
    }
    delete $args{where}{status} if $args{where}{status} eq 'ANY';
    return $self->SUPER::_list( %args );
}

# количество услуг по статусам одним запросом (для дашборда):
# { statuses => { ACTIVE => 10, BLOCK => 2, … }, total => без REMOVED, total_all => все }
sub statuses {
    my $self = shift;
    my $rows = $self->dbh->selectall_arrayref( sprintf( 'SELECT `status`, COUNT(*) FROM %s GROUP BY `status`', $self->table ) );
    my %statuses = map { $_->[0] => $_->[1] + 0 } @$rows;
    my $total_all = 0;
    $total_all += $_ for values %statuses;
    return {
        statuses  => \%statuses,
        total     => $total_all - ( $statuses{ STATUS_REMOVED() } // 0 ),
        total_all => $total_all,
    };
}

sub list_for_api {
    my $self = shift;
    my %args = (
        @_,
    );

    $args{fields} = q(
        user_services.*,
            JSON_OBJECT(
                'name', services.name,
                'cost', services.cost,
                'category', services.category
            ) AS service,
        JSON_UNQUOTE(JSON_EXTRACT(user_services.settings, '$.description')) AS `description`
    );
    $args{join} = { table => 'services', using => ['service_id'] };
    $args{where}{category} = $args{category} if $args{category};

    my @arr = $self->SUPER::list_for_api( %args );
    return @arr;
}

sub settings {
    my $self = shift;
    my $data = shift;

    if ( $data && ref( $data ) eq 'HASH' ) {
        $self->res->{settings} = { %{ $self->settings }, %{ $data } };
        return $self;
    }

    return $self->res->{settings}//={};
}

sub settings_save {
    my $self = shift;
    $self->set( settings => $self->settings );
}

sub add {
    my $self = shift;
    my %args = (
        service_id => undef,
        @_,
    );

    my $service = get_service( 'service', _id => $args{service_id} );
    unless ( $service ) {
        logger->warning("Can't create us for a non-existent service: $args{service_id}");
        $self->srv('report')->add_error( "Can't create us for a non-existent service" );
        return undef;
    }

    my $usi = $self->SUPER::add( %args );
    return $self->srv('us', _id => $usi );
}

sub api_add_description {
    my $self = shift;
    my %args = (
        description => undef,
        @_,
    );

    return undef unless $self->id;

    $self->settings( { description => $args{description} } );
    $self->settings_save();

    $args{fields} = q(
        user_services.*,
        JSON_UNQUOTE(JSON_EXTRACT(user_services.settings, '$.description')) AS `description`
    );
    $args{where}{user_service_id} = $self->id;

    my @arr = $self->SUPER::list_for_api( %args );
    return @arr;
}

sub can_delete {
    my $self = shift;
    my %args = (
        allow_delete_active => 0,
        @_,
    );

    return 1 if $self->get_status eq STATUS_ACTIVE && $args{allow_delete_active};
    return 1 if $self->get_status eq STATUS_BLOCK ||
                $self->get_status eq STATUS_WAIT_FOR_PAY;
    return 0;
}

sub delete {
    my $self = shift;
    my %args = (
        force => 0,
        @_,
    );

    $self->_lock_for_billing or return undef;
    unless ( $self->can_delete( allow_delete_active => $args{force} ) ) {
        $self->srv('report')->add_error( "Can't delete service with status: " . $self->get_status );
        return undef;
    }

    $self->make_expired;
    $self->_touch( EVENT_REMOVE );

    return scalar $self->get;
}

sub delete_force { shift->delete( force => 1 ) };

sub has_expired {
    my $self = shift;

    return 0 unless $self->get_expire;
    return int( $self->get_expire le now );
}

sub parent_has_expired {
    my $self = shift;

    if ( my $parent = $self->parent ) {
        return $parent->has_expired;
    }
    return 0;
}

sub parent {
    my $self = shift;

    return undef unless $self->get_parent;
    return $self->srv('us', _id => $self->get_parent );
}

sub top_parent {
    my $self = shift;

    my $root = $self->parent;
    return $self unless $root;

    while ( my $obj = $root->parent ) { $root = $obj };
    return $root;
}

sub children {
    my $self = shift;
    my %args = (
        parent => $self->id,
        @_,
    );
    return $self->items( where => { %args } );
}

sub has_children {
    my $self = shift;
    my @arr = $self->list( where => { parent => $self->id }, limit => 1 );
    return scalar @arr;
}

sub has_services {
    my $self = shift;
    my %args = (
        where => {},
        limit => 1,
        @_,
    );

    my @arr = $self->list( %args );
    return scalar @arr;
}

sub has_services_active { shift->has_services( where => { status => STATUS_ACTIVE } ) };
sub has_services_block  { shift->has_services( where => { status => STATUS_BLOCK } ) };
sub has_services_unpaid { shift->has_services( where => { status => STATUS_WAIT_FOR_PAY } ) };
sub has_services_progress { shift->has_services( where => { status => STATUS_PROGRESS } ) };
sub has_services_removed { shift->has_services( where => { status => STATUS_REMOVED } ) };

sub child_by_category {
    my $self = shift;
    my $category = shift;

    my $ret = get_service('service')->list( where => { category => $category } );
    return undef unless $ret;

    my $child = first_item $self->children(
        service_id => { -in => [ keys %{ $ret } ] },
    );
    return undef unless $child;

    return $self->srv('us', _id => $child->id );
}

*withdraws = \&withdraw;
*wd = \&withdraw;

sub withdraw {
    my $self = shift;
    return undef unless $self->get_withdraw_id;
    return $self->srv('wd', _id => $self->get_withdraw_id, usi => $self->id );
}

sub wd_total_composite {
    my $self = shift;

    my $total = 0;

    if ( my $wd = $self->withdraw ) {
        $total += $wd->get_total;
    }

    for ( @{$self->children} ) {
        $total += $_->wd_total_composite;
    }

    return $total;
}

sub data_for_transport {
    my $self = shift;
    my %args = (
        @_,
    );

    my ( $ret ) = $self->srv('UserService')->
        res( { $self->id => scalar $self->get } )->with('settings','services','withdraws')->get;

    return SUCCESS, {
        %{ $ret },
    };
}

sub domains {
    my $self = shift;
    return $self->srv('domain')->get_domain( user_service_id => $self->id );
}

sub domain {
    my $self = shift;

    my $domain_id = $self->settings->{domain_id};
    return undef unless $domain_id;;

    return $self->srv('domain', _id => $domain_id );
}

sub add_domain {
    my $self = shift;
    my %args = (
       domain_id => undef,
       @_,
    );

    return $self->srv('domain', _id => $args{domain_id} )->add_to_service( user_service_id => $self->id );
}

sub billing {
    if ( my $config = get_service('config', _id => 'billing') ) {
        return ucfirst lc $config->get_data->{type} || 'Simpler';
    }
    return "Simpler";
}

# The owner and root are locked. Check every record the recursive payment
# will touch before spending anything. A broken tree cannot be fixed by retry.
sub lock_billing_dependencies {
    my ( $self, $seen ) = @_;
    return undef if $seen->{ $self->id }++;
    if ( $self->get_withdraw_id ) {
        my $wd = $self->withdraw or return undef;
        return FAIL unless $wd->lock();
        return undef unless $wd->get_user_id == $self->get_user_id && $wd->get_user_service_id == $self->id;

        # prolongate can switch to an existing period and update its end date.
        if ( $wd->paid && $self->has_expired && !$self->get_next ) {
            if ( my %row = $wd->next ) {
                my $next = $self->srv('wd', _id => $row{withdraw_id}, usi => $self->id ) or return undef;
                return FAIL unless $next->lock();
                return undef unless $next->get_user_id == $self->get_user_id && $next->get_user_service_id == $self->id;
            }
        }
    }
    for my $child ( @{ $self->children } ) {
        my $us = $self->id( $child->id ) or return undef;
        return FAIL unless $us->lock();
        return undef unless $us->get_user_id == $self->get_user_id;
        my $status = $us->lock_billing_dependencies( $seen );
        return $status unless $status;
    }
    return SUCCESS;
}

sub _lock_for_billing {
    my $self = shift;
    my $user = Core::Billing::lock_user( $self->user ) or return undef;
    if ( $self->lock() && $self->get_user_id == $user->id ) {
        my $status = $self->lock_billing_dependencies;
        return $user if $status;
        unless ( defined $status ) {
            report->add_error('Invalid service or withdrawal');
            return undef;
        }
    }
    report->status( 408 );
    report->add_error('User service or withdrawal is locked');
    return undef;
}

# Просмотр/обработка услуг
sub touch {
    my $self = shift;
    $self->_lock_for_billing or return undef;
    return $self->_touch( @_ );
}

# The caller has already locked the profile and service.
sub _touch {
    my $self = shift;
    my $e = shift || EVENT_PROLONGATE;
    my %args = (
        allow_partial_period => 0,
        get_smart_args( @_ ),
    );

    switch_user( $self->get_user_id );
    return $self->process_service_recursive( $e, %args );
}

sub touch_api {
    my $self = shift;
    my $e = shift || EVENT_PROLONGATE;

    $self->touch( $e ) or return undef;
    return scalar $self->get;
}

sub category {
    my $self = shift;

    return $self->service->category;
}

sub commands_by_event {
    my $self = shift;
    my $e = shift;

    return get_service('Events')->get_events(
        name => $e,
        category => $self->category,
    );
}

sub is_commands_by_event {
    my $self = shift;
    my $e = shift;

    my @commands = $self->commands_by_event( $e );
    return scalar @commands;
}

sub is_paid {
    my $self = shift;

    if ( my $withdraw = $self->withdraw ) {
        return 1 if $withdraw->get_withdraw_date;
    }
    return 0;
}

sub is_will_be_changed { shift->get_next > 0 ? 1 : 0 };
sub is_will_be_deleted { shift->get_next < 0 ? 1 : 0 };

sub allow_event_by_status {
    my $event = shift || return undef;
    my $status = shift || return undef;

    return undef if $status eq STATUS_REMOVED;

    return 1 if $status eq STATUS_PROGRESS;
    return 1 if $event eq EVENT_CHANGED;
    return 1 if $event eq EVENT_CHANGED_TARIFF;

    my %event_by_status = (
        (EVENT_CREATE) => [STATUS_WAIT_FOR_PAY, STATUS_INIT],
        (EVENT_NOT_ENOUGH_MONEY) => [STATUS_INIT],
        (EVENT_PROLONGATE) => [STATUS_ACTIVE],
        (EVENT_BLOCK) => [STATUS_ACTIVE],
        (EVENT_ACTIVATE) => [STATUS_BLOCK],
        (EVENT_REMOVE) => [STATUS_ACTIVE, STATUS_BLOCK],
    );

    return undef unless exists $event_by_status{ $event };

    for ( @{ $event_by_status{ $event } } ) {
        return 1 if $_ eq $status;
    }

    return undef;
}

sub make_commands_by_event {
    my $self = shift;
    my $e = uc shift;
    my %args = (
        @_,
    );

    return undef unless allow_event_by_status( $e, $self->status() );

    my @commands = $self->commands_by_event( $e );
    return undef unless @commands;

    # STATUS_PROGRESS не для всех событий
    $self->status( STATUS_PROGRESS, event => $e ) if status_by_event( $e );

    $args{settings}{user_service_id} = $self->id + 0;
    $args{settings}{server_id} //= $self->settings->{server_id} + 0 if $self->settings->{server_id};

    for ( @commands ) {
        my $prio = delete $_->{settings}->{prio} // 10;

        $self->spool->add(
            %args,
            event => $_,
            prio => $prio,
        );
    }
    return scalar @commands;
}

sub spool {
    my $self = shift;
    return $self->srv('spool') ;
}

sub has_children_progress {
    my $self = shift;

    for ( @{$self->children()} ) {
        return 1 if $_->get_status eq STATUS_PROGRESS;
    }
    return 0;
}

sub event {
    my $self = shift;
    my $e = shift;

    if ( $self->has_children_progress ) {
        $self->status( STATUS_PROGRESS, event => $e );
        return SUCCESS;
    }

    unless ( $self->make_commands_by_event( $e ) ) {
        $self->set_status_by_event( $e );
    }

    return SUCCESS;
}

sub cur_event {
    my $self = shift;

    my $status = $self->get_status;
    my $status_before = $self->get_status_before;

    return undef if $status ne STATUS_PROGRESS;

    if ( $status_before eq STATUS_INIT ) {
        return EVENT_CREATE;
    } elsif ( $status_before eq STATUS_WAIT_FOR_PAY ) {
        return EVENT_ACTIVATE;
    } elsif ( $status_before eq STATUS_ACTIVE ) {
        return EVENT_PROLONGATE if $self->wd->paid;
        return EVENT_BLOCK;
    } elsif ( $status_before eq STATUS_BLOCK ) {
        return EVENT_ACTIVATE;
    }
    return undef;
}

sub last_event {
    my $self = shift;

    my $status = $self->get_status;
    my $status_before = $self->get_status_before;

    if (      $status_before eq STATUS_INIT && $status eq STATUS_ACTIVE ) {
        return EVENT_CREATE;
    } elsif ( $status_before eq STATUS_INIT && $status eq STATUS_WAIT_FOR_PAY  ) {
        return EVENT_NOT_ENOUGH_MONEY;
    } elsif ( $status_before eq STATUS_ACTIVE && $status eq STATUS_ACTIVE ) {
        return EVENT_PROLONGATE;
    } elsif ( $status_before eq STATUS_ACTIVE && $status eq STATUS_BLOCK ) {
        return EVENT_BLOCK;
    } elsif ( $status_before eq STATUS_WAIT_FOR_PAY && $status eq STATUS_ACTIVE ) {
        return EVENT_ACTIVATE;
    } elsif ( $status_before eq STATUS_BLOCK && $status eq STATUS_ACTIVE ) {
        return EVENT_ACTIVATE;
    } elsif ( $status_before eq STATUS_BLOCK && $status eq STATUS_REMOVED ) {
        return EVENT_REMOVE;
    }
    return undef;
}

sub api_spool_commands {
    my $self = shift;
    my %args = (
        user_id => undef,
        user_service_id => $self->id,
        @_,
    );

    my @arr = $self->spool->list_by_settings( user_service_id => $args{user_service_id} );
    return @arr;
}

sub has_spool_command {
    my $self = shift;

    my @arr = $self->spool->list_by_settings( user_service_id => $self->id );
    return scalar @arr;
}

sub spool_exists_command {
    my $self = shift;
    my %args = (
        user_service_id => $self->id,
        @_,
    );

    my ( $command ) = $self->spool->list_by_settings( %args );
    return $command ? 1 : 0;
}

sub child_status_updated {
    my $self = shift;
    my %child = (
        id => undef,
        status => undef,
        event => undef,
        @_,
    );

    return $self->get_status if $self->get_status ne STATUS_PROGRESS;

    my %chld_by_statuses = map { $_->get_status => 1 } @{$self->children};

    if (( $chld_by_statuses{ $child{status} } && scalar keys %chld_by_statuses == 1 ) ||
        ( scalar keys %chld_by_statuses == 0 && $child{status} eq STATUS_REMOVED )) {
        # All children is ready (or removed) and now we can run parent command
        unless ( $self->make_commands_by_event( $child{event} ) ) {
            $self->set_status_by_event( $child{event} );
        }
    }

    return $self->get_status;
}

sub status_by_event {
    my $event = shift;

    if ( $event eq EVENT_BLOCK ) {
        return STATUS_BLOCK;
    } elsif ( $event eq EVENT_REMOVE ) {
        return STATUS_REMOVED;
    } elsif ( $event eq EVENT_NOT_ENOUGH_MONEY ) {
        return STATUS_WAIT_FOR_PAY;
    } elsif ( $event eq EVENT_CREATE || $event eq EVENT_ACTIVATE || $event eq EVENT_PROLONGATE ) {
        return STATUS_ACTIVE;
    }
    return undef;
}

sub set_status_by_event {
    my $self = shift;
    my $event = shift;

    # не для всех событий меняем статус
    my $status = status_by_event( $event );
    return $self->get_status unless $status;

    if (    $self->get_status ne $status &&
            $self->get_status ne STATUS_ERROR &&
            $event ne EVENT_PROLONGATE
        ) {
        $self->make_commands_by_event( EVENT_CHANGED,
            settings => {
                status => {
                    before => $self->get_status_before,
                    after => $status,
                },
            },
        );
    }

    return $self->status( $status, event => $event );
}

sub status {
    my $self = shift;
    my $status = shift;
    my %args = (
        event => undef,
        @_,
    );

    if ( $args{event} eq EVENT_PROLONGATE ) {
        $self->set( status_before => $self->get_status );
        # PROGRESS — промежуточный вызов (ждём дочерние услуги), считаем только итоговый
        $self->_stats_status( 'event:prolongate' ) if defined $status && $status ne STATUS_PROGRESS;
        return $self->get_status;
    }

    if ( defined $status &&
        $self->get_status ne $status &&
        $self->get_status ne STATUS_REMOVED
    ) {
        my $status_old = $self->get_status;

        logger->info( sprintf('Set new status for service: [usi=%d,si=%d,e=%s,status=%d]',
                $self->id, $self->get_service_id, $args{event}, $status ) );

        my $status_before;
        if ($self->get_status ne STATUS_PROGRESS && $self->get_status ne STATUS_ERROR ) {
            $status_before = $self->get_status;
        };

        $self->set(
            $status_before ? ( status_before => $status_before ) : (),
            status => $status
        );

        # переходы статуса по дням: status:block, status:active:from=block, status:removed:service_id=N
        if ( $status ne STATUS_PROGRESS ) {
            my $from = $status_old eq STATUS_PROGRESS ? $self->get_status_before : $status_old;
            $self->_stats_status( "status:$status", $from );
        }

        if ( $status eq STATUS_REMOVED ) {
            if ( my $wd = $self->withdraw ) {
                if ( $wd->unpaid ) {
                    $self->set( withdraw_id => undef );
                    $wd->delete_unpaid( $self->id );
                }
            }

            $self->srv('storage')->delete( usi => $self->id );

            if ( my $server = $self->server ) {
                $server->services_count_decrease;
                $self->settings( { server_id => undef } )->settings_save();
            }
        }

        if ( my $parent = $self->parent ) {
            $parent->child_status_updated(
                id => $self->id,
                status => $status,
                event => $args{event},
            );
        }
    }
    return $self->get_status;
}

# статистика по услугам: общий счётчик, «из какого статуса» и разрез по тарифу
sub _stats_status {
    my ( $self, $name, $from ) = @_;
    my $stats = $self->srv('statistics');
    $stats->add( $self->kind, $name, 1 );
    $stats->add( $self->kind, "$name:from=$from", 1 ) if defined $from && length $from;
    $stats->add( $self->kind, sprintf( '%s:service_id=%s', $name, $self->get_service_id ), 1 ) if $self->get_service_id;
}

sub service {
    my $self = shift;
    return get_service('service', _id => $self->get_service_id);
}

*services = \&service;

sub make_expired {
    my $self = shift;

    return 0 if $self->get_status eq STATUS_REMOVED;
    return 0 if $self->has_expired;

    $self->set( expire => now );
}

sub finish {
    my $self = shift;
    my %args = (
        money_back => 1,
        get_smart_args( @_ ),
    );

    return 0 if $self->get_status ne STATUS_ACTIVE;
    return 0 if $self->has_expired;

    if ( $self->make_expired ) {
        $self->money_back if $args{money_back};
        return 1;
    }

    return 0;
}

*block = \&block_force;

sub block_force {
    my $self = shift;
    my %args = (
        auto_bill => undef,
        get_smart_args( @_ ),
    );

    $self->_lock_for_billing or return undef;
    if ( $self->get_status eq STATUS_ACTIVE ) {
        $self->set( auto_bill => int $args{auto_bill} ) if defined $args{auto_bill};
        $self->_touch( EVENT_BLOCK_FORCE );
    }

    return scalar $self->get;
}

*activate = \&activate_force;

sub activate_force {
    my $self = shift;
    my %args = (
        auto_bill => undef,
        get_smart_args( @_ ),
    );

    my $user = $self->_lock_for_billing or return undef;
    local get_service('config')->local->{user_id} = $user->id;

    if ($self->get_status eq STATUS_BLOCK) {
        $self->set( auto_bill => int $args{auto_bill} ) if defined $args{auto_bill};

        if ( $self->has_expired ) {
            my $event = Core::Billing::prolongate( $self, force => 1 );
            if ( $event ne EVENT_ACTIVATE ) {
                report->add_error('Not enough money') unless $event;
                return;
            }
        }
        $self->_touch( EVENT_ACTIVATE_FORCE );
    }

    return scalar $self->get;
}

sub set_status_manual {
    my $self = shift;
    my %args = (
        status => undef,
        @_,
    );

    if ($args{status} eq STATUS_ACTIVE ||
        $args{status} eq STATUS_BLOCK ) {
        $self->set( status => $args{status} );
    }

    return scalar $self->get;
}

sub gen_store_pass {
    my $self = shift;
    my $len = shift || 10;

    unless ( $self->settings->{password} ) {
        $self->settings(
            { password => passgen( $len ) },
        );
        $self->settings_save;
    }

    return $self->settings->{password};
}

sub items {
    my $self = shift;
    my %args = (
        where => {},
        get_smart_args( @_ ),
    );

    $args{fields} = '*,user_services.next as next';
    $args{join} = { table => 'services', using => ['service_id'] };

    return $self->SUPER::items( %args );
}

sub list_for_delete {
    my $self = shift;

    my $days_blocked = cfg('billing')->{cleanup}->{ $self->kind }->{block} // 10;
    my $days_wait_for_pay = cfg('billing')->{cleanup}->{ $self->kind }->{wait_for_pay} // 10;

    my @query;

    if ( $days_blocked ) {
        push @query, {
            parent => undef,
            auto_bill => 1,
            status => STATUS_BLOCK,
            expire => {
                '<', \[ 'NOW() - INTERVAL ? DAY', $days_blocked ],
            },
        };
    }

    if ( $days_wait_for_pay ) {
        push @query, {
            parent => undef,
            auto_bill => 1,
            status => STATUS_WAIT_FOR_PAY,
            created =>{
                '<', \[ 'NOW() - INTERVAL ? DAY', $days_wait_for_pay ],
            },
        };
    }

    return [] unless @query;

    return $self->items(
        admin => 1,
        where => { -OR => \@query },
    );
}

sub server {
    my $self = shift;

    my $server_id = $self->settings->{server_id};
    return undef unless $server_id;

    my $server = get_service('server', _id => $server_id );
    return undef unless $server;

    return $server;
}

sub name {
    my $self = shift;

    my $service = $self->service;

    return $service->convert_name(
        $service->name,
        $self->get_settings, # do not use $self->settings because it exists in user_services
    );
}

sub with_name {
    my $self = shift;

    $self->res->{name}//= $self->name;
    return $self;
}

sub api_set {
    my $self = shift;
    my %args = (
        @_,
    );

    my %allowed_fields = (
        admin => 1,
        auto_bill => 1,
        next => 1,
        settings => 1,
    );

    for ( keys %args ) {
        delete $args{ $_ } unless $allowed_fields{ $_ };
    }

    # Клиент не может назначить бесплатную услугу тарифом на следующий период:
    # иначе бесплатный период (cost = 0) продлевается бесконечно.
    # next = -1 (удалить услугу) и next = 0 (сбросить) остаются разрешёнными.
    if ( defined $args{next} && !get_service('user')->authenticated->is_admin ) {
        my $next_id = int( $args{next} );
        if ( $next_id > 0 ) {
            my $next_service = $self->srv('service', _id => $next_id );
            unless ( $next_service && $next_service->get_cost && $next_service->get_cost > 0 ) {
                logger->warning(
                    sprintf "Denied next=%s (free service) for user service: %s", $args{next}, $self->id
                );
                report->status( 403 );
                report->add_error('The next service must not be free');
                return undef;
            }
        }
    }

    return $self->SUPER::api_set( %args );
}

sub change {
    my $self = shift;
    my %args = (
        service_id => undef,
        finish_active => 1,
        allow_partial_period => 0,
        skip_check_allow_to_order => 0,
        get_smart_args( @_ ),
    );

    return undef unless $self->id;

    my $service = $self->srv('service', _id => $args{service_id} );
    unless ( $service ) {
        logger->error("Can't change us to non exists service: $args{service_id}");
        return undef;
    }

    my $user = $self->_lock_for_billing or return undef;
    local get_service('config')->local->{user_id} = $user->id;

    # Смена тарифа на бесплатный доступна только администратору. Иначе клиент
    # переключается на бесплатную услугу (в том числе из статуса BLOCK) и
    # пользуется ей бесконечно: order_only_once тут не помогает, эта проверка
    # живёт только в Core::Service::price_list, а change её не вызывает.
    unless ( $args{skip_check_allow_to_order} || get_service('user')->authenticated->is_admin ) {
        unless ( $service->get_cost && $service->get_cost > 0 ) {
            logger->warning(
                sprintf "Denied change to free service %s for user service: %s", $args{service_id}, $self->id
            );
            report->status( 403 );
            report->add_error('Switching to a free service is not allowed');
            return undef;
        }

        # Тот же критерий, что и при заказе (create): архивные, скрытые
        # и одноразовые (order_only_once, уже использованные) тарифы не должны
        # быть доступны клиенту в обход price_list.
        unless ( $service->price_list_check_allow_to_order ) {
            logger->warning(
                sprintf "Denied change to service %s (prohibited for order) for user service: %s", $args{service_id}, $self->id
            );
            report->status( 403 );
            report->add_error('The service is prohibited for registration');
            return undef;
        }
    }

    # Запрет смены тарифа клиентом для категорий из config billing.change_deny_categories
    # (массив или строка через запятую, % — любая подстрока, как в LIKE).
    # Действует в обе стороны: ни сменить тариф услуги такой категории, ни перевести в неё другую.
    # Администратору разрешено всё. Нет ключа в конфиге — поведение прежнее.
    unless ( get_service('user')->authenticated->is_admin ) {
        my $deny = [];
        if ( my $config = get_service('config', _id => 'billing') ) {
            my $v = $config->get_data->{change_deny_categories};
            $deny = ref $v eq 'ARRAY' ? $v : [ split /\s*,\s*/, ( $v // '' ) ];
        }
        my @masks = map { my $re = join '.*', map { quotemeta } split /%/, $_, -1; qr/\A$re\z/ } grep { defined && length } @$deny;
        if ( @masks ) {
            for my $category ( $self->category, $service->category ) {
                next unless defined $category;
                next unless grep { $category =~ $_ } @masks;
                logger->warning( sprintf "Denied change of user service %s to service %s: category %s is in change_deny_categories",
                    $self->id, $args{service_id}, $category );
                report->status( 403 );
                report->add_error('Changing the tariff is not allowed for this service');
                return undef;
            }
        }
    }

    $self->set( next => $service->id );

    if ( $self->get_status eq STATUS_WAIT_FOR_PAY || $self->get_status eq STATUS_BLOCK ) {
        Core::Billing::switch_to_next_service( $self,
            allow_partial_period => $args{allow_partial_period},
        );
    } elsif ( $self->get_status eq STATUS_ACTIVE ) {
        $self->finish if $args{finish_active};
    } else {
        return undef;
    }

    $self->_touch( EVENT_PROLONGATE, %args );
    return 1;
}

sub create {
    my $self = shift;
    my %args = (
        service_id => undef,
        end_date => undef,
        check_allow_to_order => 1,
        check_exists => undef,
        check_exists_unpaid => undef,
        check_category => undef,
        get_smart_args( @_ ),
    );

    my $service = get_service('service', _id => $args{service_id} );
    unless( $service ) {
        report->add_error('service not exists:', $args{service_id} );
        return undef;
    }

    # Eligibility and existing orders must be checked under the same lock as payment.
    my $user = Core::Billing::lock_user( $self->user, $args{user_id} ) or return undef;

    if ( $args{check_allow_to_order} && !$user->authenticated->is_admin
            && !$service->price_list_check_allow_to_order ) {
        report->status( 403 );
        report->add_error('The service is prohibited for registration' );
        return undef;
    }

    if ( $args{check_exists} || $args{check_exists_unpaid} || $args{check_category} ) {
        my ( $list ) = $user->us->list(
            where => {
                $args{check_exists_unpaid} ? ( status => STATUS_WAIT_FOR_PAY ) : (),
                -OR => [
                    $args{check_exists} ? ( service_id => $args{service_id} ) : (),
                    $args{check_category} ? ( category => { -like => $args{check_category} } ) : (),
                ],
            },
            join => { table => 'services', using => ['service_id'] },
            parent => undef,
            limit => 1,
        );
        return $user->us( $list->{user_service_id} ) if $list;
    }

    switch_user( $self->user_id );
    my $us = Core::Billing::create_service_locked( $user, %args ) or return undef;
    if ( $us->get_expire && $args{end_date} ) {
        $us->set( expire => $args{end_date} );
    }
    return $us;
}

sub create_for_api {
    my $self = shift;

    my $us = $self->create( @_ ) or return undef;

    my ( $ret ) = get_service('UserService')->list_for_api(
        usi => $us->id,
    );

    return $ret;
}

sub create_for_api_safe {
    my $self = shift;
    my %args = (
        service_id => undef,
        @_,
    );

    $self->set_user_fail_attempt( 'create_for_api_safe', 600 ); # 5 orders/10 mins

    my $us = $self->create_for_api(
        service_id => $args{service_id},
        check_allow_to_order => 1,
    ) or return undef;

    $self = $self->id( $us->{user_service_id} );

    return $self ? {
        name => $self->name,
        $self->get,
    } : undef;
}

sub make_custom_event {
    my $self = shift;
    my %args = (
        event => 'custom',
        name => '',
        title => 'custom event',
        prio => 100,
        delay => 0,
        template_id => undef,
        transport => undef,
        settings => {},
        get_smart_args( @_ ),
    );

    my $server = $self->server;
    unless ($args{transport} && $args{template_id}) {
        return undef unless $server;
    }

    return $self->srv('spool')->create(
        prio => $args{prio} || 100,
        $args{delay} ? ( delayed => $args{delay}, executed => now ) : (), # set executed for calculating next run
        event => {
            name => $args{name} || $args{event},
            title => $args{title},
        },
        settings => {
            %{ $args{settings} || {} },
            $args{transport} ? (transport => lc $args{transport}) : (),
            $args{template_id} ? (template_id => $args{template_id}) : (),
            $server ? (server_id => $self->server->id) : (),
            user_service_id => $self->id,
        },
    );
}

sub recalc {
    my $self = shift;
    my %args = (
        get_smart_args( @_ ),
    );

    unless ( $self->id ) {
        for ( @{$self->items} ) {
            $_->recalc( %args );
        }
        return;
    }

    my $user = $self->_lock_for_billing or return undef;
    local get_service('config')->local->{user_id} = $user->id;
    return if $self->get_status eq STATUS_REMOVED;

    if ( my $wd = $self->withdraw ) {
        return unless $wd->unpaid;
        my %new_wd = Core::Billing::calc_withdraw( $self->billing, $self->service->get, %args );
        delete @new_wd{ qw/ withdraw_id create_date end_date withdraw_date user_id service_id user_service_id/ };
        $wd->set( %new_wd );
        $self->_touch();
    }

    return;
}

sub add_period_by_money {
    my $self = shift;
    my $money = shift || 0;

    return undef if $self->status ne STATUS_ACTIVE;
    return undef if $money <= 0;

    return undef unless $self->withdraw;
    my %wd = $self->withdraw->get;

    my $cost = round( $wd{cost} - $wd{cost} * $wd{discount} / 100 );

    my $period = Core::Billing::calc_period_by_total(
        $self->billing,
        cost => $cost,
        period => $self->service->get_period,
        total => $money,
    );
    return undef unless $period > 0; # Honest возвращает '0.00', Simpler - '0.0000'

    my $months = sum_period( $wd{months}, $period );

    my $expire_date = Core::Billing::calc_end_date_by_months(
        $self->billing,
        $wd{withdraw_date},
        $months,
    );

    $self->withdraw->set(
        months => $months,
        total => $wd{total} + $money,
        end_date => $expire_date,
    );

    $self->set( expire => $expire_date );
    $self->user->set_balance( balance => -$money );
    $self->make_commands_by_event( EVENT_PROLONGATE );

    return 1;
}

sub cleanup {
    my $self = shift;

    my $arr = $self->list_for_delete();
    for my $us ( @$arr ) {
        logger->debug( sprintf("Cleanup us: %d %d %s %s",
                $us->user_id,
                $us->id,
                $us->get_created,
                $us->get_expire,
            )
        );
        next unless $us->lock();
        $us->delete;
        $us->commit;
    }
    return $self;
}

1;
