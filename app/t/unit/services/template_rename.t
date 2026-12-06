use v5.14;
use utf8;
use Test::More;
use Core::Template;

{
    package Test::RenameReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
}
{
    package Test::RenameDB;
    sub err { $_[0]->{error} }
    sub errstr { 'simulated database error' }
    sub do {
        my ( $self, $sql, $attrs, $new, $old ) = @_;
        $self->{sql} = $sql;
        $self->{error} = 0;
        if ( $self->{fail} ) {
            $self->{error} = 999;
            return undef;
        }
        return 0 unless exists $self->{rows}->{$old};
        if ( exists $self->{rows}->{$new} ) {
            $self->{error} = 1062;
            return undef;
        }
        $self->{rows}->{$new} = delete $self->{rows}->{$old};
        return 1;
    }
}
{
    package Test::RenameTemplate;
    use parent 'Core::Template';
    sub dbh { $_[0]->{dbh} }
    sub reset_cache { $_[0]->{reset_count}++ }
    sub log {}
}
{
    package Test::RenameLogger;
    sub error { $_[0]->{error} = $_[1] }
}

my $report = bless {}, 'Test::RenameReport';
my $logger = bless {}, 'Test::RenameLogger';
my $original = { data => 'code', settings => { x => 1 }, meta => { cloud_template_id => 'cloud-id' } };
my $dbh = bless { rows => { 'старый' => $original, 'existing' => { data => 'other' } } }, 'Test::RenameDB';
my $template = bless {
    dbh => $dbh,
}, 'Test::RenameTemplate';
no warnings 'redefine';
local *Core::Template::report = sub { $report };
local *Core::Template::logger = sub { $logger };

is_deeply( $template->api_rename(id => 'старый', new_id => 'каталог/новый'),
    { success => 1, id => 'каталог/новый' }, 'renames template into another directory' );
is_deeply( $dbh->{rows}->{'каталог/новый'}, $original, 'preserves contents and cloud metadata' );
ok( !exists $dbh->{rows}->{'старый'}, 'old path no longer exists' );
is( $dbh->{sql}, 'UPDATE templates SET id = ? WHERE id = ?', 'updates only the template id' );
is( $template->{reset_count}, 1, 'invalidates template cache' );

ok( !defined $template->api_rename(id => 'каталог/новый', new_id => 'existing'), 'refuses duplicate destination' );
is( $report->{status}, 409, 'duplicate destination reports conflict' );
is_deeply( $dbh->{rows}->{'каталог/новый'}, $original, 'duplicate destination does not alter source' );
ok( !defined $template->api_rename(id => 'missing', new_id => 'new'), 'rejects missing source' );
is( $report->{status}, 404, 'missing source reports not found' );
for my $path ('../bad', 'bad//path', 'bad name', 'a' x 33, 'каталог/новый') {
    ok( !defined $template->api_rename(id => 'каталог/новый', new_id => $path), "rejects invalid destination $path" );
    is( $report->{status}, 400, 'invalid destination reports client error' );
}
$dbh->{fail} = 1;
ok( !defined $template->api_rename(id => 'каталог/новый', new_id => 'new'), 'reports database failure' );
is( $report->{status}, 500, 'database error is a server error' );
is_deeply( $dbh->{rows}->{'каталог/новый'}, $original, 'database error leaves source intact' );

done_testing;
