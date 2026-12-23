use v5.14;
use utf8;

use Core::Utils qw/shm_test_api/;
use Test::More;

# A separate user: the password is really changed in the database.
my $login = sprintf( 'passwd-%d', time );
my $password = 'old_password';

my %reg = shm_test_api(
    url => 'v1/user',
    method => 'PUT',
    data => {
        login => $login,
        password => $password,
    },
);
my $user_id = $reg{json}->{data}->[0]->{user_id};
ok $user_id, 'Test user registered';

subtest 'Try to change user password' => sub {
    my %ret = shm_test_api(
        url => 'v1/user/passwd',
        method => 'POST',
        data => {
            old_password => $password,
            password => 'new_password',
        },
        login => $login,
        password => $password,
    );

    is $ret{success}, 1;
};

subtest 'Try to auth with old password' => sub {
    my %ret = shm_test_api(
        url => 'v1/user/passwd',
        method => 'POST',
        data => {
            old_password => $password,
            password => 'new_password',
        },
        login => $login,
        password => $password,
    );
    is $ret{success}, '';
    like $ret{status_line}, qr/^401/;
};

subtest 'Set old password' => sub {
    my %ret = shm_test_api(
        url => 'v1/user/passwd',
        method => 'POST',
        data => {
            old_password => 'new_password',
            password => $password,
        },
        login => $login,
        password => 'new_password',
    );

    is $ret{success}, 1;
};

subtest 'Reject changing another login' => sub {
    my %ret = shm_test_api(
        url => 'v1/user/passwd',
        method => 'POST',
        data => {
            login => 'admin',
            old_password => $password,
            password => 'should_not_work',
        },
        login => $login,
        password => $password,
    );

    is $ret{success}, '';
    is $ret{json}->{error}, 'Account not found';
};

my %del = shm_test_api(
    url => "v1/admin/user?user_id=$user_id",
    method => 'DELETE',
    login => 'admin',
    password => 'admin',
);
is $del{success}, 1, 'Test user removed';

done_testing();

exit 0;
