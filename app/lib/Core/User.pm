package Core::User;

use v5.14;

use parent 'Core::Base', 'Core::User::Passwd';
use Core::Base;
use Core::Utils qw(
    switch_user
    is_email
    passgen
    now
    get_cookies
    get_user_ip
    decode_json
    add_date_time
    hash_merge
    add_period
    round
    pluck
);
use Core::User::Captcha qw(
    gen_captcha
    verify_captcha
);
use Core::Const;

use MIME::Base32;

sub table { return 'users' };

sub structure {
    return {
        user_id => {
            type => 'number',
            key => 1,
            title => 'id пользователя',
        },
        partner_id => {
            type => 'number',
            hide_for_user => 1,
            title => 'id партнера',
            use_for_stats => 1,
            stats_mode => 'inc',
            stats_use_when_add => 1,
        },
        login => {
            type => 'text',
            title => 'логин',
            default => '',
            description => 'логин для авторизации',
        },
        password => {
            type => 'text',
            hide_for_user => 1,
            title => 'пароль',
            description => 'пароль пользователя',
        },
        type => {
            type => 'number',
            default => 0,
            hide_for_user => 1,
            enum => [0,1,2],
            title => 'тип пользователя',
            description => '0 - физ, 1 - юр, 2 - ип',
        },
        created => {
            type => 'now',
            title => 'дата создания',
            use_for_stats => 1,
            stats_mode => 'inc',
            stats_use_when_add => 1,
        },
        last_login => {
            type => 'date',
            title => 'дата последнего входа',
        },
        discount => {
            type => 'number',
            default => 0,
            title => 'персональная скидка',
        },
        balance => {
            type => 'number',
            default => 0,
            title => 'баланс',
        },
        credit => {
            type => 'number',
            default => 0,
            title => 'сумма кредита',
        },
        comment => {
            type => 'text',
            hide_for_user => 1,
            title => 'комментарии',
        },
        dogovor => {
            type => 'text',
            title => 'договор',
        },
        block => {
            type => 'number',
            default => 0,
            hide_for_user => 1,
            enum => [0,1],
            title => 'флаг блокировки',
            description => '0 - активен, 1 - заблокирован',
        },
        gid => {
            type => 'number',
            default => 2,
            hide_for_user => 1,
            title => 'группа',
            description => 'ссылка на user_groups.gid. По умолчанию 2 (обычные пользователи). 1 - системная группа админов',
        },
        perm_credit => {
            type => 'number',
            default => 0,
            hide_for_user => 1,
            enum => [0,1],
            title => 'флаг постоянного кредита',
        },
        full_name => {
            type => 'text',
            allow_update_by_user => 1,
            title => 'наименование клиента',
            description => 'произвольное значение',
        },
        can_overdraft => {
            type => 'number',
            default => 0,
            hide_for_user => 1,
            enum => [0,1],
            title => 'флаг разрешения ухода в минус',
            description => '1 - разрешено уходить в минус',
        },
        bonus => {
            type => 'number',
            default => 0,
            title => 'бонусы',
        },
        # Виртуальное поле для обратной совместимости со старой колонкой users.phone.
        # Реальные номера хранятся в accounts (тип 'phone'), см. set()/get_phone()/phones().
        phone => {
            type => 'text',
            allow_update_by_user => 1,
            title => 'номер телефона',
        },
        verified => {
            type => 'number',
            default => 0,
            hide_for_user => 1,
            enum => [0,1],
            title => 'флаг проверки клиента',
        },
        create_act => {
            type => 'number',
            default => 1,
            hide_for_user => 1,
            enum => [0,1],
            title => 'создавать акты',
        },
        settings => {
            type => 'json',
            value => {},
            hide_for_user => 1,
            title => 'настройки клиента',
        },
    };
}

sub init {
    my $self = shift;
    my %args = (
        @_,
    );

    unless ( $self->{user_id} ) {
        $self->{user_id} = $self->user_id;
    }

    return $self;
}

sub authenticated {
    my $self = shift;
    my $config = get_service('config');
    if ( my $user_id = $config->local('authenticated_user_id') ) {
        return get_service('user', _id => $user_id );
    } else {
        return $self;
    }
}

sub events {
    return {
        'registered' => {
            event => {
                title => 'new user created',
            },
        },
        'payment' => {
            event => {
                title => 'user payment',
                kind => 'UserService',
                method => 'activate_services',
            },
        },
        'receipt' => {
            event => {
                title => 'make receipt',
                kind => 'Cloud::Jobs',
                method => 'make_receipt',
            },
        },
        'bonus' => {
            event => {
                title => 'user payment with bonuses',
                kind => 'UserService',
                method => 'activate_services',
            },
        },
        'credit' => {
            event => {
                title => 'user payment by credit',
                kind => 'UserService',
                method => 'activate_services',
            },
        },
    };
}

sub auth_api_safe {
    my $self = shift;
    my %args = (
        login => undef,
        login_type => undef,
        password => undef,
        @_,
    );

    my $user = $self->auth( %args );
    unless ( $user ) {
        report->status( 401 );
        report->add_error('Incorrect login or password' );
        $self->set_user_fail_attempt( 'auth_api_safe', 180 ); # 5 auth/3 min
        return;
    }

    if ( $user->is_password_auth_disabled ) {
        report->status( 403 );
        report->add_error('Password authentication is disabled.');
        return undef;
    }

    my %user_settings = $user->settings;
    if ( $user_settings{strict_ip_mode} && $user_settings{ip} ) {
        if ( $user_settings{ip} ne get_user_ip() ) {
            report->status( 403 );
            report->add_error("Login from this IP is prohibited");
            return undef;
        }
    }

    my $otp = get_service('User::OTP');
    if ( $otp->get_enabled($user) ) {
        unless ( $args{otp_token} ) {
            return {
                login => $user->get_login,
                otp_required => 1,
                message => 'OTP token required'
            };
        }

        unless ( $otp->verify_token( $otp->get_secret($user), $args{otp_token} ) ) {
            my $backup_valid = 0;
            if ( $otp->get_backup_codes($user) ) {
                my @backup_codes = split(',', $otp->get_backup_codes($user));
                if ( grep { $_ eq $args{otp_token} } @backup_codes ) {
                    $backup_valid = 1;
                    @backup_codes = grep { $_ ne $args{otp_token} } @backup_codes;
                    $otp->set_settings($user, backup_codes => join(',', @backup_codes));
                }
            }

            unless ( $backup_valid ) {
                return {
                    msg => 'INVALID_OTP_TOKEN',
                    status => 'fail',
                };
            }
        }

        $otp->set_settings($user, verified_at => now());
    }

    my $session_id = $user->gen_session( login => $user->{login} )->{id};

    $user->set( last_login => now );

    return {
        id => $session_id,
    };
}

sub auth {
    my $self = shift;
    my %args = (
        login    => undef,
        login_type => undef,
        password => undef,
        skip_check_ip => 0,
        get_smart_args( @_ ),
    );

    $args{login} = lc( $args{login} );
    return undef unless $args{login} && $args{password};

    my $login = $self->logins->id( $args{login}, $args{login_type} );
    unless ( $login ) {
        return undef;
    }

    if ( $login->is_expired ) {
        $self->report->add_error('Account expired');
        return undef;
    }

    if ( !$args{skip_check_ip} && $login->is_ip_restricted ) {
        $self->report->add_error('Account restricted');
        return undef;
    }

    my $self = $self->id( $login->user_id );
    if ( $self->is_blocked ) {
        $self->report->add_error('Account blocked');
        return undef;
    }

    my $login_password = $login->get_password;
    my $password = $login_password || $self->get_password;
    return undef unless $password;

    unless ( $self->verify_password( $args{password}, $password, $login->get_login ) ) {
        $self->report->add_error('Incorrect login or password: ' . $login->get_login );
        return undef;
    }

    # Auto-upgrade to current scheme ($N$) on successful login
    if ( $password !~ /^\$\d+\$/ ) {
        my $new_password = $self->make_password( $args{password} );
        if ( $login_password ) {
            $login->set_password( $new_password );
        } else {
            $self->set( password => $new_password );
        }
    }

    $login->set_settings({
        auth => {
            date => now(),
            ip => get_user_ip,
        },
    });

    $self->{login} = $login;

    return $self;
}

sub render_mail_text {
    my $self = shift;
    my %args = (
        text => '',
        vars => {},
        @_,
    );

    my $text = defined $args{text} ? $args{text} : '';
    my %vars = %{ $args{vars} || {} };

    $text =~ s/\{\{\s*([a-zA-Z_]\w*)\s*\}\}/defined $vars{$1} ? $vars{$1} : ''/ge;

    return $text;
}

sub gen_session {
    my $self = shift;
    my %args = (
        usi => undef,
        login => undef,
        @_,
    );

    my $login = $args{login};

    my $session_id = get_service('sessions')->add(
        user_id => $self->id,
        settings => {
            $args{usi} ? ( usi => $args{usi} ) : (),
            $login ? ( account => { login => $login->get_login, type => $login->get_type } ) : (),
        },
    );

    return {
        id => $session_id,
    };
}

sub set_email {
    my $self = shift;
    my %args = (
        email => undef,
        @_,
    );

    my $email  = lc( $args{email} );
    unless ( is_email( $email ) ) {
        return { msg => 'is not email' };
    }

    my $login = $self->logins->id( $email, ['email'] );
    if ( $login ) {
        return { msg => 'already in use' };
    }

    $self->logins->add(
        login => $email,
        type => 'email',
        settings => {
            email => {
                verified => 0,
            },
        },
    );

    return { msg => 'Successful' };
}

sub get_emails {
    my $self = shift;

    my @emails;
    my $emails_logins = $self->logins->items( where => { type => 'email' } );
    for ( @$emails_logins ) {
        push @emails, {
            email          => $_->get_login,
            email_verified => $_->settings->{email}->{verified} // 0,
            is_primary => int ( $_->get_login eq $self->get_login ),
        };
    }
    @emails = sort { $b->{is_primary} <=> $a->{is_primary} } @emails;
    return @emails;
}

sub get_email {
    my $self = shift;

    my @emails = $self->get_emails;
    return scalar @emails ? @emails[0] : {};
}

sub verify_email {
    my $self = shift;
    my %args = (
        email => undef,
        code => undef,
        @_,
    );

    my $email = lc( $args{email} );
    unless ( is_email( $email ) ) {
        return { msg => 'is not email' };
    }

    # Scope the lookup to the current user, otherwise any authenticated
    # user could probe/verify or trigger mail to another user's email login.
    my $login = $self->logins->id( $email, ['email'], user_id => $self->id );
    unless ( $login ) {
        return { msg => 'email not found' };
    }

    if ( $login->settings->{email}->{verified} ) {
        return { msg => 'Email verified successfully' };
    }

    return $args{code} ?
        $self->email_verify_code_check( $login, $args{code} ) :
        $self->email_verify_code_send( $login );
}

sub email_verify_code_send {
    my $self = shift;
    my $login = shift;

    my $code = sprintf("%06d", int(rand(1000000)));
    my $expires = time() + 600;

    $login->set_settings({
        email_verify => {
            code => $code,
            expires => $expires,
        },
    });

    my $email = $login->get_login;

    my $project_name = cfg('company')->{name} || 'SHM';
    my %mail_vars = (
        code => $code,
        email => $email,
        project_name => $project_name,
    );

    my $subject = $self->render_mail_text(
        text => cfg('mail')->{email_verify}->{subject} || "$project_name - Код подтверждения email",
        vars => \%mail_vars,
    );

    my $message = $self->render_mail_text(
        text => cfg('mail')->{email_verify}->{message} || "Ваш код подтверждения: {{ code }}\n\nКод действителен 10 минут.",
        vars => \%mail_vars,
    );

    $self->send_mail_message(
        to => $email,
        subject => $subject,
        message => $message,
    );

    return { msg => 'Verification code sent' };
}

sub email_verify_code_check {
    my $self = shift;
    my $login = shift;
    my $code = shift;

    my $settings = $login->settings->{email_verify};
    unless ( $settings ) {
        return { msg => 'Code for email is not set' };
    }

    if ( $code ne $settings->{code} ) {
        return { msg => 'Invalid code' };
    }

    if ( $settings->{expires} && $settings->{expires} < time() ) {
        return { msg => 'Code expired' };
    }

    $login->set_settings({
        email => {
            verified => 1,
        },
        email_verify => undef,
    });

    return { msg => 'Email verified successfully' };
}

sub delete_email {
    my $self = shift;
    my %args = (
        email => undef,
        @_,
    );

    my $email = lc( $args{email} // '' );
    return { msg => 'Email not found' } unless $email;

    # Scope the lookup to the current user, otherwise any authenticated
    # user could delete another user's email login by guessing its address.
    my $login = $self->logins->id( $email, ['email'], user_id => $self->id );
    unless ( $login ) {
        return { msg => 'Email not found' };
    }

    $login->delete();

    return { msg => 'Successful' };
}

sub is_blocked { shift->get_block };

sub validate_attributes {
    my $self = shift;
    my $method = shift;
    my %args = @_;

    my $report = get_service('report');
    return 1 if $method eq 'set';
    return 1 if $self->authenticated->is_admin;

    unless ( $args{login} ) {
        $report->add_error('Login is empty');
    }
    unless ( $args{login}=~/^[\w\d@._-]+$/ ) {
        $report->add_error('Login is short or incorrect');
    }

    unless ( $args{password} ) {
        $report->add_error('Password is empty');
    }
    if ( length $args{password} < 6 ) {
        $report->add_error('Password is short');
    }

    return $report->is_success;
}

sub reg_api_safe {
    my $self = shift;
    my %args = (
        login => undef,
        login_type => 'login',
        password => passgen(16),
        partner_id => undef,
        @_,
    );

    my $allow_user_register_api = cfg('billing')->{allow_user_register_api} // 1;
    unless ( $allow_user_register_api ) {
        report->status( 403 );
        report->add_error("Registration of new users is prohibited");
        return undef;
    }

    if ( cfg('billing')->{allow_user_register_captcha} ) {
        unless ( $self->verify_captcha(
            token  => $args{captcha_token},
            answer => $args{captcha_answer},
        ) ) {
            report->status( 403 );
            report->add_error('Invalid captcha');
            return undef;
        }
    }

    if ( $args{login} && $self->check_exists_logins( login => $args{login} ) ) {
        report->status( 409 );
        report->add_error('Login already in use');
        return undef;
    }

    $self->set_user_fail_attempt( 'reg_api_safe', 3600 ); # 5 regs/hour

    return $self->reg(
        $args{login} ? ( login => $args{login} ) : (),
        $args{login_type} ? ( login_type => $args{login_type} ) : (),
        $args{password} ? ( password => $args{password} ) : (),
        $args{partner_id} ? ( partner_id => $args{partner_id} ) : (),
    );
}

sub reg {
    my $self = shift;
    my %args = (
        login => undef,
        login_type => 'login',
        password => undef,
        partner_id => undef,
        get_smart_args( @_ ),
    );

    $args{settings}{ip} = get_user_ip();

    my $password = $self->make_password( $args{password} ) if $args{password};

    my $partner_id = delete $args{partner_id} || get_cookies('partner_id');
    if ( $partner_id ) {
        $args{partner_id} = $partner_id if $self->id( $partner_id );
        delete $args{partner_id} if $partner_id == $self->id;
    }

    my $user = $self->create( %args, password => $password );
    unless ( $user ) {
        get_service('report')->add_error("Can't create new user");
        return undef;
    }

    if ( $args{login} ) {
        if ( $args{login_type} eq 'email' ) {
            unless ( is_email( $args{login} ) ) {
                get_service('report')->add_error("Incorrect email address");
                return undef;
            }
        }

        my $ret = $user->logins->add( login => $args{login}, type => $args{login_type} );
        unless ( $ret ) {
            get_service('report')->add_error("Can't create login");
            return undef;
        }
        $user->{login} = $user->logins->id( $args{login}, $args{login_type} );
    }

    $user->make_event( 'registered' );

    return $user;
}

sub check_exists_logins {
    my $self = shift;
    my %args = (
        login => undef,
        types => ['login','email','phone'],
        @_,
    );

    return undef unless $args{login};

    if ( my $login = $self->logins->id( $args{login}, $args{types} ) ) {
        return scalar $login->get;
    }

    return undef;
}

sub services {
    my $self = shift;
    return get_service('UserService', user_id => $self->id );
}

sub us {
    my $self = shift;
    my $usi = shift;
    return $self->srv('us', $usi ? ( _id => $usi ) : () );
}

sub storage {
    my $self = shift;
    return $self->srv('storage');
}

sub spool {
    my $self = shift;
    return $self->srv('spool');
}

sub spool_history {
    my $self = shift;
    return $self->srv('SpoolHistory');
}

sub mail {
    my $self = shift;
    return $self->srv('Transport::Mail');
}

sub set {
    my $self = shift;
    my %args = (
        get_smart_args( @_ ),
    );

    if ( $args{block} ) {
        get_service('sessions')->delete_user_sessions( user_id => $self->user_id );
    }

    if (( defined $args{credit} && $args{credit} > 0 && $self->get_credit != $args{credit} )
        || $args{perm_credit}
    ){
        $self->make_event( 'credit', settings => { credit => $args{credit} } );
    }

    if ( exists $args{phone} ) {
        $self->_set_legacy_phone( delete $args{phone} );
    }

    return %args ? $self->SUPER::set( %args ) : 1;
}

sub _set_legacy_phone {
    my $self = shift;
    my $phone = shift;

    return 1 unless defined $phone && length $phone;

    ( my $digits = $phone ) =~ s/\D+//g;
    return 1 unless length $digits;

    my $logins = $self->logins;
    return 1 if $logins->id( $digits, ['phone'], user_id => $self->id );

    return $logins->add( login => $phone, type => 'phone' );
}

sub set_balance {
    my $self = shift;
    my %args = (
        balance => 0,
        bonus => 0,
        @_,
    );

    my @keys = sort keys %args;
    my @values = @args{@keys};

    my $data = join(',', map { "$_=$_+?" } @keys);
    my $ret = $self->do("UPDATE users SET $data WHERE user_id=?", @values, $self->id);

    $self->reload() if $ret;

    return $ret;
}

sub set_bonus {
    my $self = shift;
    my %args = (
        bonus => 0,
        comment => undef,
        get_smart_args( @_ ),
    );

    return undef if !$args{bonus} || $args{bonus} == 0;

    my $bonus_id = $self->bonus->add( %args );

    $self->set_balance( bonus => $args{bonus} );
    $self->make_event( 'bonus', settings => { bonus_id => $bonus_id } ) if $args{bonus} > 0;

    return $bonus_id;
}

sub set_credit {
    my $self = shift;
    my $credit = shift;

    $self->make_event( 'credit', settings => { credit => $credit } ) if defined $credit && $credit > 0;
    return $self->set( credit => $credit );
}

# method for api
sub add_bonus {
    my $self = shift;
    my $bonus = shift;
    my $comment = shift;

    if ( $comment && !ref $comment ) {
        $comment = { msg => $comment };
    }

    return $self->set_bonus(
        bonus => $bonus,
        comment => $comment,
    );
}

sub payment {
    my $self = shift;
    my %args = (
        money => 0,
        currency => undef,
        uniq_key => undef,
        get_smart_args( @_ ),
    );

    if ( $args{user_id} ) {
        switch_user( $args{user_id} );
        $self = $self->id( $args{user_id} );
    }

    my $pays = $self->pays;

    if ( defined $args{uniq_key} && $args{uniq_key} ne '' ) {
        my ( $exists ) = $pays->_list(
            where => {
                user_id => $self->id,
                uniq_key => $args{uniq_key},
            },
            limit => 1,
        );
        return scalar $pays->id( $exists->{id} )->get if $exists;
    }

    my $pay_id;
    unless ( $pay_id = $pays->add( %args ) ) {
        get_service('report')->add_error("Can't make a payment");
        $self->logger->error( %args );
        return undef;
    }

    $self->set_balance( balance => $args{money} );
    $self->add_bonuses_for_partners( $args{money} ) if $args{money} && $args{money} > 0;

    $self->make_event( 'payment', settings => { pay_id => $pay_id } );

    my $srv_customlab_nalog = cfg('pay_systems')->{'srv_customlab_nalog'};
    if ( $srv_customlab_nalog && $srv_customlab_nalog->{enabled} ) {
        $self->make_event( 'receipt', settings => { pay_id => $pay_id } ) if $args{money} && $args{money} > 0;
    }

    return scalar $pays->id( $pay_id )->get;
}

sub recash {
    my $self = shift;

    my %before = $self->get;

    my $money_total = $self->pays->sum->{money} // 0;
    my $bonus_total = $self->bonus->sum->{bonus} // 0;

    my $wd_sum = $self->wd->sum // 0;
    my $wd_total = $wd_sum->{total};
    my $wd_bonus = $wd_sum->{bonus};

    my $balance = $money_total - $wd_total;
    my $bonus = $bonus_total - $wd_bonus;

    $self->set(
        balance => $balance,
        bonus => $bonus_total, # calc bonuses by the bonus table, because it also contains withdraws data
    );

    return {
        before => {
            balance => round( $before{balance} ),
            bonus => round( $before{bonus} ),
        },
        after => {
            balance => round( $self->balance ),
            bonus => round( $self->get_bonus ),
        },
        delta => {
            balance => round( $self->balance - $before{balance}),
            bonus => round( $self->get_bonus - $before{bonus}),
        }
    };
}

sub add_bonuses_for_partners {
    my $self = shift;
    my $payment = shift;

    if ( my $partner = $self->partner ) {
        my $percent = $partner->income_percent;
        my $bonus = $payment * $percent / 100;
        $partner->set_bonus( bonus => $bonus,
            comment => {
                from_user_id => $self->id,
                payment => $payment,
                percent => $percent,
            },
        ) if $bonus;
    }
}

sub delete {
    my $self = shift;
    my %args = (
        force => 0,
        get_smart_args( @_ ),
    );

    my $report = get_service('report');

    if ( $self->is_admin ) {
        $report->add_error("Can't delete admin");
        return undef;
    }

    unless ( $args{force} ) {
        if ( $self->get_balance ) {
            $report->add_error("Can't delete user with non-zero balance");
            return undef;
        }

        my @usi = $self->services->list_for_api();
        if ( scalar @usi ) {
            $report->add_error("Can't delete user with services");
            return undef;
        }
    }

    my @objects = qw(
        UserService
        withdraw
        bonus
        pay
        profile
        storage
        spool
        SpoolHistory
        sessions
        Acts
        ActsData
        promo
        User::Logins
    );

    get_service( $_, user_id => $self->id )->delete_all for @objects;

    return $self->SUPER::delete();
}

*pay = \&pays;

sub pays {
    my $self = shift;
    return $self->srv('pay');
}

sub has_payments {
    my $self = shift;
    return $self->pays->last ? 1 : 0;
}

sub has_withdraws {
    my $self = shift;
    return $self->wd->last ? 1 : 0;
}

sub has_services {
    my $self = shift;
    return $self->us->has_services;
}

sub bonus {
    my $self = shift;
    return get_service('bonus', user_id => $self->id );
}

*wd = \&withdraws;

sub withdraws {
    my $self = shift;
    return get_service('withdraw', user_id => $self->id );
}

sub promo {
    my $self = shift;
    return get_service('promo', user_id => $self->id );
}

sub is_admin {
    my $self = shift;

    my $group = $self->group;
    return $group && $group->get_is_admin ? 1 : 0;
}

# Группа пользователя (users.gid). undef, если gid не задан/равен 0, либо
# такой группы не существует (для обратной совместимости - как если бы
# группа не была задана вовсе).
sub group {
    my $self = shift;

    my $gid = $self->get_gid;
    return undef unless $gid;

    my $group = get_service('User::Groups', _id => $gid );
    return ( $group && $group->get ) ? $group : undef;
}

# Группа аккаунта (accounts.settings.gid), которым выполнен вход в
# текущем запросе (см. Core::User::auth и SHM.pm). Может ещё сильнее
# сузить права, выданные группой пользователя, но не расширить их.
sub account_group {
    my $self = shift;

    my $login = $self->{login} || return undef;
    my $gid = $login->get_settings->{gid};
    return undef unless $gid;

    my $group = get_service('User::Groups', _id => $gid );
    return ( $group && $group->get ) ? $group : undef;
}

# Итоговое решение по доступу к $uri методом $method.
# Если группа пользователя не задана/не найдена - это НЕ снимает проверку
# группы аккаунта: каждый уровень (пользователь, затем аккаунт) проверяется
# независимо, отсутствие ограничения на одном уровне не отменяет проверку
# другого (см. can_access ниже).
sub can_access {
    my $self = shift;
    my %args = (
        uri => undef,
        method => undef,
        @_,
    );

    if ( my $group = $self->group ) {
        return 0 unless $group->check( %args );
    }

    if ( my $account_group = $self->account_group ) {
        return 0 unless $account_group->check( %args );
    }

    return 1;
}

sub list_for_api {
    my $self = shift;
    my %args = (
        admin => 0,
        filter => {},
        where => {},
        @_,
    );

    if ( $args{filter}->{settings} ) {
        $args{where}->{settings} = { '-like' => delete $args{filter}->{settings} };
    }

    if ( $args{admin} ) {
        $args{where}->{user_id} = $args{user_id} if $args{user_id};
    } else {
        $args{where}->{user_id} = $self->id;
    }

    my @list = $self->SUPER::list_for_api( %args );
    # get_phone() below issues extra SELECTs on the same connection, which
    # would otherwise clobber FOUND_ROWS() before found_rows() is read.
    $self->{_found_rows_cache} = $self->SUPER::found_rows();

    for ( @list ) {
        $_->{phone} = $self->id( $_->{user_id} )->get_phone if $_->{user_id};
    }

    return @list;
}

sub found_rows {
    my $self = shift;
    return exists $self->{_found_rows_cache}
        ? delete( $self->{_found_rows_cache} )
        : $self->SUPER::found_rows();
}

sub _list {
    my $self = shift;
    my %args = (
        where => {},
        get_smart_args( @_ ),
    );

    unless ( exists $args{where}{ sprintf("%s.%s", $self->table, $self->get_table_key ) } ||
             exists $args{where}{ $self->get_table_key }
    ) {
        $args{where}->{block} //= 0;
    }

    return $self->SUPER::_list( %args );
}

sub profile {
    my $self = shift;

    my $profile = get_service("profile");
    my ( $item ) = $profile->_list(
        where => {
            user_id => $self->id,
        },
        limit => 1,
    );

    return %{ $item->{data} || {} };
}

sub auth_login { shift->{login} };

sub logins {
    my $self = shift;
    return $self->srv('User::Logins');
}

sub emails {
    my $self = shift;

    my $emails = $self->logins->filter(
        type => \('eq:email'),
        settings => { 'email.verified' => \'isTrue' },
    )->items;

    my $logins = pluck( $emails, 'get_login' ) || [];
    return wantarray ? @$logins : $logins;
}

sub email {
    my $self = shift;

    my ( $email ) = $self->emails;
    return $email;
}

sub phones {
    my $self = shift;

    my $phones = $self->logins->filter( type => \('eq:phone') )->items;

    my $logins = pluck( $phones, 'get_login' ) || [];
    return wantarray ? @$logins : $logins;
}

sub get_phone {
    my $self = shift;

    my @phones = $self->phones;
    return @phones ? join( ', ', @phones ) : undef;
}

*phone = \&get_phone;

sub referrals {
    my $self = shift;

    return $self->items(
        where => {
            partner_id => $self->id,
        },
    );
}

sub referrals_count {
    my $self = shift;

    my $ret = $self->count(
        fields => [''],
        where => {
            partner_id => $self->id,
        },
    );

    return $ret->{rows_count};
}

sub api_referrals {
    my $self = shift;
    return { total => $self->referrals_count };
}

sub switch {
    my $self = shift;
    my $user_id = shift;

    if ( my $user = $self->id( $user_id ) ) {
        switch_user( $user->id );
        return $user;
    }
    return undef;
}

sub delete_autopayment {
    my $self = shift;
    my %args = (
        pay_system => undef,
        @_,
    );

    my $pay_system = $args{pay_system};

    my $settings = $self->get_settings;

    if ($pay_system) {
        delete $settings->{pay_systems}->{$pay_system};
    } else {
        delete $settings->{pay_systems};
    }

    $self->set( settings => $settings );
    return {
        success => 1,
    }
}

sub income_percent {
    my $self = shift;

    my $percent = 0;

    my $p_settings = $self->get_settings->{partner};
    if ( exists $p_settings->{income_percent} ) {
        return $p_settings->{income_percent} || 0;
    }

    return cfg('billing')->{partner}->{income_percent} || 0;
}

sub list_autopayments {
    my $self = shift;

    my $ps = cfg('pay_systems') || return {};
    my $pay_systems = $self->get_settings->{pay_systems} || {};

    for ( keys %$pay_systems ) {
        delete $pay_systems->{ $_ } unless $ps->{ $_ }->{allow_recurring};
    }
    return $pay_systems || {};
}

sub has_autopayment {
    my $self = shift;
    return keys %{ $self->list_autopayments };
}

sub make_autopayment {
    my $self = shift;
    my $amount = shift;

    unless ( $amount ) {
        $self->logger->info("Пропускаем автоплатеж: отсутствует сумма");
        return 0;
    }

    if ( $self->get_settings->{deny_auto_payments} ) {
        $self->logger->info("Пропускаем автоплатеж: самозапрета (легаси вариант)");
        return 0;
    }

    my $auto_payments = hash_merge(
        $self->get_settings->{auto_payments},
        cfg('billing')->{auto_payments},
    );

    unless ($auto_payments->{enabled}) {
        $self->logger->info("Пропускаем автоплатеж: отключены в конфиге");
        return 0;
    }

    if ( my $max_amount = $auto_payments->{withdraw}->{max_amount} ) {
        if ( $amount > $max_amount ) {
            $self->logger->info("Пропускаем автоплатеж: ограничение максимальной суммы");
            return 0;
        }
    }

    if ( my $period = $auto_payments->{withdraw}->{period} ) {
        if ( my $last_payment_date = $auto_payments->{last_payment}->{date} ) {
            my $next_payment_date = add_period( $last_payment_date, $period );
            # Если сейчас раньше чем следующий платеж, выходим
            if ( now() lt $next_payment_date ) {
                $self->logger->info("Пропускаем автоплатеж: следующий платеж разрешен после $next_payment_date");
                return 0;
            }
        }
    }

    my $session_id = $self->gen_session->{id};
    my $transport = get_service('Transport::Http');

    my %pay_systems = %{ $self->list_autopayments };
    unless (%pay_systems) {
        $self->logger->info("Пропускаем автоплатеж: нет доступных платежных систем");
        return undef;
    }

    for my $name ( keys %pay_systems ) {
        my $response = $transport->http(
            url => sprintf("%s/shm/pay_systems/%s.cgi",
                cfg('api')->{url},
                $name,
            ),
            method => 'post',
            headers => {
                session_id => $session_id,
            },
            content => {
                action => 'payment',
                amount => $amount,
                $pay_systems{ $name },
            },
        );

        if ( $response->is_success ) {
            $self->set_settings({
                auto_payments => {
                    last_payment => {
                        ps_name => $name,
                        date => now(),
                        amount => $amount,
                    },
                },
            });
            $self->logger->info("Автоплатеж успешно совершен");
            return 1;
        }
    }
    $self->logger->info("Автоплатеж не прошел");
    return 0;
}

sub active_count {
    my $self = shift;

    if ( my $cnt = $self->cache->get('shm_active_users_count') ) {
        return $cnt;
    }

    my ($cnt) = $self->dbh->selectrow_array("
        SELECT COUNT(DISTINCT us.user_id)
        FROM user_services AS us
        INNER JOIN withdraw_history AS wd ON us.withdraw_id = wd.withdraw_id
        WHERE
            us.status = 'ACTIVE' AND
            us.expire IS NOT NULL AND
            (wd.bonus > 0 OR wd.total > 0)
        "
    );

    $self->cache->set('shm_active_users_count', $cnt, 86400);

    return $cnt || 0;
}

sub telegram { shift->srv('Transport::Telegram') };

sub partner {
    my $self = shift;

    my $partner_id = $self->get_partner_id;
    return undef unless $partner_id;

    return $self->id( $partner_id );
}

sub api_search_for_admins {
    my $self = shift;
    my %args = (
        admin => 0,
        limit => 25,
        offset => 0,
        text => '',
        @_,
    );

    return $self->list_for_api() unless $args{admin};

    my $text = $args{text} // '';
    $text =~ s/^\s+//;
    $text =~ s/\s+$//;

    return $self->list_for_api(%args) unless length $text;

    # Keep the same list API guardrails for limit.
    $args{limit} = int( $args{limit} // 25 );
    $args{limit} = 25   if $args{limit} < 0;
    $args{limit} = 25   if $args{limit} == 0 && !$args{admin};
    $args{limit} = 1000 if !$args{admin} && $args{limit} > 1000;

    my $order = $self->query_for_order(%args);

    # Find user_ids that have a matching login in the logins table
    my @matched_logins = $self->logins->_list(
        where => { login => { '-like' => "%$text%" } },
    );
    my @logins_user_ids = map { $_->{user_id} } @matched_logins;

    my @or_where = (
        { full_name => { '-like' => "%$text%" } },
        { sprintf('CAST(%s AS CHAR)', 'settings') => { '-like' => "%$text%" } },
    );

    push @or_where, { user_id => { '-in' => \@logins_user_ids } } if @logins_user_ids;
    push @or_where, { user_id => int($text) } if $text =~ /^\d+$/;

    my %where = (
        -OR => \@or_where,
    );

    return $self->_list(
        limit => $args{limit},
        offset => $args{offset},
        calc => 1,
        where => \%where,
        $order ? ( order => $order ) : (),
    );
}

1;
