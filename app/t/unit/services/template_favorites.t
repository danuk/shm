use v5.14;
use utf8;
use Test::More;
use Core::Template;

{
    package Test::FavoritesUser;
    sub authenticated { $_[0] }
    sub get_settings { $_[0]->{settings} }
    sub set_settings {
        my ( $self, $data ) = @_;
        return undef if $self->{fail};
        $self->{settings}->{$_} = $data->{$_} for keys %$data;
        return 1;
    }
}
{
    package Test::FavoritesReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}

my $user = bless { settings => { unrelated => 1 } }, 'Test::FavoritesUser';
my $other = bless { settings => {} }, 'Test::FavoritesUser';
my $report = bless {}, 'Test::FavoritesReport';
my $template = bless {}, 'Core::Template';
no warnings 'redefine';
local *Core::Template::get_service = sub { $user };
local *Core::Template::report = sub { $report };

is_deeply( $template->api_favorites, { favorites => [] }, 'new user has no favorites' );
is_deeply( $template->api_set_favorite(id => 'папка/шаблон', favorite => 1), { favorites => ['папка/шаблон'] }, 'adds a favorite' );
is_deeply( $template->api_set_favorite(id => 'папка/шаблон', favorite => 1), { favorites => ['папка/шаблон'] }, 'adding twice does not duplicate' );
is( $user->{settings}->{unrelated}, 1, 'keeps other settings' );
my $first = $user;
$user = $other;
is_deeply( $template->api_favorites, { favorites => [] }, 'favorites are personal' );
$user = $first;
is_deeply( $template->api_set_favorite(id => 'папка/шаблон', favorite => 0), { favorites => [] }, 'removes a favorite' );
is_deeply( $template->api_set_favorite(id => 'old name.tpl', favorite => 1), { favorites => ['old name.tpl'] }, 'supports existing template names' );
is_deeply( $template->api_set_favorite(id => 'old name.tpl', favorite => 0), { favorites => [] }, 'removes existing template names' );
ok( !defined $template->api_set_favorite(id => '', favorite => 1), 'rejects empty ID' );
is( $report->{status}, 400, 'empty ID is a client error' );
$user->{fail} = 1;
ok( !defined $template->api_set_favorite(id => 'ok', favorite => 1), 'reports write failure' );
is( $report->{status}, 500, 'write failure is a server error' );
is_deeply( $user->{settings}->{template_favorites}, [], 'does not claim to save on failure' );
$user->{settings}->{template_favorites} = 'invalid';
ok( !defined $template->api_favorites, 'rejects malformed stored favorites' );
is( $report->{status}, 500, 'malformed favorites are a server error' );

done_testing();
