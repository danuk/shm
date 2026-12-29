package Core::User::Passwd;

use v5.14;

use Core::Base;
use Digest::SHA qw(sha1_hex sha256_hex hmac_sha512);
use Math::Random::Secure qw(rand);
use Core::Const;
use Core::Utils qw(
    random_bytes
    is_email
    passgen
    to_query_string
);

our $RESET_CONTEXT;

sub passwd {
    my $self = shift;
    my %args = (
        password     => undef,
        old_password => undef,
        @_,
    );

    my $report = get_service('report');
    unless ( $args{password} ) {
        $report->add_error('Password is empty');
        return undef;
    }

    my $user = $self;

    if ( $args{admin} && $args{user_id} ) {
        $user = get_service('user', _id => $args{user_id} );
    }

    my $login_name = $args{login};
    if ( !$login_name && $args{admin} ) {
        $login_name = $user->get_login;
    } elsif ( !$login_name && $self->{login}
        && ($self->{login}->get_type eq 'login' || $self->{login}->get_type eq 'email') ) {
        $login_name = $self->{login}->get_login;
    }
    unless ( $login_name ) {
        $report->add_error('Login is required');
        return undef;
    }

    my $login = $user->logins->id( $login_name, ['login','email'], user_id => $user->user_id );
    unless ( $login ) {
        $report->add_error('Account not found');
        return undef;
    }
    unless ( $args{admin} ) {
        my $stored = $login->get_password || $user->get->{password};
        if ( $stored ) {
            # User has an existing password — must verify it before changing.
            unless ( $args{old_password} ) {
                $report->add_error('OLD_PASSWORD_REQUIRED');
                return undef;
            }
            unless ( $user->verify_password( $args{old_password}, $stored, $login->get_login ) ) {
                $report->add_error('INVALID_OLD_PASSWORD');
                return undef;
            }
        }
        # If the user has no password stored (passkey-only account), allow setting
        # a new password without verification.
    }

    unless ( $user->_set_login_password( $login, $args{password} ) ) {
        $user->rollback;
        return undef;
    }

    unless ( defined get_service('sessions')->delete_user_sessions( user_id => $user->user_id ) ) {
        $user->rollback;
        $report->add_error('Unable to terminate user sessions');
        return undef;
    }
    return scalar $user->get;
}

sub _set_login_password {
    my ( $self, $login, $password ) = @_;
    my $primary = lc($login->get_login) eq lc($self->get_login // '');

    # Freeze inherited hashes before changing the fallback used by other accounts.
    if ( $primary && $self->get->{password} ) {
        my $accounts = $self->logins->items(
            admin => 1,
            where => {
                user_id => $self->user_id,
                type => { '-in' => ['login', 'email', 'phone'] },
            },
        );
        unless ( defined $accounts ) {
            report->add_error('Unable to list accounts');
            return undef;
        }
        for my $account ( @$accounts ) {
            next if lc($account->get_login) eq lc($login->get_login) || $account->get_password;
            unless ( defined $account->set_settings({ password => { hash => $self->get->{password} } }) ) {
                report->add_error('Unable to preserve account password');
                return undef;
            }
        }
    }

    unless ( defined $login->set_password( $password ) ) {
        report->add_error('Unable to save account password');
        return undef;
    }
    if ( $primary && !defined $self->set( password => $self->make_password( $password ) ) ) {
        report->add_error('Unable to save user password');
        return undef;
    }
    return 1;
}

sub set_new_passwd {
    my $self = shift;
    my %args = (
        len => 10,
        admin => 0,
        @_,
    );

    return undef if $self->is_admin && !$args{admin};

    my $new_password = passgen( $args{len} );
    my $login = $args{login};
    if ( !$login && $RESET_CONTEXT && $RESET_CONTEXT->{user_id} == $self->user_id ) {
        $login = $RESET_CONTEXT->{login};
    }

    # Skip the old_password check in passwd(): this is a system-generated
    # reset (e.g. via password-reset email), the caller can't know the old
    # password. Without `admin => 1` passwd() bails out with
    # OLD_PASSWORD_REQUIRED for any account that already has a password,
    # so the new password would be emailed but never actually saved.
    my $ret = $self->passwd( password => $new_password, admin => 1, $login ? ( login => $login ) : () );
    return undef unless $ret;

    return $new_password;
}

sub send_mail_message {
    my $self = shift;
    my %args = (
        to => undef,
        subject => undef,
        message => undef,
        @_,
    );

    return $self->srv('spool')->add(
        event => {
            title => 'send verify code',
            name => 'SYSTEM',
            server_gid => cfg('mail')->{server_gid} || GROUP_ID_MAIL,
        },
        settings => {
            to => $args{to},
            subject => $args{subject},
            message => $args{message},
            cfg('mail')->{from} ? ( from => cfg('mail')->{from} ) : (),
        },
    );
}

sub _limit_security_email_send {
    my ( $self, $recipient ) = @_;
    my $key = 'SHM:EmailSendCooldown:' . sha256_hex( lc $recipient );
    my $cache = $self->cache;
    my $result = $cache && $cache->redis->eval(
        "return redis.call('SET', KEYS[1], '1', 'NX', 'EX', ARGV[1]) and 1 or 0",
        1, $key, 180,
    );
    unless ( defined $result ) {
        report->status( 503 );
        report->add_error('Email send rate limit unavailable');
        return undef;
    }
    unless ( $result ) {
        report->status( 429 );
        report->add_error('Please wait 3 minutes before requesting another email');
        return undef;
    }
    return 1;
}

sub passwd_reset_request {
    my $self = shift;
    my %args = (
        email => undef,
        login => undef,
        @_,
    );

    my $email;
    if ( is_email($args{email}) ) {
       $email = $args{email};
    }

    my $login_str = $args{login} || $email;
    # Password reset via a mailed link only ever makes sense for login/email
    # identities — never resolve (or later act on) a `phone`-type row here.
    my $existing_user = $self->check_exists_logins( login => $login_str, types => ['login','email'] );
    my $user_id = $existing_user ? $existing_user->{user_id} : undef;

    # Was $email actually confirmed to belong to the resolved account (as
    # opposed to being an arbitrary, unrelated address supplied alongside a
    # different `login`)? Only such a confirmed address may be used as the
    # delivery destination below.
    my $email_confirmed = $user_id && $login_str && lc($login_str) eq lc($email // '') ? 1 : 0;

    if ( !$user_id && $email ) {
        my $profile = get_service("profile");
        my ( $profile_data ) = $profile->_list(
            where => {
                sprintf('%s->>"$.%s"', 'data', 'email') => $email,
            },
            limit => 1,
        );
        if ( $profile_data ) {
            $user_id = $profile_data->{user_id};
            $email_confirmed = 1;
        }
    }

    return { msg => 'User not found' } unless $user_id;

    $self = $self->id( $user_id );
    if ( $self->is_blocked ) {
        return { msg => 'User is blocked' };
    }

    unless ( cfg('cli')->{use_for_reset_password} ) {
        my $recipient = $self->email || 'user-id:' . $self->user_id;
        return undef unless $self->_limit_security_email_send( $recipient );
        $self->make_event( 'user_password_reset', settings => {
            reset_login => $existing_user ? $login_str : $self->get_login,
        } );
        return { msg => 'Successful' };
    }

    # NOTE: never fall back to $self->get_login (users.login) here — that
    # field is a denormalized copy on the `users` table and is not
    # guaranteed to correspond to any actual row in `accounts`. The account
    # identity for reset purposes is always an `accounts` row of type
    # login/email, already resolved into $login_str above.
    return { msg => 'Login not found' } unless $login_str;

    my $login_obj = $self->logins->id( $login_str, ['login','email'] );
    return { msg => 'Account not found' } unless $login_obj;

    # Only use a supplied email if it belongs to the resolved account.
    my $send_to = ( $email_confirmed ? $email : undef ) || $self->get_email->{email};
    return { msg => 'Email not found' } unless $send_to;
    return undef unless $self->_limit_security_email_send( $send_to );

    my $token   = passgen( 35 );
    my $expires = time() + 3600;

    my $saved = $login_obj->set_settings({
        reset_password => {
            token => $token,
            expires => $expires,
        },
    });
    unless ( defined $saved ) {
        report->add_error('Unable to save password reset link');
        return undef;
    }

    my $project_name = cfg('company')->{name} || 'SHM';
    my $url = cfg('cli')->{url};
    # login is user input: an e-mail may contain `+` (decoded as a space) or
    # `&`/`#` (break the query). Escape it the same way as the e-mail
    # verification link does, and keep a query string cli.url may already have.
    my $link = $url
        ? $url . ( $url =~ /\?/ ? '&' : '?' ) . to_query_string({ login => $login_str, token => $token })
        : undef;
    my %mail_vars = (
        token => $token,
        login => $login_str,
        link => $link || '',
        url => $url || '',
        email => $send_to,
        project_name => $project_name,
    );

    my $subject = $self->render_mail_text(
        text => cfg('mail')->{reset_password}->{subject} || "$project_name - Сброс пароля",
        vars => \%mail_vars,
    );

    my $message = $self->render_mail_text(
        text => cfg('mail')->{reset_password}->{message} || "Ваша ссылка для сброса пароля: {{ link }}\n\nСсылка действительна в течение часа.",
        vars => \%mail_vars,
    );

    my $sent = $self->send_mail_message(
        to => $send_to,
        subject => $subject,
        message => $message,
    );
    unless ( $sent ) {
        $self->rollback;
        report->add_error('Unable to send password reset link');
        return undef;
    }

    return { msg => 'Successful' };
}

sub is_password_auth_disabled {
    my $self = shift;
    return $self->get_settings->{password_auth_disabled} || 0;
}

sub passwd_reset_code_request {
    my $self = shift;
    my %args = @_;
    my $email = lc( $args{email} // '' );

    unless ( is_email($email) ) {
        report->status( 400 );
        report->add_error('Valid email is required');
        return undef;
    }
    return undef unless $self->_passwd_reset_code_rate_limit('passwd_reset_code_request', 3600);
    return undef unless $self->_limit_security_email_send( $email );

    my ($login, $user) = $self->_passwd_reset_code_account($email);
    return undef unless report->is_success;
    # Do not disclose whether an address has a recoverable account.
    my $accepted = { msg => 'Password reset code requested' };
    return $accepted unless $login;

    my $project_name = cfg('company')->{name} || 'SHM';
    my $code = sprintf('%06d', int(rand(1000000)));
    my %vars = ( code => $code, email => $email, project_name => $project_name );
    my $template = cfg('mail')->{reset_password_code} || {};
    my $message = $template->{message}
        || "Код восстановления пароля: {{ code }}\n\nКод действителен 10 минут. Если вы не запрашивали восстановление, проигнорируйте письмо.";
    unless ( $message =~ /\{\{\s*code\s*\}\}/ ) {
        report->add_error('Password reset code template must contain {{ code }}');
        return undef;
    }
    my $saved = $login->set_settings({
        reset_password_code => {
            code_hash => sha256_hex($code),
            expires => time() + 600,
            sent_at => time(),
            attempts => 0,
        },
    });
    unless ( defined $saved ) {
        report->add_error('Unable to save password reset code');
        return undef;
    }
    my $sent = $user->send_mail_message(
        to => $email,
        subject => $self->render_mail_text(
            text => $template->{subject} || "$project_name - Восстановление пароля",
            vars => \%vars,
        ),
        message => $self->render_mail_text( text => $message, vars => \%vars ),
    );
    unless ( $sent ) {
        $self->rollback;
        report->add_error('Unable to send password reset code');
        return undef;
    }
    return $accepted;
}

sub passwd_reset_code_verify {
    my $self = shift;
    my %args = @_;
    my $email = lc( $args{email} // '' );

    unless ( is_email($email) && defined $args{code} && $args{code} =~ /\A[0-9]{6}\z/
        && defined $args{password} && length($args{password}) >= 8 && length($args{password}) <= 128 ) {
        report->status( 400 );
        report->add_error('Email, six-digit code and a password of 8 to 128 characters are required');
        return undef;
    }
    return undef unless $self->_passwd_reset_code_rate_limit('passwd_reset_code_verify', 180);

    my ($login, $user) = $self->_passwd_reset_code_account($email);
    return undef unless report->is_success;
    my $reset = $login ? $login->settings->{reset_password_code} || {} : {};
    unless ( $reset->{code_hash} && $reset->{expires} && $reset->{expires} > time()
        && ($reset->{attempts} // 0) < 5 ) {
        report->status( 400 );
        report->add_error('Invalid or expired password reset code');
        return undef;
    }

    if ( sha256_hex($args{code}) ne $reset->{code_hash} ) {
        my $saved = $login->set_settings({
            reset_password_code => { attempts => ($reset->{attempts} // 0) + 1 },
        });
        unless ( defined $saved ) {
            report->add_error('Unable to save password reset attempt');
            return undef;
        }
        report->status( 400 );
        report->add_error('Invalid or expired password reset code');
        return undef;
    }

    my $saved = $login->set_settings({
        reset_password_code => undef,
        reset_password => undef,
    });
    unless ( defined $saved ) {
        report->add_error('Unable to invalidate password reset code');
        return undef;
    }
    my $result = $user->passwd( login => $email, password => $args{password}, admin => 1 );
    unless ( $result && report->is_success ) {
        $user->rollback;
        report->add_error('Password reset failed');
        return undef;
    }
    return { msg => 'Password reset successful' };
}

sub _passwd_reset_code_account {
    my $self = shift;
    my $email = shift;

    my $login = $self->logins->id( $email, ['email'] );
    return unless $login;
    unless ( $login->lock( timeout => 3 ) ) {
        report->status( 409 );
        report->add_error('Password reset is busy');
        return;
    }
    return if $login->is_expired || !$login->settings->{email}->{verified};
    my $user = $self->id( $login->get_user_id );
    return unless $user && !$user->is_blocked && !$user->is_password_auth_disabled;
    return ( $login, $user );
}

sub _passwd_reset_code_rate_limit {
    my ( $self, $action, $interval ) = @_;
    my $attempts = $self->set_user_fail_attempt( $action, $interval );
    if ( defined $attempts && $attempts > 5 ) {
        report->status( 429 );
        report->add_error('Too many password reset attempts');
        return undef;
    }
    return 1;
}

sub api_disable_password_auth {
    my $self = shift;

    my $report = get_service('report');

    my $passkey = get_service('User::Passkey');
    unless ($passkey->get_enabled($self)) {
        $report->add_error('PASSKEY_REQUIRED');
        return undef;
    }

    my $settings = $self->get_settings;
    $settings->{password_auth_disabled} = 1;

    delete $settings->{otp};

    $self->set(settings => $settings);

    return {
        success => 1,
        password_auth_disabled => 1,
    };
}

sub api_enable_password_auth {
    my $self = shift;

    my $settings = $self->get_settings;
    delete $settings->{password_auth_disabled};
    $self->set(settings => $settings);

    return {
        success => 1,
        password_auth_disabled => 0,
    };
}

sub api_password_auth_status {
    my $self = shift;

    my $passkey = get_service('User::Passkey');
    my $otp = get_service('User::OTP');

    return {
        password_auth_disabled => $self->is_password_auth_disabled ? 1 : 0,
        passkey_enabled => $passkey->get_enabled($self) ? 1 : 0,
        otp_enabled => $otp->get_enabled($self) ? 1 : 0,
    };
}

sub passwd_reset_verify {
    my $self = shift;
    my %args = (
        token => undef,
        login => undef,
        password => undef,
        @_,
    );

    my $token     = $args{token};
    my $login_str = $args{login};

    return { msg => 'Token is required' } unless $token;
    return { msg => 'Login is required' } unless $login_str;

    # Must match the same type-scoped lookup used in passwd_reset_request —
    # a `phone` row (or any row found through a different, wider search)
    # could otherwise resolve to a different `accounts` entry than the one
    # the token was actually written to.
    my $login_obj = $self->logins->id( $login_str, ['login','email'] );
    return { msg => 'Account not found' } unless $login_obj;

    my $reset = $login_obj->settings->{reset_password} || {};

    unless ( $reset->{token} && $reset->{token} eq $token ) {
        return { msg => 'Invalid token' };
    }

    if ( $reset->{expires} && $reset->{expires} < time() ) {
        return { msg => 'Token expired' };
    }

    unless ( $args{password} ) {
        return { msg => 'Successful' };
    }

    # Actually persist the new password. `admin => 1` bypasses the
    # old_password check in passwd() — by design, whoever resets a
    # forgotten password via a mailed token cannot supply the old one.
    my $user_id = $login_obj->get_user_id;
    my $ret = $self->passwd(
        password => $args{password},
        admin    => 1,
        user_id  => $user_id,
        login    => $login_obj->get_login,
    );
    return { msg => 'Password reset failed' } unless $ret;

    $login_obj = $self->logins->id( $login_str, ['login','email'], user_id => $user_id );
    unless ( $login_obj ) {
        $self->rollback;
        report->add_error('Account not found');
        return undef;
    }
    my $saved = $login_obj->set_settings({
        reset_password => undef,
        email => {
            verified => 1,
        },
    });
    unless ( defined $saved ) {
        $self->rollback;
        report->add_error('Unable to invalidate password reset token');
        return undef;
    }

    return { msg => 'Password reset successful' };
}

# PBKDF2-HMAC-SHA512 (RFC 2898).
# Args: ($password, $salt_bytes, $iterations, $dklen)
# Returns: $dklen raw bytes of derived key.
sub _pbkdf2 {
    my ( $password, $salt, $iterations, $dklen ) = @_;
    $dklen //= 32;

    my $hlen        = 64;    # SHA-512 output is 64 bytes
    my $block_count = int( ( $dklen + $hlen - 1 ) / $hlen );
    my $dk          = '';

    for my $i ( 1 .. $block_count ) {
        my $u = hmac_sha512( $salt . pack( 'N', $i ), $password );
        my $t = $u;
        for ( 2 .. $iterations ) {
            $u  = hmac_sha512( $u, $password );
            $t ^= $u;
        }
        $dk .= $t;
    }

    return substr( $dk, 0, $dklen );
}

# Create a new password hash using scheme $7$ (PBKDF2-HMAC-SHA512, 100_000 iterations).
# Format: $7$<iterations>$<salt_hex>$<dk_hex>
sub make_password {
    my $self  = shift;
    my $plain = shift;

    my $iterations = 100_000;
    my $salt       = random_bytes(16);
    my $dk         = _pbkdf2( $plain, $salt, $iterations, 32 );

    return sprintf( '$7$%d$%s$%s',
        $iterations, unpack( 'H*', $salt ), unpack( 'H*', $dk ) );
}

# Verify a password against a stored hash.
# Auto-detects scheme by prefix; legacy hashes used the login as salt.
sub verify_password {
    my $self   = shift;
    my $plain  = shift;
    my $stored = shift;
    my $login  = shift;    # needed only for legacy (no-prefix) hashes

    if ( $stored =~ /^\$7\$(\d+)\$([0-9a-f]+)\$([0-9a-f]+)$/ ) {
        # Scheme $7$: PBKDF2-HMAC-SHA512
        my ( $iter, $salt_hex, $expected ) = ( $1 + 0, $2, $3 );
        my $dk = _pbkdf2( $plain, pack( 'H*', $salt_hex ), $iter, 32 );
        return unpack( 'H*', $dk ) eq $expected ? 1 : 0;
    } else {
        # Legacy: sha1(login--password), where login is users.login exactly as it was
        # stored. Accounts migrated from login2/settings.email share that hash, so an
        # entered e-mail (or a lowercased login) is not the salt it was made with.
        for my $salt ( $self->get_login, $login ) {
            next unless defined $salt;
            return 1 if sha1_hex( join '--', $salt, $plain ) eq $stored;
        }
        return 0;
    }
}

1;
