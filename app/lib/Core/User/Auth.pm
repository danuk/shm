package Core::User::Auth;

use v5.14;

use Core::Base;
use Core::Utils qw(
    is_email
    passgen
    now
    get_cookies
    get_user_ip
    print_header
    session_id_cookie_clear
    random_string
    sha256_hex
    to_query_string
);
use Math::Random::Secure qw(rand);
use URI;

sub authenticated {
    my $self = shift;
    my $config = get_service('config');
    if ( my $user_id = $config->local('authenticated_user_id') ) {
        return get_service('user', _id => $user_id );
    } else {
        return $self;
    }
}

# Logout: terminate the session the request came with and expire the
# `session_id` cookie. OAuth2/Telegram logins hand the session to the client
# only as an HttpOnly cookie, which client JS cannot remove - without this
# a "logged out" browser stayed authorized until the cookie expired.
# Only sessions of the current user are deleted: a stale cookie of another
# user next to a `session-id` header is left alone (it is just expired here).
sub logout_api {
    my $self = shift;

    my $sessions = get_service('sessions');
    my $deleted = 0;
    my %seen;
    for my $session_id ( $ENV{HTTP_SESSION_ID}, get_cookies('session_id') ) {
        next if !$session_id || $seen{ $session_id }++;
        my $session = $sessions->validate( session_id => $session_id ) or next;
        next unless $session->user_id == $self->id;
        $session->delete;
        $deleted++;
    }

    print_header( cookie => session_id_cookie_clear() );
    return {
        msg => 'Successful',
        sessions_deleted => $deleted,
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

    my $api_config = cfg('api');
    if ( $api_config->{allow_user_register_email} && is_email( $args{login} ) ) {
        my $email = $user->logins->id( $args{login}, ['email'], user_id => $user->id );
        unless ( $email && $email->settings->{email}->{verified} ) {
            return {
                email_validation_required => 1,
                email => $args{login},
                email_validation => $api_config->{register_email_validation}
                    // 'code',
            };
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
        my $saved;
        if ( $login_password || lc($login->get_login) ne lc($self->get_login // '') ) {
            $saved = $login->set_password( $args{password} );
        } else {
            $saved = $self->set( password => $self->make_password( $args{password} ) );
        }
        unless ( defined $saved ) {
            $self->report->add_error('Unable to upgrade password');
            return undef;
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

    my $email = $login->get_login;
    return undef unless $self->_limit_security_email_send( $email );

    my $code = sprintf("%06d", int(rand(1000000)));
    my $expires = time() + 600;

    my $saved = $login->set_settings({
        email_verify => {
            code => $code,
            expires => $expires,
            attempts => 0,
        },
        email_verify_link => undef,
    });
    unless ( defined $saved ) {
        report->add_error('Unable to save email verification code');
        return undef;
    }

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

    my $sent = $self->send_mail_message(
        to => $email,
        subject => $subject,
        message => $message,
    );
    unless ( $sent ) {
        report->add_error('Unable to send email verification code');
        return undef;
    }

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

    if ( $settings->{expires} && $settings->{expires} < time() ) {
        return { msg => 'Code expired' };
    }

    if ( ($settings->{attempts} // 0) >= 5 ) {
        return { msg => 'Too many verification attempts' };
    }

    if ( !defined $settings->{code} || $code ne $settings->{code} ) {
        my $saved = $login->set_settings({
            email_verify => { attempts => ($settings->{attempts} // 0) + 1 },
        });
        unless ( defined $saved ) {
            report->add_error('Unable to save email verification attempt');
            return undef;
        }
        return { msg => 'Invalid code' };
    }

    my $saved = $login->set_settings({
        email => {
            verified => 1,
        },
        email_verify => undef,
        email_verify_link => undef,
    });
    unless ( defined $saved ) {
        report->add_error('Unable to verify email');
        return undef;
    }

    return { msg => 'Email verified successfully' };
}

sub email_verify_link_url {
    my $url = cfg('cli')->{url};
    my $uri = $url ? URI->new($url) : undef;
    unless ( $uri && ($uri->scheme // '') =~ /^https?$/ && $uri->can('host') && $uri->host ) {
        report->status( 400 );
        report->add_error('Client URL is required for email verification links');
        return undef;
    }
    my $template = cfg('mail')->{email_verify_link}->{message};
    if ( $template && $template !~ /\{\{\s*link\s*\}\}/ ) {
        report->add_error('Email verification link template must contain {{ link }}');
        return undef;
    }
    return $uri;
}

sub email_verify_link_send {
    my $self = shift;
    my $login = shift;

    my $uri = email_verify_link_url() or return undef;
    my $template = cfg('mail')->{email_verify_link}->{message};

    my $email = $login->get_login;
    return undef unless $self->_limit_security_email_send( $email );
    my $token = random_string(48);
    $uri->fragment( to_query_string({ verify_email => $email, token => $token }) );
    my $saved = $login->set_settings({
        email_verify_link => {
            token_hash => sha256_hex($token),
            expires => time() + 3600,
        },
        email_verify => undef,
    });
    unless ( defined $saved ) {
        report->add_error('Unable to save email verification link');
        return undef;
    }

    my $project_name = cfg('company')->{name} || 'SHM';
    my %vars = ( link => $uri->as_string, email => $email, project_name => $project_name );
    my $subject = $self->render_mail_text(
        text => cfg('mail')->{email_verify_link}->{subject} || "$project_name - Подтверждение email",
        vars => \%vars,
    );
    my $message = $self->render_mail_text(
        text => $template || "Подтвердите email по ссылке: {{ link }}\n\nСсылка действительна в течение часа.",
        vars => \%vars,
    );
    unless ( $self->send_mail_message( to => $email, subject => $subject, message => $message ) ) {
        report->add_error('Unable to send email verification link');
        return undef;
    }
    return { msg => 'Verification link sent' };
}

sub email_verify_link_check {
    my $self = shift;
    my %args = ( email => undef, token => undef, @_ );

    unless ( $args{email} && is_email($args{email}) && defined $args{token} && $args{token} =~ /^[a-zA-Z0-9]{48}$/ ) {
        report->status( 400 );
        report->add_error('Invalid email verification link');
        return undef;
    }

    my $login = $self->logins->id( lc($args{email}), ['email'] );
    unless ( $login && $login->lock( timeout => 3 ) ) {
        report->status( 400 );
        report->add_error('Invalid email verification link');
        return undef;
    }
    my $settings = $login->settings->{email_verify_link} || {};
    unless ( $settings->{token_hash} && $settings->{expires} && $settings->{expires} > time()
        && $settings->{token_hash} eq sha256_hex($args{token}) ) {
        report->status( 400 );
        report->add_error('Invalid or expired email verification link');
        return undef;
    }
    my $saved = $login->set_settings({
        email => { verified => 1 },
        email_verify_link => undef,
        email_verify => undef,
    });
    unless ( defined $saved ) {
        report->add_error('Unable to verify email');
        return undef;
    }
    return { msg => 'Email verified successfully' };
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

    my $api_config = cfg('api');
    my $allow_user_register_api = $api_config->{allow_user_register} // 1;
    my $email_required = $api_config->{allow_user_register_email};
    unless ( $allow_user_register_api || $email_required ) {
        report->status( 403 );
        report->add_error("Registration of new users is prohibited");
        return undef;
    }

    my $email_validation = $api_config->{register_email_validation} || 'code';
    return undef unless $self->_reg_api_validate_email( \%args, $email_required, $email_validation );

    if ( $email_required && defined $args{code} ) {
        return $self->_reg_api_confirm_email( \%args );
    }

    if ( $api_config->{allow_user_register_captcha} ) {
        unless ( $self->verify_captcha(
            token  => $args{captcha_token},
            answer => $args{captcha_answer},
        ) ) {
            report->status( 403 );
            report->add_error('Invalid captcha');
            return undef;
        }
    }

    # With registration disabled, only verify an existing account using its password.
    if ( !$allow_user_register_api || ( $args{login} && $self->check_exists_logins( login => $args{login} ) ) ) {
        return $self->_reg_api_existing_email( \%args, $email_validation ) if $email_required;
        report->status( 409 );
        report->add_error('Login already in use');
        return undef;
    }

    $self->set_user_fail_attempt( 'reg_api_safe', 3600 ); # 5 regs/hour

    my $user = $self->reg(
        $args{login} ? ( login => $args{login} ) : (),
        $args{login_type} ? ( login_type => $args{login_type} ) : (),
        $args{password} ? ( password => $args{password} ) : (),
        $args{partner_id} ? ( partner_id => $args{partner_id} ) : (),
    );
    return $user unless $user && $email_required;

    return $self->_reg_api_send_email_verification( $user, $args{login}, $email_validation );
}

sub _reg_api_validate_email {
    my ( $self, $args, $email_required, $email_validation ) = @_;

    if ( defined $args->{code} && !$email_required ) {
        report->status( 400 );
        report->add_error('Email verification is not enabled');
        return undef;
    }
    if ( $email_required && $email_validation ne 'code' && $email_validation ne 'link' ) {
        report->status( 400 );
        report->add_error('Invalid email verification method');
        return undef;
    }
    if ( defined $args->{code} && $email_validation ne 'code' ) {
        report->status( 400 );
        report->add_error('Email verification by code is not enabled');
        return undef;
    }

    if ( $email_required ) {
        unless ( $args->{login} && is_email( $args->{login} ) ) {
            report->status( 400 );
            report->add_error('Valid email is required for registration');
            return undef;
        }
        $args->{login} = lc $args->{login};
        $args->{login_type} = 'email';
        return undef if $email_validation eq 'link' && !email_verify_link_url();
    }
    return 1;
}

sub _reg_api_email_user {
    my ( $self, $args ) = @_;

    $self->set_user_fail_attempt( 'reg_api_safe', 3600 );
    my $user = $self->auth(
        login => $args->{login},
        login_type => 'email',
        password => $args->{password},
    );
    unless ( $user ) {
        report->status( 401 );
        report->add_error('Incorrect login or password');
        return undef;
    }
    unless ( $user->{login}->lock( timeout => 3 ) ) {
        report->status( 409 );
        report->add_error('Email verification is busy');
        return undef;
    }
    return $user;
}

sub _reg_api_confirm_email {
    my ( $self, $args ) = @_;

    my $user = $self->_reg_api_email_user( $args ) or return undef;
    my $result = $user->email_verify_code_check( $user->{login}, $args->{code} );
    return undef unless $result;
    unless ( $result->{msg} eq 'Email verified successfully' ) {
        report->status( 400 );
        report->add_error( $result->{msg} );
        return undef;
    }
    return {
        %{ scalar $user->get },
        email_validation_required => 0,
        email => $args->{login},
    };
}

sub _reg_api_existing_email {
    my ( $self, $args, $email_validation ) = @_;

    my $user = $self->_reg_api_email_user( $args ) or return undef;
    unless ( $user->{login}->settings->{email}->{verified} ) {
        return $self->_reg_api_send_email_verification( $user, $args->{login}, $email_validation );
    }
    report->status( 409 );
    report->add_error('Login already in use');
    return undef;
}

sub _reg_api_send_email_verification {
    my ( $self, $user, $email, $email_validation ) = @_;

    my $sent = $email_validation eq 'link'
        ? $user->email_verify_link_send( $user->{login} )
        : $user->email_verify_code_send( $user->{login} );
    return undef unless $sent;

    return {
        %{ scalar $user->get },
        email_validation_required => 1,
        email => $email,
        email_validation => $email_validation,
    };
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

sub auth_login { shift->{login} };

1;
