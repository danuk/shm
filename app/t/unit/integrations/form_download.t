use v5.14;
use strict;
use warnings;
use utf8;

use HTTP::Daemon;
use HTTP::Response;
use JSON ();
use POSIX ();
use Test::More;
use Core::Integrations;

{
    package Test::DownloadReport;
    sub status { $_[0]->{status} = $_[1] }
    sub add_error { $_[0]->{error} = $_[1] }
    sub is_success { !$_[0]->{error} }
}
{
    package Test::DownloadAgent;
    sub get { return $main::response }
}
our $response;
my $report = bless {}, 'Test::DownloadReport';
my $form = { meta => { version => '1.0.0' }, fields => [{ name => 'host', label => 'Сервер', type => 'text' }] };
my $bytes = JSON->new->utf8->encode($form);
{
    no warnings qw(redefine once);
    local *LWP::UserAgent::new = sub { bless {}, 'Test::DownloadAgent' };
    local *Core::Integrations::report = sub { $report };

    $response = HTTP::Response->new(200, 'OK', [], $bytes);
    my $downloaded = Core::Integrations::_download_form('https://example.test/form.json');
    is_deeply($downloaded, $form, 'decodes downloaded UTF-8 form');

    $response = HTTP::Response->new(200, 'OK', [], '{invalid');
    ok(!defined scalar Core::Integrations::_download_form('https://example.test/form.json'), 'rejects invalid JSON');
    is($report->{status}, 400, 'invalid form is a client error');
    %$report = ();
    $response = HTTP::Response->new(200, 'OK', [], '{"fields":[{"name":"bad key","label":"A","type":"text"}]}');
    ok(!defined scalar Core::Integrations::_download_form('https://example.test/form.json'), 'rejects malformed schema');
    %$report = ();
    $response = HTTP::Response->new(200, 'OK', [], '{"meta":{"name":[]},"fields":[]}');
    ok(!defined scalar Core::Integrations::_download_form('https://example.test/form.json'), 'rejects invalid metadata');
    %$report = ();
    $response = HTTP::Response->new(200, 'OK', ['Client-Aborted' => 'max_size'], $bytes);
    ok(!defined scalar Core::Integrations::_download_form('https://example.test/form.json'), 'rejects truncated response');
    is($report->{status}, 502, 'download failure is explicit');
    %$report = ();
    ok(!defined scalar Core::Integrations::_download_form('file:///etc/passwd'), 'rejects non-HTTP URLs');
    ok(!Core::Integrations::_valid_url('https://user:pass@example.test/form.json'), 'rejects credentials in URL');
}

{
    no warnings qw(redefine once);
    local *Core::Integrations::report = sub { $report };
    my $server = HTTP::Daemon->new(LocalAddr => '127.0.0.1', LocalPort => 0, ReuseAddr => 1)
        or die "Cannot start local HTTP server: $!";
    my $pid = fork();
    die "Cannot fork: $!" unless defined $pid;
    if (!$pid) {
        my $connection = $server->accept or POSIX::_exit(1);
        $connection->get_request or POSIX::_exit(1);
        $connection->send_response(HTTP::Response->new(200, 'OK', ['Content-Type' => 'application/json'], $bytes));
        $connection->close;
        POSIX::_exit(0);
    }
    my $downloaded = Core::Integrations::_download_form($server->url);
    waitpid($pid, 0);
    is($?, 0, 'local HTTP server completed');
    is_deeply($downloaded, $form, 'downloads a form through HTTP');
}

done_testing;
