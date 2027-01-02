package Core::Integrations;

use v5.14;
use utf8;
use parent 'Core::Base';
use Core::Base;
use Core::Utils qw(random_base64url switch_user);
use Crypt::Misc qw(slow_eq);
use JSON ();
use LWP::UserAgent;
use URI;
use URI::Escape qw(uri_unescape);

my $json = JSON->new->canonical->allow_nonref;

sub _error {
    my ( $status, $message ) = @_;
    report->status($status);
    report->add_error($message);
    return undef;
}

sub _db_error {
    logger->error('Integration database operation failed');
    return _error(500, 'Integration database operation failed');
}

sub _name {
    my ($name) = @_;
    return undef unless defined $name && !ref $name && (utf8::is_utf8($name) || utf8::decode($name));
    return undef if !length($name) || length($name) > 255 || $name eq '.' || $name eq '..'
        || $name =~ m{\A\s|\s\z|[/\\\p{Cc}]};
    return $name;
}

sub _valid_url {
    my ($url) = @_;
    return 1 if !defined $url || $url eq '';
    return 0 if ref $url || length($url) > 2048 || $url =~ /[\x00-\x20\x7f]/;
    my $uri = URI->new($url);
    return ($uri->scheme // '') =~ /\Ahttps?\z/i && $uri->host && !$uri->userinfo;
}

sub _valid_form {
    my ($form) = @_;
    return 0 unless ref $form eq 'HASH' && ref $form->{fields} eq 'ARRAY';
    if ( exists $form->{meta} ) {
        my $meta = $form->{meta};
        return 0 unless ref $meta eq 'HASH';
        return 0 if grep { exists $meta->{$_} && (!defined $meta->{$_} || ref $meta->{$_}) }
            qw(name version description);
        return 0 if exists $meta->{name} && ($meta->{name} !~ /\S/ || length($meta->{name}) > 255);
    }
    my %names;
    for my $field ( @{ $form->{fields} } ) {
        return 0 unless ref $field eq 'HASH'
            && defined $field->{name} && !ref $field->{name}
            && $field->{name} =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
            && !$names{$field->{name}}++
            && defined $field->{label} && !ref $field->{label} && $field->{label} =~ /\S/
            && defined $field->{type} && !ref $field->{type}
            && $field->{type} =~ /\A(?:text|textarea|number|checkbox|select|multiselect|url|email|date|password)\z/;
        if ( $field->{type} eq 'select' || $field->{type} eq 'multiselect' ) {
            return 0 unless ref $field->{options} eq 'ARRAY';
            for my $option ( @{ $field->{options} } ) {
                return 0 unless ref $option eq 'HASH' && defined $option->{value}
                    && !ref $option->{value} && defined $option->{label} && !ref $option->{label};
            }
        }
    }
    return 1;
}

sub _row {
    my ( $self, $name ) = @_;
    $name = _name($name) // return _error(400, 'Invalid integration name');
    my $dbh = $self->dbh;
    my $row = $dbh->selectrow_hashref(
        'SELECT name, form, data, source_url, downloaded_at, updated_at, access_key FROM integrations WHERE name = ?',
        undef, $name,
    );
    return _db_error() if $dbh->err;
    return _error(404, 'Integration not found') unless $row;
    for my $field (qw(form data)) {
        my $text = $row->{$field};
        return _error(500, 'Invalid stored integration JSON')
            unless defined $text && (utf8::is_utf8($text) || utf8::decode($text));
        my $decoded = eval { $json->decode($text) };
        return _error(500, 'Invalid stored integration JSON') if $@ || ref $decoded ne 'HASH';
        $row->{$field} = $decoded;
    }
    return $row;
}

sub list {
    my ($self) = @_;
    my $dbh = $self->dbh;
    my $rows = $dbh->selectall_arrayref(
        'SELECT name, source_url, downloaded_at, updated_at FROM integrations ORDER BY name',
        { Slice => {} },
    );
    return _db_error() unless $rows;
    return @$rows;
}

sub get_item {
    my ( $self, %args ) = @_;
    my $row = $self->_row($args{name}) or return undef;
    return $row;
}

sub _create {
    my ( $self, %args ) = @_;
    my $key = random_base64url(32);
    my $dbh = $self->dbh;
    my $name = $args{name} // $args{suggested_name};
    my $form = $json->encode($args{form});
    for my $attempt (1 .. 3) {
        my $candidate = $name // ('new-' . random_base64url(6));
        $candidate = substr($name, 0, 246) . '-' . random_base64url(6) if defined $name && $attempt > 1;
        my $ok = $dbh->do(
            'INSERT INTO integrations (name, form, data, access_key, source_url, downloaded_at) '
                . 'VALUES (?, ?, ?, ?, ?, IF(? IS NULL, NULL, NOW()))',
            undef, $candidate, $form, '{}', $key, $args{source_url}, $args{source_url},
        );
        return $self->_row($candidate) if $ok;
        return _db_error() unless ($dbh->err // 0) == 1062;
        last if defined $args{name};
    }
    return _error(409, 'Integration name already exists');
}

sub create {
    my ( $self, %args ) = @_;
    my $name = _name($args{name});
    return _error(400, 'Invalid integration name') if exists $args{name} && !defined $name;
    return $self->_create(name => $name, form => { fields => [] });
}

sub import_form {
    my ( $self, %args ) = @_;
    my $form = _download_form($args{source_url});
    return undef unless $form;
    my $name = _name(($form->{meta} // {})->{name});
    return $self->_create(suggested_name => $name, form => $form, source_url => $args{source_url});
}

sub update {
    my ( $self, %args ) = @_;
    my $row = $self->_row($args{name}) or return undef;
    my $name = exists $args{new_name} ? _name($args{new_name}) : $row->{name};
    return _error(400, 'Invalid integration name') unless defined $name;
    return _error(400, 'Invalid integration form') unless _valid_form($args{form});
    return _error(400, 'Invalid integration data') unless ref $args{data} eq 'HASH';
    return _error(400, 'Invalid form URL') unless _valid_url($args{source_url});
    return _error(400, 'Invalid integration access key')
        if exists $args{access_key} && (!defined $args{access_key} || ref $args{access_key}
            || $args{access_key} !~ /\A[A-Za-z0-9_-]{43,128}\z/);
    my $url = $args{source_url} // '';
    my $changed = $url ne ($row->{source_url} // '');
    my $dbh = $self->dbh;
    my $ok = $dbh->do(
        'UPDATE integrations SET name = ?, form = ?, data = ?, source_url = ?, access_key = COALESCE(?, access_key), '
            . 'downloaded_at = ? WHERE name = ?',
        undef, $name, $json->encode($args{form}), $json->encode($args{data}), $url, $args{access_key},
        $changed ? undef : $row->{downloaded_at}, $row->{name},
    );
    unless (defined $ok) {
        return _error(409, 'Integration name already exists') if ($dbh->err // 0) == 1062;
        return _db_error();
    }
    return _error(404, 'Integration not found') if $name ne $row->{name} && $ok == 0;
    return $self->_row($name);
}

sub remove {
    my ( $self, %args ) = @_;
    my $row = $self->_row($args{name}) or return undef;
    my $ok = $self->dbh->do('DELETE FROM integrations WHERE name = ?', undef, $row->{name});
    return _db_error() unless defined $ok;
    return _error(404, 'Integration not found') unless $ok > 0;
    return { success => JSON::true };
}

sub _download_form {
    my ($url) = @_;
    return _error(400, 'Form URL is not set') unless defined $url && length $url && _valid_url($url);
    my $ua = LWP::UserAgent->new(timeout => 15, max_size => 1024 * 1024, max_redirect => 3,
        protocols_allowed => [qw(http https)], ssl_opts => { verify_hostname => 1 });
    my $response = $ua->get($url);
    return _error(502, 'Cannot download integration form')
        unless $response->is_success && !$response->header('Client-Aborted');
    my $form = eval { JSON->new->utf8->decode($response->content) };
    return _error(400, 'Downloaded form is not valid JSON') if $@;
    return _error(400, 'Downloaded form has an invalid schema') unless _valid_form($form);
    return $form;
}

sub check_update {
    my ( $self, %args ) = @_;
    my $row = $self->_row($args{name}) or return undef;
    my $form = _download_form($row->{source_url});
    return undef unless $form;
    my $remote_version = ($form->{meta} // {})->{version};
    return _error(400, 'Downloaded form must specify meta.version to check for updates')
        unless defined $remote_version && $remote_version =~ /\S/;
    my $saved_version = ($row->{form}->{meta} // {})->{version};
    my $available = !defined $row->{downloaded_at} || !defined $saved_version || $saved_version ne $remote_version;
    return { available => $available ? JSON::true : JSON::false };
}

sub download {
    my ( $self, %args ) = @_;
    my $row = $self->_row($args{name}) or return undef;
    my $form = _download_form($row->{source_url});
    return undef unless $form;
    my $ok = $self->dbh->do(
        'UPDATE integrations SET form = ?, downloaded_at = NOW() WHERE name = ? AND source_url = ?',
        undef, $json->encode($form), $row->{name}, $row->{source_url},
    );
    return _db_error() unless defined $ok;
    my $updated = $self->_row($row->{name}) or return undef;
    return _error(409, 'Form URL changed during download')
        unless ($updated->{source_url} // '') eq $row->{source_url};
    return $updated;
}

sub _render_value {
    my ( $value, $template, $vars ) = @_;
    if ( ref $value eq 'HASH' ) {
        my %result;
        for my $key (keys %$value) {
            $result{$key} = _render_value($value->{$key}, $template, $vars);
            return undef unless report->is_success;
        }
        return \%result;
    }
    if ( ref $value eq 'ARRAY' ) {
        my @result;
        for my $item (@$value) {
            push @result, _render_value($item, $template, $vars);
            return undef unless report->is_success;
        }
        return \@result;
    }
    return $value if !defined $value || ref $value;
    # Inspect JSON rather than stringifying the scalar, which would turn numbers into JSON strings.
    my $encoded = $json->encode($value);
    return $value unless substr($encoded, 0, 1) eq '"' && index($encoded, '{{') >= 0;
    return $template->parse(data => $value, vars => $vars);
}

sub config {
    my ( $self, %args ) = @_;
    my $segment = $args{name} // '';
    return _error(404, 'Integration not found') if $segment =~ /%(?![0-9a-f]{2})/i;
    my $name = _name(uri_unescape($segment));
    return _error(404, 'Integration not found') unless defined $name;
    my $auth = $ENV{HTTP_AUTHORIZATION} // '';
    return _error(401, 'Invalid integration access key') unless $auth =~ /\ABearer ([A-Za-z0-9_-]+)\z/;
    my $key = $1;
    my $row = $self->_row($name) or return undef;
    return _error(401, 'Invalid integration access key')
        unless slow_eq($key, $row->{access_key});
    switch_user(1);
    my $template = get_service('template');
    return _error(500, 'Invalid stored integration form') unless _valid_form($row->{form});
    my %values;
    for my $field (@{ $row->{form}->{fields} }) {
        my $name = $field->{name};
        $values{$name} = exists $row->{data}->{$name} ? $row->{data}->{$name}
            : exists $field->{default} ? $field->{default}
            : $field->{type} eq 'checkbox' ? JSON::false
            : $field->{type} eq 'multiselect' ? []
            : $field->{type} eq 'number' ? undef
            : '';
    }
    my $result = _render_value(\%values, $template, \%values);
    return undef unless report->is_success;
    return $result;
}

1;
