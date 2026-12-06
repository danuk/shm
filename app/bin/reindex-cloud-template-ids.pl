#!/usr/bin/env perl
use v5.14;
use strict;
use warnings;

use Encode qw(decode encode FB_CROAK LEAVE_SRC);
use Fcntl qw(:DEFAULT :flock);
use File::Path qw(make_path);
use File::Temp qw(tempfile);
use Getopt::Long qw(GetOptions);
use JSON ();

my $root = $ENV{CLOUD_TEMPLATE_ROOT} // '/app/data/cloud/templates';
my $apply = 0;
GetOptions('root=s' => \$root, 'apply' => \$apply)
    or die "Usage: $0 [--root DIR] [--apply]\n";

die "Template root must be a real directory: $root\n" if -l $root || !-d $root;
my $json = JSON->new->utf8->canonical;
my %locators;
my $lock;
if ($apply) {
    my $public_dir = "$root/public";
    die "Unsafe public directory: $public_dir\n" if -l $public_dir || (-e $public_dir && !-d $public_dir);
    make_path($public_dir, { mode => 0700 }) unless -d $public_dir;
    sysopen $lock, "$public_dir/.shared.lock", O_RDWR | O_CREAT | O_NOFOLLOW, 0600
        or die "Cannot open template index lock: $!\n";
    flock $lock, LOCK_EX or die "Cannot lock template indexes: $!\n";
}

sub read_identity {
    my ($file) = @_;
    die "Unsafe identity file: $file\n" if -l $file || !-f $file;
    open my $fh, '<:raw', $file or die "Cannot read $file: $!\n";
    my $value = eval { $json->decode(do { local $/; <$fh> }) };
    my $error = $@;
    close $fh or die "Cannot close $file: $!\n";
    die "Invalid identity JSON in $file: $error" if $error || ref $value ne 'HASH';
    return $value;
}

sub walk_owner {
    my ($owner_id, $dir, $relative) = @_;
    opendir my $dh, $dir or die "Cannot open directory $dir: $!\n";
    my @entries = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
    closedir $dh or die "Cannot close directory $dir: $!\n";

    my $identity_file = "$dir/template.json";
    if (-e $identity_file || -l $identity_file) {
        my $identity = read_identity($identity_file);
        my $id = $identity->{template_id};
        die "Invalid template ID in $identity_file\n"
            unless defined $id && !ref $id
                && $id =~ /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/;
        die "Template owner mismatch in $identity_file\n"
            unless defined $identity->{owner_id} && !ref $identity->{owner_id}
                && $identity->{owner_id} eq $owner_id;
        die "Duplicate template ID $id found at $relative\n" if exists $locators{$id};
        die "Invalid template path $relative\n"
            unless $relative =~ m{\A[\p{L}\p{M}\p{N}_-]+(?:/[\p{L}\p{M}\p{N}_-]+)*\z};
        $locators{$id} = { template_id => $id, owner_id => $owner_id, path => $relative };
        return;
    }

    for my $entry (@entries) {
        my $child = "$dir/$entry";
        my @stat = lstat($child);
        die "Cannot access $child: $!\n" unless @stat;
        die "Symlinks are not allowed: $child\n" if -l _;
        next unless -d _;
        my $name = decode('UTF-8', $entry, FB_CROAK | LEAVE_SRC);
        my $child_relative = length $relative ? "$relative/$name" : $name;
        walk_owner($owner_id, $child, $child_relative);
    }
}

opendir my $root_dh, $root or die "Cannot open template root: $!\n";
my @owners = grep { /\A[1-9][0-9]*\z/ } readdir $root_dh;
closedir $root_dh or die "Cannot close template root: $!\n";
for my $owner_id (@owners) {
    my $owner_dir = "$root/$owner_id";
    die "Symlinks are not allowed: $owner_dir\n" if -l $owner_dir;
    next unless -d $owner_dir;
    walk_owner($owner_id, $owner_dir, '');
}

my $index_dir = "$root/by-id";
die "Unsafe ID index: $index_dir\n" if -l $index_dir || (-e $index_dir && !-d $index_dir);
if ($apply) {
    make_path($index_dir, { mode => 0700 }) unless -d $index_dir;
    for my $id (sort keys %locators) {
        my $target = "$index_dir/$id.json";
        die "Unsafe locator target: $target\n" if -l $target;
        my ($fh, $tmp) = tempfile('.locator-XXXXXXXX', DIR => $index_dir, UNLINK => 0);
        binmode $fh, ':raw';
        my $ok = eval {
            print {$fh} $json->encode($locators{$id}) or die "Cannot write locator: $!\n";
            close $fh or die "Cannot close locator: $!\n";
            rename $tmp, "$index_dir/$id.json" or die "Cannot replace locator: $!\n";
            1;
        };
        my $error = $@;
        unless ($ok) {
            close $fh;
            unlink $tmp;
            die $error;
        }
    }

    if (-d $index_dir) {
        opendir my $index_dh, $index_dir or die "Cannot open ID index: $!\n";
        my @stale = grep { /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\.json\z/
            && !exists $locators{substr($_, 0, 36)} } readdir $index_dh;
        closedir $index_dh or die "Cannot close ID index: $!\n";
        for my $file (@stale) {
            my $path = "$index_dir/$file";
            die "Unsafe stale index: $path\n" if -l $path || !-f $path;
            unlink $path or die "Cannot remove stale index $path: $!\n";
        }
    }
    close $lock or die "Cannot close template index lock: $!\n";
}

printf "%s %d template locator(s)%s\n",
    $apply ? 'Indexed' : 'Found', scalar(keys %locators), $apply ? '' : ' (use --apply to write)';
