package Core::Template;

use v5.14;
use utf8;
use parent 'Core::Base';
use Core::Base;
use Core::Const;
use Template;
use Template::Stash;
use File::Find qw(find);
use File::Basename;
use File::Path qw(make_path);
use Errno qw(EEXIST);

use Core::Utils qw(
    encode_json_perl
    encode_json
    decode_json
    parse_args
    parse_headers
    blessed
    encode_base64url
    decode_base64url
    to_query_string
    read_file
    write_file
);

my $dir = 'data/templates';

# Automatically create constants hash from Core::Const exports
sub _get_constants {
    state $constants;
    return $constants if $constants;

    my %c;
    # Get all exported constants from Core::Const
    no strict 'refs';
    for my $const_name (@Core::Const::EXPORT) {
        if (defined &{"Core::Const::$const_name"}) {
            $c{$const_name} = &{"Core::Const::$const_name"}();
        }
    }
    use strict 'refs';

    $constants = \%c;
    return $constants;
}

sub init {
    my $self = shift;
    my %args = (
        @_,
    );

    return $self if $ENV{SHM_TEST};

    $self->{file_mode} = 1 if -d $dir;
    return $self;
}

# fake
sub table { return 'templates' };
sub dbh { shift->dbh_auto_commit };

sub lock {
    my $self = shift;
    return 1 if $self->{file_mode};
    return $self->SUPER::lock( @_ );
}

sub structure {
    return {
        id => {
            type => 'text',
            key => 1,
            title => 'имя шаблона',
        },
        data => {
            type => 'text',
            title => 'шаблон',
        },
        settings => { type => 'json', value => {} },
        meta => { type => 'json', value => {} },
    }
}

sub _api_meta {
    my ( $incoming, $existing ) = @_;
    my %meta = %$incoming;
    for my $field ( qw(rating installs owner) ) {
        delete $meta{$field};
        $meta{$field} = $existing->{$field} if exists $existing->{$field};
    }
    return \%meta;
}

sub api_favorites {
    my $user = get_service('user')->authenticated;
    my $settings = $user->get_settings;
    unless ( ref $settings eq 'HASH' ) {
        report->status( 500 );
        report->add_error('Invalid user settings');
        return undef;
    }
    my $favorites = $settings->{template_favorites};
    $favorites = [] unless defined $favorites;
    unless ( ref $favorites eq 'ARRAY'
        && !grep { !defined $_ || ref $_ || !length $_ } @$favorites ) {
        report->status( 500 );
        report->add_error('Invalid template favorites');
        return undef;
    }
    return { favorites => $favorites };
}

sub api_set_favorite {
    my ( $self, %args ) = @_;
    unless ( defined $args{id} && !ref $args{id} && length $args{id}
        && defined $args{favorite} && !ref $args{favorite} && $args{favorite} =~ /\A[01]\z/ ) {
        report->status( 400 );
        report->add_error('Invalid template favorite');
        return undef;
    }
    my $current = $self->api_favorites or return undef;
    my @favorites = grep { $_ ne $args{id} } @{ $current->{favorites} };
    push @favorites, $args{id} if $args{favorite};
    my $user = get_service('user')->authenticated;
    unless ( $user->set_settings({ template_favorites => \@favorites }) ) {
        report->status( 500 );
        report->add_error('Cannot save template favorites');
        return undef;
    }
    return { favorites => \@favorites };
}

sub _rename_file_template {
    my ( $self, $id, $new_id ) = @_;
    if ( $id =~ m{\A/|/\z|//|(?:\A|/)\.\.?(/|\z)|\x00} ) {
        report->status( 400 );
        report->add_error('Invalid template path');
        return undef;
    }

    my ( @linked, @removed );
    my $status = 500;
    my $error = 'Cannot rename template';
    my $ok = eval {
        for my $path ( dirname($id), dirname($new_id) ) {
            my $current = $dir;
            die "Unsafe template directory\n" if -l $current || !-d $current;
            next if $path eq '.';
            for my $part ( split '/', $path ) {
                $current .= "/$part";
                die "Unsafe template directory\n" if -l $current || (-e $current && !-d $current);
            }
        }
        my $source = "$dir/$id.tpl";
        unless ( -e $source || -l $source ) {
            $status = 404;
            $error = 'Template not found';
            die "Template not found\n";
        }
        my @files;
        for my $suffix (qw(tpl tpls tplm)) {
            my $from = "$dir/$id.$suffix";
            my $to = "$dir/$new_id.$suffix";
            die "Unsafe template file\n" if -l $from || (-e $from && !-f $from);
            if ( -e $to || -l $to ) {
                $status = 409;
                $error = 'Template path already exists';
                die "Template path already exists\n";
            }
            push @files, [ $from, $to ] if -e $from;
        }
        die "Template file disappeared\n" unless grep { $_->[0] eq $source } @files;
        my $destination_dir = dirname("$dir/$new_id");
        unless ( -d $destination_dir ) {
            my $errors;
            make_path( $destination_dir, { error => \$errors } );
            die "Cannot create template directory\n" if @$errors;
        }
        for my $pair ( reverse @files ) {
            my ( $from, $to ) = @$pair;
            unless ( link $from, $to ) {
                if ( $! == EEXIST ) {
                    $status = 409;
                    $error = 'Template path already exists';
                }
                die "Cannot link template file: $!\n";
            }
            push @linked, [ $from, $to ];
        }
        for my $pair ( reverse @linked ) {
            my @source = lstat $pair->[0];
            my @target = lstat $pair->[1];
            die "Template file changed during rename\n" unless @source && @target
                && -f _ && $source[0] == $target[0] && $source[1] == $target[1];
            unlink $pair->[0] or die "Cannot remove old template file: $!\n";
            push @removed, $pair;
        }
        1;
    };
    unless ( $ok ) {
        my $cause = $@ || 'Unknown file error';
        my $rollback_failed = 0;
        for my $pair ( @removed ) {
            unless ( link $pair->[1], $pair->[0] ) {
                logger->error("Cannot restore template file $pair->[0]: $!");
                $rollback_failed = 1;
            }
        }
        for my $pair ( reverse @linked ) {
            my @source = lstat $pair->[0];
            my @target = lstat $pair->[1];
            if ( @target && @source && $source[0] == $target[0] && $source[1] == $target[1] ) {
                unless ( unlink $pair->[1] ) {
                    logger->error("Cannot remove renamed template file $pair->[1]: $!");
                    $rollback_failed = 1;
                }
            } elsif ( @target ) {
                $rollback_failed = 1;
            }
        }
        logger->error("Cannot rename file template: $cause");
        report->status( $rollback_failed ? 500 : $status );
        report->add_error( $rollback_failed ? 'Cannot rename template; check old and new files' : $error );
        return undef;
    }
    return 1;
}

sub api_rename {
    my ( $self, %args ) = @_;
    my ( $id, $new_id ) = @args{qw(id new_id)};
    unless ( defined $id && !ref $id && length $id
        && defined $new_id && !ref $new_id && ($self->{file_mode} || length($new_id) <= 32)
        && $new_id =~ m{\A[\p{L}\p{M}\p{N}_-]+(?:/[\p{L}\p{M}\p{N}_-]+)*\z}
        && $id ne $new_id ) {
        report->status( 400 );
        report->add_error('Invalid template path');
        return undef;
    }
    if ( $self->{file_mode} ) {
        return undef unless $self->_rename_file_template( $id, $new_id );
        $self->reset_cache;
        return { success => 1, id => $new_id };
    }
    my $dbh = $self->dbh;
    my $query = 'UPDATE templates SET id = ? WHERE id = ?';
    $self->log( $query, [ $new_id, $id ] );
    my $rows = $dbh->do( $query, undef, $new_id, $id );
    unless ( defined $rows ) {
        my $error = $dbh->err // 0;
        my $message = $dbh->errstr // 'Unknown database error';
        if ( $error == 1062 ) {
            report->status( 409 );
            report->add_error('Template path already exists');
        } else {
            logger->error("Cannot rename template: $message");
            report->status( 500 );
            report->add_error('Cannot rename template');
        }
        return undef;
    }
    unless ( $rows == 1 ) {
        report->status( 404 );
        report->add_error('Template not found');
        return undef;
    }
    $self->reset_cache;
    return { success => 1, id => $new_id };
}

sub api_add {
    my ( $self, %args ) = @_;
    my $id = $args{id};
    unless ( defined $id && !ref $id && $id =~ m{\A[\p{L}\p{M}\p{N}_-]+(?:/[\p{L}\p{M}\p{N}_-]+)*\z} ) {
        report->status( 400 );
        report->add_error('Invalid template path');
        return undef;
    }
    $args{meta} = _api_meta( $args{meta}, {} ) if ref $args{meta} eq 'HASH';
    return $self->SUPER::api_add( %args );
}

sub api_set {
    my ( $self, %args ) = @_;
    if ( ref $args{meta} eq 'HASH' ) {
        my $current = $self->get;
        my $existing = ref $current->{meta} eq 'HASH' ? $current->{meta} : {};
        $args{meta} = _api_meta( $args{meta}, $existing );
    }
    return $self->SUPER::api_set( %args );
}

sub parse {
    my $self = shift;
    my %args = (
        usi => undef,
        data => undef,
        task => undef,
        server_id => undef,
        event_name => undef,
        vars => {},
        START_TAG => '{{',
        END_TAG => '}}',
        get_smart_args( @_ ),
    );

    my $source = $args{data} ? \$args{data} : $self->id;
    return '' unless $source;

    my (
        $pay_id,
        $bonus_id,
        $task_id,
    );

    my $task = delete $args{task};

    if ( $task && blessed( $task ) ) {
        $args{event_name} //= $task->event->{name};
        $pay_id = $task->get_settings->{pay_id};
        $bonus_id = $task->get_settings->{bonus_id};
        $task_id = $task->id,
    }

    my $vars = {
        user => sub { $self->srv('user', defined $_[0] ? (_id => $_[0]) : () ) },
        us => sub { $self->srv('us', _id => $args{usi} || $_[0] ) },
        $task ? ( task => $task ) : (),
        server => sub { $self->srv('server', _id => $args{server_id} || $_[0] ) },
        servers => sub { $self->srv('server') },
        sg => sub { $self->srv('ServerGroups', defined $_[0] ? (_id => $_[0]) : () ) },
        pay => sub { $self->srv('pay', _id => $pay_id || $_[0] ) },
        bonus => sub { $self->srv('bonus', _id => $bonus_id || $_[0] ) },
        wd => sub { $self->srv('withdraw', defined $_[0] ? (_id => $_[0]) : () ) },
        config => sub { $self->srv('config')->data_by_name },
        tpl => $self,
        service => sub { $self->srv('service', defined $_[0] ? (_id => $_[0]) : () ) },
        services => sub { $self->srv('service') },
        storage => sub { $self->srv('storage', defined $_[0] ? (_id => $_[0]) : () ) },
        telegram => sub { $self->srv('Transport::Telegram', task => $task) },
        tg_api => sub { encode_json_perl( shift, pretty => 1 ) }, # for testing templates
        response => { test_data => 1 },  # for testing templates
        http => sub { $self->srv('Transport::Http') },
        ssh => sub { $self->srv('Transport::Ssh') },
        mail => sub { $self->srv('Transport::Mail') },
        s3 => sub { $self->srv('S3') },
        spool => sub { $self->srv('Spool', $task_id ? (task_id => $task_id) : (), defined $_[0] ? (_id => $_[0]) : () ) },
        spool_queue => sub { $self->srv('SpoolQueue') },
        promo => sub { $self->srv('promo', defined $_[0] ? (_id => $_[0]) : () ) },
        misc => sub { $self->srv('misc') },
        logger => sub { $self->srv('logger') },
        report => sub { $self->srv('report') },
        cache => sub { $self->srv('Core::System::Cache') },
        currency => sub { $self->srv('Cloud::Currency') },
        profile => sub { $self->srv('Profile') },
        env => \%ENV,
        $args{event_name} ? ( event_name => uc $args{event_name} ) : (),
        %{ $args{vars} }, # do not move it upper. It allows to override promo end others
        request => sub {
            my %params = parse_args();
            my %headers = parse_headers();

            return {
                params => \%params,
                headers => \%headers,
            };
        },
        ref => sub {
            my $data = shift;
            return ref $data eq 'HASH' ? [ $data ] : ( $data || [] );
        },
        toJson => sub {
            my $data = shift;
            # for compatibility with other Cyrillic texts in the templates
            return encode_json_perl( $data );
        },
        fromJson => sub {
            my $data = shift;
            return decode_json( $data );
        },
        dump => sub {
            use Data::Dumper;
            return Dumper( @_ );
        },
        toQueryString => sub { to_query_string( shift ) },
        toBase64Url => sub { encode_base64url( shift ) },
        fromBase64Url => sub { decode_base64url( shift ) },

        # for filter()
        isNull => sub { return \'isNull' },
        isNotNull => sub { return \'isNotNull' },
        isEmpty => sub { return \'isEmpty' },
        isNotEmpty => sub { return \'isNotEmpty' },
        isTrue => sub { return \'isTrue' },
        isFalse => sub { return \'isFalse' },
        # Numeric comparisons
        lt => sub { return \('lt:' . ($_[0] // '')) },  # less than
        gt => sub { return \('gt:' . ($_[0] // '')) },  # greater than
        le => sub { return \('le:' . ($_[0] // '')) },  # less than or equal
        ge => sub { return \('ge:' . ($_[0] // '')) },  # greater than or equal
        eq => sub { return \('eq:' . ($_[0] // '')) },  # equal to
        ne => sub { return \('ne:' . ($_[0] // '')) },  # not equal to
        between => sub {
            my ($min, $max) = @_;
            return \("between:$min:$max") if defined $min && defined $max;
        },
        # Sign checks
        isPositive => sub { return \'isPositive' },  # greater than 0
        isNegative => sub { return \'isNegative' },  # less than 0
        isNonNegative => sub { return \'isNonNegative' },  # greater than or equal to 0
        isNonPositive => sub { return \'isNonPositive' },  # less than or equal to 0

        null => \'null',
        true => \'true',
        false => \'false',

        # Constants from Core::Const (automatically loaded directly)
        %{ _get_constants() },
    };

    state $vmethods_registered;
    unless ( $vmethods_registered ) {
        my %list_vmethods = (
            sort_by_key => sub {
                my ( $list, @args ) = @_;
                return Core::Utils::sort_by_keys( $list, @args );
            },
            pluck => sub {
                my ( $list, @args ) = @_;
                return Core::Utils::pluck( $list, @args );
            },
        );

        Template::Stash->define_vmethod( list => $_ => $list_vmethods{$_} )
            for keys %list_vmethods;

        $vmethods_registered = 1;
    }

    # Cache Template objects — they are stateless and safe to reuse across requests
    state %tt_cache;
    my $cache_key = $args{START_TAG} . '|' . $args{END_TAG};
    my $template = $tt_cache{$cache_key} //= do {
        my %tt_config = (
            START_TAG   => quotemeta( $args{START_TAG} ),
            END_TAG     => quotemeta( $args{END_TAG} ),
            ANYCASE     => 1,
            INTERPOLATE => 0,
            PRE_CHOMP   => 1,
            EVAL_PERL   => 1,
        );
        Template->new({
            %tt_config,
            LOAD_TEMPLATES => [ Core::Template::Provider->new( \%tt_config ) ],
        });
    };

    my $result = "";
    # Existing reset templates call user.set_new_passwd without arguments.
    local $Core::User::Passwd::RESET_CONTEXT =
        $task && blessed($task) && uc($args{event_name} // '') eq 'USER_PASSWORD_RESET'
        && $task->get_user_id && $task->get_settings->{reset_login}
        ? { user_id => $task->get_user_id, login => $task->get_settings->{reset_login} }
        : undef;
    unless ($template->process( $source, $vars, \$result )) {
        my $err = "Template render error: " . $template->error();
        logger->error( $err );
        report->add_error( $err );

        if ( $task && blessed( $task ) ) {
            $task->answer(
                status => FAIL,
            );
        }
        return $err;
    }

    $result =~s/^(\s+|\n|\r)+//;
    $result =~s/(\s+|\n|\r)+$//;

    return $result;
}

sub used_from_http {
    my $self = shift;
    my $flag = shift;

    if ( $flag ) {
        $self->{used_from_http} = 1;
    }
    return $self->{used_from_http} || 0;
}

sub parse_for_api {
    my $self = shift;
    my %args = (
        id => undef,
        do_not_parse => 0,
        @_,
    );

    delete $args{data};

    my $template = $self->id( delete $args{id} );

    unless ( $template ) {
        logger->warning("Template not found");
        report->add_error('Template not found');
        return undef;
    }

    if ( $template->get_settings->{deny_for_http_user} && !$self->user->is_admin ) {
        logger->warning('Template is not allowed for http use by user');
        report->add_error('Template is not allowed for http use by user');
        return undef;
    }

    $template->used_from_http( 1 );

    if ( $args{do_not_parse} ) {
        return $template->get_data;
    } else {
        return scalar $template->parse( %args );
    }
}

sub execute_form_for_api {
    my ( $self, %args ) = @_;
    my $template = $self->id( $args{id} );
    unless ( $template ) {
        report->status( 404 );
        report->add_error('Template not found');
        return undef;
    }

    my $meta = $template->get->{meta};
    my $fields = ref $meta eq 'HASH' && ref $meta->{form} eq 'HASH'
        ? $meta->{form}->{fields} : undef;
    my %vars = %{ $args{vars} };
    if ( ref $fields eq 'ARRAY' ) {
        for my $field ( @$fields ) {
            next unless ref $field eq 'HASH' && $field->{template};
            my $name = $field->{name};
            next unless defined $name && !ref $name && exists $vars{$name};
            next if !defined $vars{$name} || ref $vars{$name} || $vars{$name} !~ /\{\{/;
            $vars{$name} = $template->parse( data => $vars{$name}, vars => $args{vars} );
            return undef unless report->is_success;
        }
    }
    $args{vars} = \%vars;
    return $self->parse_for_api( %args );
}

sub parse_for_public {
    my $self = shift;
    my %args = (
        id => undef,
        @_,
    );

    delete $args{data};

    my $template = $self->id( $args{id} );
    unless ( $template ) {
        logger->warning("Template not found");
        report->add_error('Template not found');
        return undef;
    }

    my $settings = $template->get_settings || {};

    unless ( $settings->{allow_public} ) {
        logger->warning("Template not public");
        report->add_error('Permission denied: template is not public');
        return undef;
    }

    return $self->parse_for_api( %args, do_not_parse => $settings->{no_parse} );
}

sub read_dir_recursive {
    my @dirs = @_;
    my @files;
    find( {
            wanted => sub {
                for ( glob "\"$_/*.tpl\"" ) {
                    $_=~s/^\.\///;
                    $_=~s/^$dir\///;
                    $_=~s/\.tpl$//;
                    utf8::decode($_) unless utf8::is_utf8($_);
                    push @files, $_;
                };
            },
            no_chdir => 1
        }, @dirs
    );
    return @files;
}

sub read_template_from_file {
    my $file = sprintf("%s/%s.tpl", $dir, shift );
    my $data = read_file( $file );
    if ( ref $data ) {
        report->error( $file, $data->{error} );
        return undef;
    }

    utf8::decode( $data );
    return $data;
}

sub read_settings_from_file {
    my $file = sprintf("%s/%s.tpls", $dir, shift );
    my $data = read_file( $file );
    if ( ref $data ) {
        report->error( $file, $data->{error} ) if -f $file;
        return;
    }

    utf8::decode( $data );
    return $data;
}

sub read_meta_from_file {
    my $file = sprintf("%s/%s.tplm", $dir, shift );
    my $data = read_file( $file );
    if ( ref $data ) {
        report->error( $file, $data->{error} ) if -f $file;
        return;
    }

    utf8::decode( $data );
    return $data;
}

sub write_template_to_file {
    my $template = shift;
    my $file = sprintf("%s/%s.tpl", $dir, $template );
    my $data = shift;
    my $settings = shift;
    my $meta = shift;
    my $ret = write_file( $file, $data );
    if ( ref $ret ) {
        report->error( $file, $ret->{error} );
        return;
    }

    if ( $settings ) {
        my $json = encode_json( $settings, pretty => 1 );
        my $file = sprintf("%s/%s.tpls", $dir, $template );
        my $ret = write_file( $file, $json );
        if ( ref $ret ) {
            report->error( $file, $ret->{error} );
            return;
        }
    }

    if ( $meta ) {
        my $json = encode_json( $meta, pretty => 1 );
        my $file = sprintf("%s/%s.tplm", $dir, $template );
        my $ret = write_file( $file, $json );
        if ( ref $ret ) {
            report->error( $file, $ret->{error} );
            return;
        }
    }

    return 1;
}

sub _db_list {
    my $self = shift;
    my %args = (
        @_,
    );

    if ( my $id = $args{id} ) {
        $args{where}->{id} ||= $id;
    }

    if ( my $filter = delete $args{filter} ) {
        my $where = $self->query_for_filtering( %$filter );
        $args{where} = {
            %{ $args{where} || {} },
            %{ $where || {} },
        };
    }

    return $self->SUPER::_list( %args );
}

sub _list {
    my $self = shift;
    my %args = (
        @_,
    );

    return $self->_db_list( @_ ) unless $self->{file_mode};

    if ( my $filter = delete $args{filter} ) {
        my $where = $self->query_for_filtering( %$filter );
        $args{where} = { %{ $args{where} || {} }, %{ $where || {} } };
    }

    my @data;

    if ( my $id = $args{id} || $args{where}->{'templates.id'} ) {
        my $data = read_template_from_file( $id );
        push @data, {
            id => $id,
            data => $data,
            settings => decode_json( read_settings_from_file( $id )) || {},
            meta => decode_json( read_meta_from_file( $id )) || {},
        } if defined $data;
    } else {
        for ( $self->read_dir_recursive( $dir ) ) {
            push @data, {
                id => $_,
                settings => decode_json( read_settings_from_file( $_ )) || {},
                meta => decode_json( read_meta_from_file( $_ )) || {},
            }
        }
        if ( my $where = $args{where} ) {
            my $id_filter_key = exists $where->{id} ? 'id' : exists $where->{'templates.id'} ? 'templates.id' : undef;

            if ( $id_filter_key ) {
                my $id_filter = $where->{$id_filter_key};

                if ( ref $id_filter eq 'HASH' && exists $id_filter->{'-like'} ) {
                    my $pattern = $id_filter->{'-like'};
                    $pattern =~ s/%/.*/g;
                    $pattern =~ s/_/./g;
                    @data = grep { $_->{id} =~ /$pattern/i } @data;
                }
                elsif ( !ref $id_filter ) {
                    @data = grep { $_->{id} eq $id_filter } @data;
                }
            }
        }
    }
    return wantarray ? @data : \@data;
}

sub _db_add {
    my $self = shift;
    my %args = (
        @_,
    );

    return $self->SUPER::add(
        %args,
        data => defined $args{data} ? $args{data} : delete $args{PUTDATA},
    );
}

sub add {
    my $self = shift;
    my %args = (
        @_,
    );

    return $self->_db_add( @_ ) unless $self->{file_mode};

    my $id = $args{id};

    if ( -f sprintf("%s/%s.tpl", $dir, $id ) ) {
        report->error("File already exists");
        return 0;
    }

    # Create path
    my $path = dirname( $id );
    if ( $path ne '.') {
        make_path( "$dir/$path" );
    }

    $self->{res}->{id} = $id;
    return $self->set( %args );
}

sub _db_set {
    my $self = shift;
    my %args = (
        @_,
    );

    return $self->SUPER::set(
        %args,
        data => defined $args{data} ? $args{data} : delete $args{POSTDATA},
    );
}

sub set {
    my $self = shift;
    my %args = (
        @_,
    );

    $self->reset_cache();

    return $self->_db_set( @_ ) unless $self->{file_mode};

    $self->{res}->{data} = $args{data};
    $self->{res}->{settings} = $args{settings};
    $self->{res}->{meta} = $args{meta} if exists $args{meta};

    return unless write_template_to_file(
        $self->id,
        defined $args{data} ? $args{data} : defined $args{PUTDATA} ? $args{PUTDATA} : $args{POSTDATA},
        $args{settings},
        $args{meta},
    );

    return $self->id;
};

sub _delete {
    my $self = shift;
    my %args = (
        @_,
    );

    unless ( $self->{file_mode} ) {
        # The same call works for both storages: _delete( id => ... )
        my $id = delete $args{id};
        $args{where} //= { id => $id } if defined $id;
        return $self->SUPER::_delete( %args );
    }

    my $template = sprintf("%s/%s.tpl", $dir, $args{id} );
    my $settings = sprintf("%s/%s.tpls", $dir, $args{id} );
    my $meta = sprintf("%s/%s.tplm", $dir, $args{id} );

    unless ( -f $template ) {
        report->error("Template not found");
        return 0;
    }

    unlink $template;
    unlink $settings;
    unlink $meta;
    return 1;
}

package Core::Template::Provider;

use parent 'Template::Provider';
use Template::Constants ':status';
use Core::System::ServiceManager qw( get_service );

# Загружает шаблон по имени из БД или файлов через Core::Template сервис
sub _load {
    my ( $self, $name ) = @_;

    # Scalar refs are inline templates — delegate to base class
    return $self->SUPER::_load( $name ) if ref $name eq 'SCALAR';

    $name =~ s{^\./}{};
    $name =~ s{\.tpl$}{};
    my $tpl = get_service('template', _id => $name ) || return ( undef, STATUS_DECLINED );

    return {
        name => $name,
        text => $tpl->get_data,
        time => time(),
        load => time(),
    };
}

1;
