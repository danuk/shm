use v5.14;
use Test::More;
use Digest::SHA qw(sha1_hex sha256_hex);
use Core::System::ServiceManager qw(get_service);
use SHM;

$ENV{SHM_TEST} = 1;
open my $original_stderr, '>&', \*STDERR or die "Cannot duplicate stderr: $!";
my $admin = SHM->new( user_id => 40092 );
open STDERR, '>&', $original_stderr or die "Cannot restore stderr: $!";
my $suffix = time() . "_$$";
my $primary = "passwd_primary_$suffix";
my $email = "passwd_email_$suffix\@example.com";
my $other = "passwd_other_$suffix\@example.com";
my $inherited = "passwd_inherited_$suffix\@example.com";

no warnings 'redefine';
local *Core::User::make_event = sub { 1 };
local *Core::User::Passwd::_passwd_reset_code_rate_limit = sub { 1 };
local *Core::System::Logger::debug = sub {};

my $user = $admin->reg( login => $primary, password => 'PrimaryOld123!' );
ok( $user, 'creates a user in the test transaction' ) or BAIL_OUT('Cannot create test user');
ok( $user->logins->add( login => $email, type => 'email' ), 'adds secondary email' );
ok( $user->logins->add( login => $other, type => 'email' ), 'adds another email' );
ok( $user->logins->add( login => $inherited, type => 'email' ), 'adds an email with an inherited password' );
my $email_account = $user->logins->id( $email, ['email'] );
my $other_account = $user->logins->id( $other, ['email'] );
$email_account->set_settings({
    email => { verified => 1 },
    reset_password_code => { code_hash => sha256_hex('012345'), expires => time() + 600, attempts => 0 },
});
$email_account->set_password('EmailOld123!');
$other_account->set_password('OtherOld123!');
my $original_user_hash = $user->get->{password};

my $result = $admin->passwd_reset_code_verify(
    email => $email, code => '012345', password => 'EmailNew123!',
);
is( $result->{msg}, 'Password reset successful', 'resets secondary email by code' );
is( $user->reload->{password}, $original_user_hash, 'does not modify users.password' );
ok( $admin->auth( login => $email, password => 'EmailNew123!' ), 'secondary email accepts its new password' );
ok( $admin->auth( login => $primary, password => 'PrimaryOld123!' ), 'primary login keeps its password' );
ok( $admin->auth( login => $other, password => 'OtherOld123!' ), 'other email keeps its password' );

$email_account = $user->logins->id( $email, ['email'] );
$email_account->set_settings({ reset_password => { token => 'test-token', expires => time() + 600 } });
$result = $admin->passwd_reset_verify(
    login => $email, token => 'test-token', password => 'EmailLink123!',
);
is( $result->{msg}, 'Password reset successful', 'resets secondary email by link' );
is( $user->reload->{password}, $original_user_hash, 'link reset leaves users.password unchanged' );
ok( $admin->auth( login => $email, password => 'EmailLink123!' ), 'link password works' );

my $primary_account = $user->logins->id( $primary, ['login'] );
ok( !defined $primary_account->get_password, 'primary account initially inherits the user password' );
ok( $user->passwd( admin => 1, password => 'PrimaryNew123!' ), 'admin reset defaults to primary login' );
$primary_account = $user->logins->id( $primary, ['login'] );
ok( $user->verify_password('PrimaryNew123!', $primary_account->get_password, $primary), 'writes the primary account password even when it was absent' );
ok( $user->verify_password('PrimaryNew123!', $user->reload->{password}, $primary), 'updates the user password as well' );
ok( $admin->auth( login => $primary, password => 'PrimaryNew123!' ), 'primary login accepts the new password' );
ok( $admin->auth( login => $email, password => 'EmailLink123!' ), 'primary reset leaves the secondary email password unchanged' );
my $inherited_account = $user->logins->id( $inherited, ['email'] );
ok( $user->verify_password('PrimaryOld123!', $inherited_account->get_password, $inherited), 'preserves inherited password as an account hash' );
ok( !$user->verify_password('PrimaryNew123!', $inherited_account->get_password, $inherited), 'primary new password does not apply to the other email' );
ok( $admin->auth( login => $inherited, password => 'PrimaryOld123!' ), 'inherited account still accepts its original password' );

$email_account = $user->logins->id( $email, ['email'] );
my $updated = $email_account->api_set(
    admin => 1, login => $email, type => 'email', user_id => $user->id, password => 'EmailAdmin123!',
);
ok( $updated, 'admin account edit succeeds' );
ok( $admin->auth( login => $email, password => 'EmailAdmin123!' ), 'admin account edit changes only the email password' );
ok( $admin->auth( login => $primary, password => 'PrimaryNew123!' ), 'admin account edit leaves primary password unchanged' );

my $authenticated = $admin->auth( login => $email, password => 'EmailAdmin123!' );
my $config = get_service('config');
my $previous_user_id = $config->local('user_id');
$config->local('user_id', $user->id);
my $controller = get_service('user');
is( $controller->{login}->get_login, $email, 'API user service retains the authenticated identity' );
$config->local('user_id', $previous_user_id);
ok( $authenticated->passwd( old_password => 'EmailAdmin123!', password => 'EmailSelf123!' ), 'self-service change uses the authenticated email' );
ok( $admin->auth( login => $email, password => 'EmailSelf123!' ), 'self-service password works' );
ok( $admin->auth( login => $primary, password => 'PrimaryNew123!' ), 'self-service change leaves primary password unchanged' );

my $event;
{
    local *Core::User::Passwd::cfg = sub { {} };
    local *Core::User::make_event = sub { shift; $event = [ @_ ]; return 1 };
    $result = $admin->passwd_reset_request( login => $email );
}
is( $result->{msg}, 'Successful', 'queues legacy password reset' );
is_deeply( $event, [ 'user_password_reset', settings => { reset_login => $email } ], 'queues the selected identity' );
my $task = get_service('spool', user_id => $user->id )->new_obj({
    id => 1,
    user_id => $user->id,
    event => { name => 'USER_PASSWORD_RESET' },
    settings => { reset_login => $email },
});
my $template = get_service('template', user_id => $user->id );
my $generated = $template->parse( data => '{{ user.set_new_passwd }}', task => $task );
ok( $generated, 'legacy template generates a password' );
ok( $admin->auth( login => $email, password => $generated ), 'legacy template changes the selected email password' );
ok( $admin->auth( login => $primary, password => 'PrimaryNew123!' ), 'legacy template leaves primary password unchanged' );

$other_account = $user->logins->id( $other, ['email'] );
$other_account->set_settings({ password => { hash => sha1_hex("$other--LegacyPass123!") } });
my $before_upgrade = $user->reload->{password};
ok( $admin->auth( login => $other, password => 'LegacyPass123!' ), 'authenticates a legacy account hash' );
ok( $admin->auth( login => $other, password => 'LegacyPass123!' ), 'upgraded account hash still verifies the original password' );
is( $user->reload->{password}, $before_upgrade, 'upgrading a secondary hash leaves users.password unchanged' );

my $primary_email = "passwd_primary_email_$suffix\@example.com";
my $email_user = $admin->reg( login => $primary_email, login_type => 'email', password => 'PrimaryOld123!' );
my $primary_email_account = $email_user->logins->id( $primary_email, ['email'] );
$primary_email_account->set_password('PrimaryOld123!');
$primary_email_account->set_settings({
    email => { verified => 1 },
    reset_password_code => { code_hash => sha256_hex('654321'), expires => time() + 600, attempts => 0 },
});
$result = $admin->passwd_reset_code_verify(
    email => $primary_email, code => '654321', password => 'PrimaryCode123!',
);
is( $result->{msg}, 'Password reset successful', 'resets primary email by code' );
ok( $email_user->verify_password('PrimaryCode123!', $email_user->reload->{password}, $primary_email), 'updates users.password for primary email' );
ok( $admin->auth( login => $primary_email, password => 'PrimaryCode123!' ), 'synchronizes the existing primary email hash' );

$user->rollback;
my ($remaining) = $admin->dbh->selectrow_array(
    'SELECT COUNT(*) FROM users WHERE login IN (?, ?)', undef, $primary, $primary_email,
);
is( $remaining, 0, 'test users are removed by transaction rollback' );
done_testing();
