use v5.14;
use Test::More;
use FindBin;
use SHM qw(:all);
use Core::System::ServiceManager qw(get_service);
use Core::Utils qw(decode_json);

{
    package Test::CloudRouteUser;
    sub is_blocked { 0 }
    sub is_admin { 1 }
    sub id { 1 }
    sub commit { 1 }
}
{
    package Test::CloudRouteReport;
    sub is_success { 1 }
}
{
    package Test::CloudRouteService;
    sub reg { my ($self, %args) = @_; return { email_validation_required => 1, code => $args{code} } }
    sub get_user { return { login => 'user@example.com' } }
    sub auth { return { successful => 1 } }
    sub set_email { return { msg => 'Verification code sent' } }
    sub verify_email { return { msg => 'Verification code sent' } }
    sub passwd_reset_code_request { return { msg => 'Password reset code requested' } }
    sub passwd_reset_code_verify { return { msg => 'Password reset successful' } }
    sub reset_user_ip { return { successful => 1 } }
    sub logout { return { successful => 1 } }
    sub paysystems { return [{ name => 'test' }] }
    sub found_rows { 1 }
    sub remove_protected_fields { }
}

sub request {
    my ($method, $path, $args) = @_;
    pipe my $reader, my $writer or die "pipe: $!";
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) {
        close $reader;
        open STDOUT, '>&', $writer or die "redirect stdout: $!";
        close $writer;
        local $ENV{REQUEST_METHOD} = $method;
        local $ENV{PATH_INFO} = $path;
        no warnings 'redefine';
        local *SHM::new = sub { bless {}, 'Test::CloudRouteUser' };
        local *Core::Utils::parse_args = sub { return %$args };
        local *Core::System::ServiceManager::get_service = sub {
            return bless {}, 'Test::CloudRouteService' if $_[0] eq 'Cloud';
            return bless {}, 'Test::CloudRouteReport' if $_[0] eq 'report';
            return undef;
        };
        do "$FindBin::Bin/../../../public_html/shm/v1.cgi";
        die $@ if $@;
        exit 0;
    }
    close $writer;
    my $output = do { local $/; <$reader> };
    close $reader;
    waitpid $pid, 0;
    is( $? >> 8, 0, "$method $path completes" );
    $output =~ s/^.*?\r?\n\r?\n//s;
    return decode_json($output);
}

is_deeply(
    request('PUT', '/admin/cloud/user', { login => 'user@example.com', password => 'password', code => '123456' }),
    { email_validation_required => 1, code => '123456' },
    'registration forwards code and returns an unwrapped JSON object',
);
is_deeply(
    request('GET', '/admin/cloud/user', {}),
    { login => 'user@example.com' },
    'Cloud user is returned as an unwrapped JSON object',
);
is_deeply(
    request('POST', '/admin/cloud/user/auth', { login => 'user', password => 'password' }),
    { successful => 1 },
    'login route returns an unwrapped JSON object',
);
is_deeply(
    request('PUT', '/admin/cloud/user/email', { email => 'user@example.com' }),
    { msg => 'Verification code sent' },
    'email binding route returns an unwrapped JSON object',
);
is_deeply(
    request('POST', '/admin/cloud/user/email', { email => 'user@example.com' }),
    { msg => 'Verification code sent' },
    'email verification route returns an unwrapped JSON object',
);
is_deeply(
    request('POST', '/admin/cloud/user/passwd/reset/code', { email => 'user@example.com' }),
    { msg => 'Password reset code requested' },
    'password recovery request returns an unwrapped JSON object',
);
is_deeply(
    request('POST', '/admin/cloud/user/passwd/reset/code/verify', { email => 'user@example.com', code => '123456', password => 'password' }),
    { msg => 'Password reset successful' },
    'password recovery route returns an unwrapped JSON object',
);
is_deeply(
    request('PUT', '/admin/cloud/user/auth', { login => 'user', password => 'password' }),
    { successful => 1 },
    'IP reset is routed without saved Cloud authentication',
);
is_deeply(
    request('DELETE', '/admin/cloud/user/auth', {}),
    { successful => 1 },
    'logout returns valid JSON',
);
is_deeply(
    request('GET', '/admin/cloud/paysystems', {}),
    [{ name => 'test' }],
    'payment systems are returned as a JSON array',
);

done_testing();
