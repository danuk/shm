use v5.14;
use utf8;

use Core::Utils qw/shm_test_api/;

use Test::More;
use Test::Deep;

use SHM;
my $user = SHM->new( user_id => 40094 );
my $balance_before = $user->balance;

# The API has committed the payment: remove it with its spool task, other
# tests rely on the initial data set.
sub rollback_payment {
    my ( $user, $pay_id, $balance ) = @_;
    $user->pays->_delete( where => { id => $pay_id } );
    $user->srv('spool')->_delete( where => { user_id => $user->id } );
    $user->set( balance => $balance );
    $user->commit();
}

my $payment = 123;
my %ret = shm_test_api(
    url => '/v1/admin/user/payment',
    login => 'admin',
    password => 'admin',
    method => 'PUT',
    data => {
        user_id => 40094,
        money => $payment,
        pay_system_id => 'manual',
    },
);

cmp_deeply( $ret{json}->{data}->[0], {
    id => ignore(),
    user_id => 40094,
    money => 123,
    pay_system_id => 'manual',
    date => ignore(),
    comment => undef,
    uniq_key => undef,
}, 'Test /v1/admin/user/payment');

$user->commit;
$user->reload();

is $user->balance, $balance_before + $payment, 'Check balance after payment';

rollback_payment( $user, $ret{json}->{data}->[0]->{id}, $balance_before );

done_testing();

exit 0;

