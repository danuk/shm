use v5.14;

use Test::More;

$ENV{SHM_TEST} = 1;

use Core::System::ServiceManager qw( get_service );
use SHM;

# `_delete` without a condition must not wipe the table

SHM->new( user_id => 1 ); # admin: may add a template with a given id

sub count_rows { return scalar( my @rows = get_service( shift )->_list ) }

my $events = get_service('events');
my $total = count_rows('events');
ok( $total > 1, 'There are rows to lose' );

is( $events->_delete(), undef, 'No arguments: refused' );
is( $events->_delete( id => 1 ), undef, 'Key outside of `where`: refused' );
is( $events->_delete( where => {} ), undef, 'Empty `where`: refused' );
is( count_rows('events'), $total, 'Nothing is deleted' );

my ( $row ) = $events->_list;
ok( $events->_delete( where => { id => $row->{id} } ), 'Delete by condition' );
is( count_rows('events'), $total - 1, 'Exactly one row is deleted' );

ok( $events->_delete( all => 1 ), 'Explicit clearing' );
is( count_rows('events'), 0, 'Table is empty' );

# Templates are saved in autocommit mode (no rollback): use an own one
my $templates = count_rows('template');
ok( $templates > 0, 'There are templates' );
get_service('template')->add( id => 'delete_guard_test', data => 'test' );
is( count_rows('template'), $templates + 1, 'Test template added' );
ok( get_service('template')->_delete( id => 'delete_guard_test' ), 'Template is deleted by id' );
is( count_rows('template'), $templates, 'Other templates are kept' );

done_testing();
