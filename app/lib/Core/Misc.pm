package Core::Misc;

use v5.14;
use Core::Utils;
# не используем Core::Base так как методы импортированные в нем перестают работать в misc

sub new {
    my $class = shift;
    return bless {}, $class;
}

use vars qw($AUTOLOAD);
sub AUTOLOAD {
    my $self = shift;

    if ( $AUTOLOAD =~ /^.*::(\w+)$/ ) {
        my $method = $1;

        if ( my $code = Core::Utils->can( $method ) ) {
            my $ret = $code->( convert_template_args(@_) );
            return $ret;
        }

        return undef;
    };
}

# Override hash_merge (use args as it is)
sub hash_merge {
    my $self = shift;
    no strict 'refs';
    return &{"Core::Utils::hash_merge"}( @_ );
}

sub _sha256 {
    my $method = shift;
    my @args = convert_template_args(@_);
    utf8::encode($_) for grep { !ref $_ && utf8::is_utf8($_) } @args;
    return Core::Utils->can($method)->(@args);
}

sub sha256 {
    shift;
    return _sha256('sha256', @_);
}

sub sha256_hex {
    shift;
    return _sha256('sha256_hex', @_);
}

sub convert_template_args {
    my @ret;
    for ( @_ ) {
        if ( ref $_ eq 'HASH' ) {
            push @ret, %{ $_ };
        } else {
            push @ret, $_;
        }
    }
    return @ret;
}

1;
