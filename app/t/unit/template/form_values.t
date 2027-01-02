use v5.14;
use strict;
use warnings;

use Test::More;
use Core::Template;

{
    package Test::FormConfig;
    sub data_by_name { return { cli => { url => 'https://example.test' } } }
}
{
    package Test::FormReport;
    sub is_success { !$_[0]->{error} }
}

my $template = bless { res => {} }, 'Core::Template';
my %forwarded;
{
    no warnings qw(redefine once);
    local *Core::Template::id = sub { $template };
    local *Core::Template::get = sub {
        return { meta => { form => { fields => [
            { name => 'url', template => 1 },
            { name => 'literal' },
            { name => 'plain', template => 1 },
            { name => 'combined', template => 1 },
        ] } } };
    };
    local *Core::Template::srv = sub {
        my ( $self, $name ) = @_;
        die "Unexpected service: $name" unless $name eq 'config';
        return bless {}, 'Test::FormConfig';
    };
    local *Core::Template::report = sub { bless {}, 'Test::FormReport' };
    local *Core::Template::parse_for_api = sub {
        shift;
        %forwarded = @_;
        return 'executed';
    };
    my $vars = {
        url => '{{ config.cli.url | upper }}',
        literal => '{{ config.cli.url }}',
        plain => 'unchanged',
        combined => '{{ plain }} / {{ config.cli.url }}',
    };
    is($template->execute_form_for_api(id => 'test', vars => $vars), 'executed', 'executes template');
    is_deeply($forwarded{vars}, {
        url => 'HTTPS://EXAMPLE.TEST',
        literal => '{{ config.cli.url }}',
        plain => 'unchanged',
        combined => 'unchanged / https://example.test',
    }, 'evaluates only explicitly enabled form values with the full template engine');
    is($vars->{url}, '{{ config.cli.url | upper }}', 'does not mutate the supplied values');
}

{
    no warnings qw(redefine once);
    my $report = bless { error => 1 }, 'Test::FormReport';
    my $executed = 0;
    local *Core::Template::id = sub { $template };
    local *Core::Template::get = sub {
        return { meta => { form => { fields => [{ name => 'bad', template => 1 }] } } };
    };
    local *Core::Template::parse = sub { 'render error' };
    local *Core::Template::report = sub { $report };
    local *Core::Template::parse_for_api = sub { $executed++; return 'executed' };
    ok(!defined $template->execute_form_for_api(id => 'test', vars => { bad => '{{ invalid }}' }),
        'form value rendering failure stops execution');
    is($executed, 0, 'does not execute the main template after a rendering failure');
}

done_testing;
