package Core::Cloud;

use v5.14;
use utf8;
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
use URI::Escape qw(uri_escape_utf8);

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
    my $visibility = exists $args{visibility} ? $args{visibility} : 'selective';
    my $meta = $args{meta};
    my $managed = exists $args{recipients} || exists $args{access_revision};
    my $recipients_valid = !$managed || (
        ref $args{recipients} eq 'ARRAY'
        && defined $args{access_revision} && !ref $args{access_revision}
        && $args{access_revision} =~ /\A[0-9a-f]{64}\z/
        && !grep {
            ref $_ ne 'HASH' || !defined $_->{permission} || ref $_->{permission}
                || ($_->{permission} ne 'read' && $_->{permission} ne 'edit')
                || (exists $_->{recipient_id}
                    ? (!defined $_->{recipient_id} || ref $_->{recipient_id}
                        || $_->{recipient_id} !~ /\A[1-9][0-9]*\z/ || exists $_->{email} || exists $_->{login})
                    : exists $_->{email}
                        ? (exists $_->{login} || !defined $_->{email} || ref $_->{email}
                            || length($_->{email}) > 128 || $_->{email} !~ /\A[^\s\@]+\@[^\s\@]+\.[^\s\@]+\z/)
                        : (!defined $_->{login} || ref $_->{login}
                            || $_->{login} !~ /\A[a-zA-Z][a-zA-Z0-9_-]{2,31}\z/))
        } @{ $args{recipients} }
    );
    unless ( _template_id_valid($args{template_id})
        && defined $visibility && !ref $visibility && ($visibility eq 'public' || $visibility eq 'selective')
        && (!exists $args{new_path} || (defined $args{new_path} && !ref $args{new_path}
            && $args{new_path} =~ m{\A[\p{L}\p{M}\p{N}_-]+(?:/[\p{L}\p{M}\p{N}_-]+)*\z}))
        && ref $meta eq 'HASH' && defined $meta->{description}
        && !ref $meta->{description} && $meta->{description} =~ /\S/
        && !exists $meta->{category}
        && (!exists $meta->{tags} || (ref $meta->{tags} eq 'ARRAY'
            && !grep { !defined $_ || ref $_ || !/\S/ || /[\x00-\x1f\x7f]/ } @{ $meta->{tags} }))
        && $recipients_valid
        && ref $args{emails} eq 'ARRAY'
        && ($managed || $visibility eq 'public' ? !@{ $args{emails} } : @{ $args{emails} })
        && !grep { ref $_ || !defined $_ || $_ !~ /\A[^\s\@]+\@[^\s\@]+\.[^\s\@]+\z/ } @{ $args{emails} } ) {
        report->status( 400 );
        report->add_error('Invalid template ID, description, path, metadata or email list');
        return undef;
    }
    my $answer = $self->_template_request( 'shared/save', 'post', {
        template_id => $args{template_id},
        exists $args{new_path} ? (new_path => $args{new_path}) : (),
        emails => $args{emails}, visibility => $visibility,
        $managed ? (recipients => $args{recipients}, access_revision => $args{access_revision}) : (),
        meta => { map { exists $meta->{$_} ? ($_ => $meta->{$_}) : () } qw(description tags) },
    } ) or return undef;
    my $result = ref $answer eq 'HASH' && exists $answer->{data} ? $answer->{data} : $answer;
    $result = $result->[0] if ref $result eq 'ARRAY' && @$result == 1;
    if ( ref $result eq 'HASH' && defined $result->{error} && !ref $result->{error} && length $result->{error} ) {
        report->status( 502 );
        report->add_error( $result->{error} );
        return undef;
    }
    unless ( ref $result eq 'HASH' && $result->{success}
        && (!exists $args{new_path} || (
            defined $result->{template_id} && !ref $result->{template_id}
            && $result->{template_id} eq $args{template_id}
            && defined $result->{path} && !ref $result->{path}
            && ($result->{path} eq $args{new_path}
                || (index($args{new_path}, 'непроверенные/') != 0
                    && $result->{path} eq 'непроверенные/' . $args{new_path}))
        )) ) {
        report->status( 502 );
        report->add_error('Invalid cloud template share response');
        return undef;
    }
    return $answer;
}

sub template_share_list {
    my $self = shift;
    return $self->_template_request( 'shared/list', 'get', {} );
}

sub template_public_list {
    my ( $self, %args ) = @_;
    my %query;
    for my $field (qw(path cursor folder_cursor)) {
        next unless exists $args{$field};
        my $value = $args{$field};
        unless ( defined $value && !ref $value
            && ($field eq 'path'
                ? (length($value) <= 1024 && (!length($value) || $value =~ m{\A[\p{L}\p{M}\p{N}_-]+(?:/[\p{L}\p{M}\p{N}_-]+)*\z}))
                : ($value =~ /\A[A-Za-z0-9_-]{1,2048}\z/)) ) {
            report->status( 400 );
            report->add_error('Invalid marketplace catalog request');
            return undef;
        }
        $query{$field} = $value;
    }
    if ( exists $args{limit} ) {
        my $limit = $args{limit};
        unless ( defined $limit && !ref $limit && $limit =~ /\A[1-9][0-9]*\z/ && $limit <= 100 ) {
            report->status( 400 );
            report->add_error('Invalid marketplace page size');
            return undef;
        }
        $query{limit} = $limit;
    }
    my $action = 'public/list';
    if (%query) {
        $action .= '?' . join '&', map {
            uri_escape_utf8($_) . '=' . uri_escape_utf8($query{$_})
        } sort keys %query;
    }
    return $self->_template_request( $action, 'get', {} );
}

sub template_own_list {
    my $self = shift;
    return $self->_template_request( 'own-list', 'get', {} );
}

sub template_identity {
    my ( $self, %args ) = @_;
    my $setting = exists $args{login};
    if ( $setting && (!defined $args{login} || ref $args{login}
        || $args{login} !~ /\A[a-zA-Z][a-zA-Z0-9_-]{2,15}\z/) ) {
        report->status( 400 );
        report->add_error('Invalid template login');
        return undef;
    }
    my $answer = $self->_template_request(
        $setting ? 'identity/set' : 'identity/get', $setting ? 'post' : 'get',
        $setting ? { login => lc $args{login} } : {},
    ) or return undef;
    my $result = ref $answer eq 'HASH' && exists $answer->{data} ? $answer->{data} : $answer;
    $result = $result->[0] if ref $result eq 'ARRAY' && @$result == 1;
    if ( ref $result eq 'HASH' && defined $result->{error} && !ref $result->{error} && length $result->{error} ) {
        report->status( 502 );
        report->add_error( $result->{error} );
        return undef;
    }
    unless ( ref $result eq 'HASH' && defined $result->{login} && !ref $result->{login}
        && ($result->{login} eq '' || $result->{login} =~ /\A[a-z][a-z0-9_-]{2,31}\z/)
        && (!$setting || $result->{login} eq lc $args{login}) ) {
        report->status( 502 );
        report->add_error('Invalid cloud template login response');
        return undef;
    }
    return $answer;
}

sub template_public_vote {
    my ( $self, %args ) = @_;
    unless ( _template_id_valid($args{template_id})
        && defined $args{owner_id} && !ref $args{owner_id} && $args{owner_id} =~ /\A[1-9][0-9]*\z/
        && defined $args{rating} && !ref $args{rating} && $args{rating} =~ /\A[1-5]\z/ ) {
        report->status( 400 );
        report->add_error('Invalid template ID or rating');
        return undef;
    }
    my $answer = $self->_template_request( 'public/vote', 'post', {
        template_id => $args{template_id}, owner_id => $args{owner_id}, rating => $args{rating},
    } ) or return undef;
    my $result = ref $answer eq 'HASH' && exists $answer->{data} ? $answer->{data} : $answer;
    $result = $result->[0] if ref $result eq 'ARRAY' && @$result == 1;
    if ( ref $result eq 'HASH' && defined $result->{error} && !ref $result->{error} && length $result->{error} ) {
        report->status( 502 );
        report->add_error( $result->{error} );
        return undef;
    }
    unless ( ref $result eq 'HASH'
        && defined $result->{rating} && !ref $result->{rating} && $result->{rating} =~ /\A[0-9]+(?:\.[0-9]+)?\z/
        && $result->{rating} >= 1 && $result->{rating} <= 5
        && defined $result->{rating_count} && !ref $result->{rating_count} && $result->{rating_count} =~ /\A[1-9][0-9]*\z/
        && defined $result->{my_rating} && !ref $result->{my_rating} && $result->{my_rating} eq $args{rating} ) {
        report->status( 502 );
        report->add_error('Invalid cloud template rating response');
        return undef;
    }
    $result->{$_} = 0 + $result->{$_} for qw(rating rating_count my_rating);
    return $answer;
}

sub template_public_unpublish {
    my ( $self, %args ) = @_;
    unless ( _template_id_valid($args{template_id}) ) {
        report->status( 400 );
        report->add_error('Invalid template ID');
        return undef;
    }
    my $answer = $self->_template_request( 'public/unpublish', 'post', { template_id => $args{template_id} } ) or return undef;
    my $result = ref $answer eq 'HASH' && exists $answer->{data} ? $answer->{data} : $answer;
    $result = $result->[0] if ref $result eq 'ARRAY' && @$result == 1;
    if ( ref $result eq 'HASH' && defined $result->{error} && !ref $result->{error} && length $result->{error} ) {
        report->status( 502 );
        report->add_error( $result->{error} );
        return undef;
    }
    unless ( ref $result eq 'HASH' && $result->{success} ) {
        report->status( 502 );
        report->add_error('Invalid cloud template unpublish response');
        return undef;
    }
    return $answer;
}

sub template_save {
    my ( $self, %args ) = @_;
    my $target_valid = defined $args{template_id}
        ? _template_id_valid($args{template_id})
        : defined $args{path} && !ref $args{path}
            && $args{path} =~ m{\A[\p{L}\p{M}\p{N}_-]+(?:/[\p{L}\p{M}\p{N}_-]+)*\z};
    unless ( _template_version_valid($args{version}) && defined $args{template} && !ref $args{template}
        && ref $args{meta} eq 'HASH' && ref $args{settings} eq 'HASH'
        && $target_valid
        && (!defined $args{create_new} || (!ref $args{create_new} && $args{create_new} =~ /\A[01]\z/
            && (!$args{create_new} || !defined $args{template_id})))
        && defined $args{meta}->{version} && !ref $args{meta}->{version} && $args{meta}->{version} eq $args{version} ) {
        report->status( 400 );
        report->add_error('Invalid template version, content, metadata or settings');
        return undef;
    }
    my %meta = %{ $args{meta} };
    delete @meta{qw(rating installs owner cloud_template_id shared_with shared_access_count)};
    my $answer = $self->_template_request( $args{create_new} ? 'save-new' : 'save', 'put', {
        defined $args{template_id} ? (template_id => $args{template_id}) : (path => $args{path}),
        version => $args{version},
        template => $args{template},
        settings => $args{settings},
        meta => \%meta,
    } ) or return undef;
    my $result = ref $answer eq 'HASH' && exists $answer->{data} ? $answer->{data} : $answer;
    $result = $result->[0] if ref $result eq 'ARRAY' && @$result == 1;
    if ( ref $result eq 'HASH' && defined $result->{error} && !ref $result->{error} && length $result->{error} ) {
        report->status( 502 );
        report->add_error( $result->{error} );
        return undef;
    }
    return $answer;
}

sub template_info {
    my ( $self, %args ) = @_;
    unless ( _template_id_valid($args{template_id}) ) {
        report->status( 400 );
        report->add_error('Invalid template ID');
        return undef;
    }
    return undef unless _template_owner_valid($args{owner_id});
    return $self->_template_request( 'info', 'get', {
        template_id => $args{template_id}, defined $args{owner_id} ? ( owner_id => $args{owner_id} ) : (),
    } );
}

sub template_import {
    my ( $self, %args ) = @_;
    unless ( _template_id_valid($args{template_id}) && _template_version_valid($args{version}) ) {
        report->status( 400 );
        report->add_error('Invalid template ID or version');
        return undef;
    }
    return undef unless _template_owner_valid($args{owner_id});
    return $self->_template_request( 'import', 'get', {
        template_id => $args{template_id}, version => $args{version},
        defined $args{owner_id} ? ( owner_id => $args{owner_id} ) : (),
    } );
}

sub template_tracking {
    my ( $self, %args ) = @_;
    my $mode = $args{mode} // 'read';
    unless ( _template_id_valid($args{template_id})
        && defined $args{owner_id} && !ref $args{owner_id} && $args{owner_id} =~ /\A[1-9][0-9]*\z/
        && !ref $mode && $mode =~ /\A(?:read|subscribe|initialize|download)\z/
        && (($mode ne 'subscribe' && $mode ne 'initialize') || (defined $args{enabled} && !ref $args{enabled} && $args{enabled} =~ /\A[01]\z/)) ) {
        report->status( 400 );
        report->add_error('Invalid template tracking request');
        return undef;
    }
    my $answer = $self->_template_request( 'tracking', $mode eq 'read' ? 'get' : 'post', {
        template_id => $args{template_id}, owner_id => $args{owner_id}, mode => $mode,
        $mode eq 'subscribe' || $mode eq 'initialize' ? (enabled => $args{enabled}) : (),
    } ) or return undef;
    my $result = ref $answer eq 'HASH' && exists $answer->{data} ? $answer->{data} : $answer;
    $result = $result->[0] if ref $result eq 'ARRAY' && @$result == 1;
    if ( ref $result eq 'HASH' && defined $result->{error} && !ref $result->{error} && length $result->{error} ) {
        report->status( 502 );
        report->add_error( $result->{error} );
        return undef;
    }
    unless ( ref $result eq 'HASH' && exists $result->{subscribed}
        && (!defined $result->{subscribed} || (!ref $result->{subscribed} && $result->{subscribed} =~ /\A[01]\z/))
        && exists $result->{downloads}
        && (defined $result->{downloads} ? (!ref $result->{downloads} && $result->{downloads} =~ /\A[0-9]+\z/)
            : ($mode eq 'read' || ($mode eq 'subscribe' && !$args{enabled})))
        && ($mode ne 'initialize' || defined $result->{subscribed})
        && ($mode ne 'download' || $result->{downloads} > 0)
        && ($mode ne 'subscribe' || (defined $result->{subscribed} && $result->{subscribed} eq $args{enabled})) ) {
        report->status( 502 );
        report->add_error('Invalid cloud template tracking response');
        return undef;
    }
    $result->{subscribed} = 0 + $result->{subscribed} if defined $result->{subscribed};
    $result->{downloads} = 0 + $result->{downloads} if defined $result->{downloads};
    return $answer;
}

sub _template_owner_valid {
    my ( $owner_id ) = @_;
    return 1 if !defined $owner_id || (!ref $owner_id && $owner_id =~ /\A[1-9][0-9]*\z/);
    report->status( 400 );
    report->add_error('Invalid template owner');
    return 0;
}

sub template_delete {
    my ( $self, %args ) = @_;
    unless ( _template_id_valid($args{template_id}) && _template_version_valid($args{version}) ) {
        report->status( 400 );
        report->add_error('Invalid template ID or version');
        return undef;
    }

    my $answer = $self->_template_request( 'delete', 'post', {
        template_id => $args{template_id}, version => $args{version},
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

sub template_delete_all {
    my ( $self, %args ) = @_;
    unless ( _template_id_valid($args{template_id})
        && defined $args{confirmed} && !ref $args{confirmed} && $args{confirmed} =~ /\A[01]\z/ ) {
        report->status( 400 );
        report->add_error('Invalid template ID');
        return undef;
    }
    my $answer = $self->_template_request( 'delete-all', 'post', { template_id => $args{template_id}, confirmed => $args{confirmed} } ) or return undef;
    my $result = ref $answer eq 'HASH' && exists $answer->{data} ? $answer->{data} : $answer;
    $result = $result->[0] if ref $result eq 'ARRAY' && @$result == 1;
    if ( ref $result eq 'HASH' && defined $result->{error} && !ref $result->{error} && length $result->{error} ) {
        report->status( 502 );
        report->add_error( $result->{error} );
        return undef;
    }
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

sub _template_id_valid {
    my ( $id ) = @_;
    return defined $id && !ref $id
        && $id =~ /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/;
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
    );
    unless ( $response ) {
        report->add_error('Cloud authentication required');
        return undef;
    }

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
