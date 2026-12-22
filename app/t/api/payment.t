use v5.14;
use utf8;

use Test::More;
use Test::Deep;

use Core::Utils qw/
    decode_json
/;
use SHM;

my $user = SHM->new( user_id => 40092 );
my $balance_before = $user->balance;

my $ret = qx(
    curl -s \\
    -H "Content-Type: application/json" \\
    -H "test: 1" \\
    -H "login: admin" \\
    -H "password: admin" \\
    -X PUT \\
    -d '{"user_id":40092,"pay_system_id":"test","money":123.45,"comment":{"comment":"Test payment #4"}}' \\
    http://api/shm/v1/admin/user/payment
);

my $json_ret = decode_json( $ret );

cmp_deeply( $json_ret->{data}->[0], {
    id => ignore(),
    user_id => 40092,
    date => ignore(),
    pay_system_id => 'test',
    money => 123.45,
    comment => {
        comment => 'Test payment #4',
    },
    uniq_key => undef,
}, 'Test API');

# The API has committed the payment: remove it with its spool task, other
# tests rely on the initial data set.
sub rollback_payment {
    my ( $user, $pay_id, $balance ) = @_;
    $user->pays->_delete( where => { id => $pay_id } );
    $user->srv('spool')->_delete( where => { user_id => $user->id } );
    $user->set( balance => $balance );
    $user->commit();
}
rollback_payment( $user, $json_ret->{data}->[0]->{id}, $balance_before );

done_testing();
