package Core::Cloud;

use v5.14;
use parent 'Core::Base';
use Core::Base;
use Core::Utils qw(
    encode_json
    decode_json
    encode_base64
    parse_args
    encode_base64url
    decode_base64url
);

use constant {
    CLOUD_URL => 'https://cloud.myshm.ru',
};

sub http {
    my $self = shift;
    my %args = (
        url     => CLOUD_URL,
        method  => 'get',
        headers => {},
        content => {},
        @_,
    );

    my $transport = get_service('Core::Transport::Http');
    return $transport->http(%args);
}

sub check_network {
    my $self = shift;

    my $response = $self->http(
        url => CLOUD_URL . '/test',
        method => 'get',
    );
    return $response && $response->is_success ? 1 : 0;
}

sub get_auth_header {
    my $self = shift;
    my $auth_header;

    if ( my $token = $self->get_auth_token ) {
        $auth_header = sprintf("Bearer %s", $token );
    } elsif ( my $auth = $self->get_auth_basic ) {
        $auth_header = sprintf("Basic %s", $auth );
    }

    return $auth_header;
}

sub cloud_request {
    my $self = shift;
    my %args = (
        @_,
    );

    $args{headers} = $self->cloud_headers;

    if ( my $auth_header = $self->get_auth_header ) {
        $args{headers}->{Authorization} = $auth_header;
    } else {
        report->status( 400 );
        return undef;
    }

    $args{url} = CLOUD_URL . $args{url};

    my $response = $self->http( %args );
    my $status_code = $response->code;

    unless ( $response->is_success ) {
        my $err = $response->json_content ? $response->json_content->{error} : $response->decoded_content;
        if ( $status_code == 401 ) { # && $err eq 'Account restricted' ) {
            $err = 'IP prohibited'; # Message for Web
        }

        report->status( 400 ); # do not use 401 code because it reserves by Web
        report->add_error( $err || 'ERROR' );
    }

    return $response;
}

sub _template_request {
    my ( $self, $action, $method, $content ) = @_;
    my $auth = $self->get_auth_header;
    unless ( $auth ) {
        report->status( 400 );
        report->add_error('Cloud authentication required');
        return undef;
    }

    my $headers = $self->cloud_headers;
    $headers->{Authorization} = $auth;
    my $response = $self->http(
        url => CLOUD_URL . "/cloud/template/$action",
        method => $method,
        headers => $headers,
        content => $content,
    );
    unless ( $response ) {
        report->status( 502 );
        report->add_error('Cloud service unavailable');
        return undef;
    }
    unless ( $response->is_success ) {
        my $answer = $response->json_content;
        my $error = ref $answer eq 'HASH' ? $answer->{error} : undef;
        my $status = $response->code;
        $status = 400 if $status == 401 || $status == 403;
        report->status( $status );
        report->add_error( $error || $response->decoded_content || 'Cloud request failed' );
        return undef;
    }
    my $answer = $response->json_content;
    unless ( ref $answer ) {
        report->status( 502 );
        report->add_error('Invalid cloud template response');
        return undef;
    }
    return $answer;
}

sub template_share {
    my ( $self, %args ) = @_;
    unless ( _template_version_valid($args{version}) && ref $args{emails} eq 'ARRAY'
        && !grep { ref $_ || !defined $_ || $_ !~ /\A[^\s\@]+\@[^\s\@]+\.[^\s\@]+\z/ } @{ $args{emails} } ) {
        report->status( 400 );
        report->add_error('Invalid template version or email list');
        return undef;
    }
    return $self->_template_request( 'share', 'put', {
        map { $_ => $args{$_} } qw(path version emails)
    } );
}

sub template_save {
    my ( $self, %args ) = @_;
    unless ( _template_version_valid($args{version}) && defined $args{template} && !ref $args{template}
        && ref $args{meta} eq 'HASH' && ref $args{settings} eq 'HASH'
        && defined $args{meta}->{version} && !ref $args{meta}->{version} && $args{meta}->{version} eq $args{version} ) {
        report->status( 400 );
        report->add_error('Invalid template version, content, metadata or settings');
        return undef;
    }
    my %meta = %{ $args{meta} };
    delete @meta{qw(rating installs owner)};
    return $self->_template_request( 'save', 'put', {
        path => $args{path},
        version => $args{version},
        template => $args{template},
        settings => $args{settings},
        meta => \%meta,
    } );
}

sub template_info {
    my ( $self, %args ) = @_;
    return $self->_template_request( 'info', 'get', { path => $args{path} } );
}

sub template_import {
    my ( $self, %args ) = @_;
    unless ( _template_version_valid($args{version}) ) {
        report->status( 400 );
        report->add_error('Invalid template version');
        return undef;
    }
    return $self->_template_request( 'import', 'get', {
        path => $args{path}, version => $args{version},
    } );
}

sub template_delete {
    my ( $self, %args ) = @_;
    unless ( defined $args{path} && !ref $args{path} && length $args{path}
        && _template_version_valid($args{version}) ) {
        report->status( 400 );
        report->add_error('Invalid template path or version');
        return undef;
    }

    my $answer = $self->_template_request( 'delete', 'post', {
        path => $args{path}, version => $args{version},
    } ) or return undef;
    my $result = ref $answer eq 'HASH' && exists $answer->{data} ? $answer->{data} : $answer;
    $result = $result->[0] if ref $result eq 'ARRAY' && @$result == 1;
    unless ( ref $result eq 'HASH' && $result->{success} ) {
        report->status( 502 );
        report->add_error('Invalid cloud template deletion response');
        return undef;
    }
    return $answer;
}

sub _template_version_valid {
    my ( $version ) = @_;
    return defined $version && !ref $version && $version =~ /\A[0-9]+\.[0-9]+\.[0-9]+\z/;
}

sub config {
    my $self = shift;
    return get_service('config', _id => '_shm');
}

sub get_auth_basic {
    my $self = shift;
    return $self->config->get_data->{cloud}->{auth};
}

sub get_auth_token {
    my $self = shift;
    my $token = $self->config->get_data->{cloud}->{token};
    return $token ? decode_base64url( $token ) : '';
}

sub save_auth_basic {
    my $self = shift;
    my %args = (
        login => undef,
        password => undef,
        @_,
    );

    if ( $args{login} && $args{password} ) {
        $self->config->set_value({
            cloud => {
              auth => encode_base64 sprintf("%s:%s", $args{login}, $args{password} ),
            }
        });
        $self->srv('Cloud::Jobs')->startup();
    }
}

sub save_auth_token {
    my $self = shift;
    my %args = (
        token => undef,
        @_,
    );

    return undef unless $args{token};

    $self->config->set_value({
        cloud => {
            auth => undef, # remove legacy basic auth if exists
            token => encode_base64url( $args{token} ),
        }
    });
    $self->srv('Cloud::Jobs')->startup();

    return 1;
}

sub get_user {
    my $self = shift;

    my $response = $self->cloud_request(
        url => '/cloud/info',
        method => 'get',
    ) || return undef;

    unless ( $response->is_success ) {
        report->status( 400 );
        report->add_error( $response->decoded_content || 'ERROR' );
        return undef;
    }

    return $response->json_content || $response->decoded_content;
}

sub reg {
    my $self = shift;
    my %args = (
        login => undef,
        login_type => 'email',
        password => undef,
        code => undef,
        captcha_token => undef,
        captcha_answer => undef,
        @_,
    );

    my $response = $self->http(
        url => CLOUD_URL . '/cloud/user/reg',
        method => 'put',
        content => {
            login    => $args{login},
            login_type => $args{login_type},
            password => $args{password},
            code => $args{code},
            captcha_token => $args{captcha_token},
            captcha_answer => $args{captcha_answer},
        },
    );

    unless ( $response->is_success ) {
        report->status( 400 );
        report->add_error( $response->json_content->{error} || 'ERROR' );
        return undef;
    }

    my $answer = $response->json_content || {};

    my $registration = exists $answer->{email_validation_required} ? $answer
        : ref $answer->{data} eq 'ARRAY' ? $answer->{data}->[0]
        : ref $answer->{data} eq 'HASH' ? $answer->{data}
        : $answer;
    if ( ref $registration eq 'HASH' && $registration->{email_validation_required} ) {
        return {
            email_validation_required => $registration->{email_validation_required},
            email_validation => $registration->{email_validation},
            email => $registration->{email},
        };
    }

    if ( $answer->{token} ) {
        $self->save_auth_token(
            token => $answer->{token},
        );
    } else {
        $self->save_auth_basic(
            login    => $args{login},
            password => $args{password},
        );
    }

    return { successful => 1 };
}

sub set_email {
    my $self = shift;
    my %args = @_;

    my $result = $self->_email_request(
        method => 'put',
        content => { email => $args{email} },
        messages => ['Successful', 'already in use'],
    ) or return undef;

    return $self->verify_email( email => $args{email} );
}

sub verify_email {
    my $self = shift;
    my %args = @_;

    return $self->_email_request(
        method => 'post',
        content => {
            email => $args{email},
            defined $args{code} ? ( code => $args{code} ) : (),
        },
        messages => defined $args{code}
            ? ['Email verified successfully']
            : ['Verification code sent', 'Email verified successfully'],
    );
}

sub _email_request {
    my $self = shift;
    my %args = @_;

    my $response = $self->cloud_request(
        url => '/shm/v1/user/email',
        method => $args{method},
        content => $args{content},
    ) or return undef;
    return undef unless $response->is_success;

    return $self->_cloud_message_result( $response, $args{messages}, 'Invalid cloud email response' );
}

sub passwd_reset_code_request {
    my $self = shift;
    my %args = @_;

    return $self->_passwd_reset_code_request(
        path => '/shm/v1/user/passwd/reset/code',
        content => { email => $args{email} },
        message => 'Password reset code requested',
    );
}

sub passwd_reset_code_verify {
    my $self = shift;
    my %args = @_;

    return $self->_passwd_reset_code_request(
        path => '/shm/v1/user/passwd/reset/code/verify',
        content => { map { $_ => $args{$_} } qw(email code password) },
        message => 'Password reset successful',
    );
}

sub _passwd_reset_code_request {
    my $self = shift;
    my %args = @_;

    # Recovery must work without saved cloud credentials.
    my $response = $self->http(
        url => CLOUD_URL . $args{path},
        method => 'post',
        content => $args{content},
    );
    unless ( $response ) {
        report->status( 502 );
        report->add_error('Cloud service unavailable');
        return undef;
    }
    unless ( $response->is_success ) {
        my $answer = $response->json_content;
        my $error = ref $answer eq 'HASH' ? $answer->{error} : undef;
        report->status( $response->code == 401 ? 400 : $response->code );
        report->add_error( $error || $response->decoded_content || 'Password recovery failed' );
        return undef;
    }
    return $self->_cloud_message_result( $response, [$args{message}], 'Invalid cloud password recovery response' );
}

sub _cloud_message_result {
    my ( $self, $response, $messages, $invalid_response ) = @_;

    my $answer = $response->json_content;
    my $result = ref $answer eq 'HASH' && exists $answer->{data} ? $answer->{data} : $answer;
    $result = $result->[0] if ref $result eq 'ARRAY';
    unless ( ref $result eq 'HASH' && defined $result->{msg} ) {
        report->status( 502 );
        report->add_error($invalid_response);
        return undef;
    }
    unless ( grep { $_ eq $result->{msg} } @$messages ) {
        report->status( 400 );
        report->add_error( $result->{msg} );
        return undef;
    }

    return $result;
}

sub auth {
    my $self = shift;
    my %args = (
        login => undef,
        password => undef,
        @_,
    );

    my $response = $self->http(
        url => CLOUD_URL . '/cloud/user/auth',
        method => 'get',
        content => {
            login    => $args{login},
            password => $args{password},
        },
    );

    unless ( $response->is_success ) {
        my $error = $response->json_content->{error};
        my $status_code = $response->code;
        $status_code = 400 if $status_code == 401; # do not use 401 code because it reserves by Web
        report->status( $status_code );
        report->add_error( $error || 'ERROR' );
        return undef;
    }

    my $response = $response->json_content || {};

    if ( $response->{token} ) {
        $self->save_auth_token(
            token => $response->{token},
        );
    } else {
        $self->save_auth_basic(
            login    => $args{login},
            password => $args{password},
        );
    }

    return { successful => 1 };
}

sub logout {
    my $self = shift;

    get_service('Cloud::Subscription')->clear_subscription_cache();

    $self->config->set_value({
        cloud => {
            auth => undef,
            token => undef,
        }
    });

    return undef;
}

sub proxy {
    my $self = shift;
    my %args = (
        uri => undef,
        method => undef,
        headers => {},
        parse_args(),
        @_,
    );

    my $headers = delete $args{headers};
    $headers->{content_type} ||= 'application/json; charset=utf-8';

    my $method = uc( $args{method} || $ENV{REQUEST_METHOD} );
    $headers = $self->cloud_headers;

    if ( my $auth = $self->get_auth_header ) {
        $headers->{Authorization} = $auth;
    }

    my $response = $self->http(
        url => CLOUD_URL . '/' . $args{uri},
        method => $method,
        headers => $headers,
        content => \%args,
    );

    unless ( $response->is_success ) {
        my $error;
        if ( my $json = $response->json_content ) {
            $error = $json->{error};
        } else {
            $error = $response->decoded_content;
        }
        my $status_code = $response->code;
        $status_code = 400 if $status_code == 401; # do not use 401 code because it reserves by Web
        report->status( $response->code );
        report->add_error( $error || 'ERROR' );
        return undef;
    }

    return $response->json_content || $response->decoded_content;
}

sub reset_user_ip {
    my $self = shift;
    my %args = (
        login => undef,
        password => undef,
        @_,
    );

    my $response = $self->http(
        url => CLOUD_URL . '/cloud/user/reset',
        method => 'post',
        content => {
            login    => $args{login},
            password => $args{password},
        },
    );

    unless ( $response ) {
        report->status( 502 );
        report->add_error('Cloud service unavailable');
        return undef;
    }

    unless ( $response->is_success ) {
        my $answer = $response->json_content;
        my $error = ref $answer eq 'HASH' ? $answer->{error} : undef;
        report->status( $response->code == 401 ? 400 : $response->code );
        report->add_error( $error || $response->decoded_content || 'IP reset failed' );
        return undef;
    }

    my $answer = $response->json_content || {};
    if ( $answer->{token} ) {
        $self->save_auth_token(
            token => $answer->{token},
        );
    }

    return { successful => 1 };
}

sub paysystems {
    my $self = shift;

    my $response = $self->cloud_request(
        url => '/user/pay/paysystems',
    );

    return $response && $response->is_success ? $response->json_content->{data} : undef;
}

sub ps_list {
    my $self = shift;

    my %ps;
    my $config = get_service("config", _id => 'pay_systems');
    my %list = %{ $config ? $config->get_data : {} };
    for ( keys %list ) {
        next if $_ eq 'manual';
        $ps{ $list{ $_ }->{paysystem} || $_ } = 1;
    }

    return keys %ps;
}

1;
