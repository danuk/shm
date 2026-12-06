use v5.14;
use strict;
use warnings;
use utf8;

use Encode qw(encode_utf8);
use Digest::SHA ();
use Test::More;
use Core::Misc;
use Core::Template;

my $misc = Core::Misc->new;
my $text = "Шаблон 💰";
my $bytes = encode_utf8($text);
my $binary = "\xff\x00\x80";

is($misc->sha256_hex($text), '58f49178a48666f5b6317a2c0e7e844fac5270b3319cdee61b81e1a81dc09fc0', 'hashes Unicode text as UTF-8 bytes');
is($misc->sha256($text), Digest::SHA::sha256($bytes), 'binary digest hashes Unicode text as UTF-8');
is($misc->sha256_hex($bytes), Digest::SHA::sha256_hex($bytes), 'does not encode existing UTF-8 bytes again');
is($misc->sha256_hex($binary), Digest::SHA::sha256_hex($binary), 'preserves arbitrary binary input');
is($misc->sha256_hex('abc'), Digest::SHA::sha256_hex('abc'), 'preserves ASCII hash');
is($misc->sha256_hex('path/', $text), Digest::SHA::sha256_hex('path/', $bytes), 'encodes each text argument');
is($misc->sha256_hex({ key => 'value' }), Digest::SHA::sha256_hex('key', 'value'), 'preserves template argument conversion');
ok(utf8::is_utf8($text), 'hashing does not modify the original text');

my $path = "путь/шаблон";
my $content_sha = Digest::SHA::sha256_hex($bytes);
is(
    $misc->sha256_hex("$path:$content_sha"),
    Digest::SHA::sha256_hex(encode_utf8("$path:$content_sha")),
    'hashes the full Unicode template path and content SHA',
);

my $template = bless { user_id => 1, res => {} }, 'Core::Template';
is(
    scalar $template->parse(data => '{{ misc.sha256_hex(content) }}', vars => { content => $text }),
    Digest::SHA::sha256_hex($bytes),
    'Unicode template content is hashable through misc',
);

done_testing();
