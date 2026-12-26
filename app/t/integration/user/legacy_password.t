use v5.14;
use Test::More;
use Digest::SHA qw(sha1_hex);
use Core::System::ServiceManager qw(get_service);
use SHM;

$ENV{SHM_TEST} = 1;
my $admin = SHM->new( user_id => 40092 );
my $suffix = time() . "_$$";
my $primary = "Legacy_Primary_$suffix";
my $email = "legacy_$suffix\@example.com";

no warnings 'redefine';
local *Core::User::make_event = sub { 1 };

my $user = $admin->reg( login => $primary, password => 'Unused123!' );
ok( $user, 'creates a user in the test transaction' ) or BAIL_OUT('Cannot create test user');
ok( $user->logins->add( login => $email, type => 'email' ), 'adds an email account' );

# Clients of 2.x: one sha1 hash salted with users.login, the e-mail account has no own password.
my $legacy = sub {
    $user->set( login => $primary, password => sha1_hex( join '--', $primary, 'OldPass123!' ) );
};

$legacy->();
ok( !$admin->auth( login => $email, password => 'Wrong123!' ), 'wrong password is rejected' );
ok( $admin->auth( login => $email, password => 'OldPass123!' ), 'email accepts the legacy password' );
like( $user->logins->id( $email, ['email'] )->get_password, qr/^\$7\$/, 'email account gets a hash of the current scheme' );
ok( $admin->auth( login => $email, password => 'OldPass123!' ), 'email accepts the password after the upgrade' );

$legacy->();
ok( $admin->auth( login => $primary, password => 'OldPass123!' ), 'mixed-case login accepts the legacy password' );

done_testing();
