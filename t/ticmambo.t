#!/usr/bin/perl
#
# Tests for ticmambo.pl. Run with: prove t   (or perl t/ticmambo.t)
#
# Every test runs ticmambo.pl as a separate process on a fresh set of
# temporary directories.

use strict;
use warnings;
use utf8;

use Test::More;
use File::Temp qw(tempdir);
use File::Spec::Functions qw(catfile);
use Encode qw(encode decode);
use Encode::Locale;
use Compress::Zlib qw(crc32);
use FindBin;
use Scalar::Util ();
use File::Spec;
use DBI;
use IPC::Open3 qw(open3);
require Win32 if $^O eq 'MSWin32';

binmode Test::More->builder->$_, ':encoding(console_out)' for qw(output failure_output todo_output);

my $SCRIPT = catfile($FindBin::Bin, '..', 'ticmambo.pl');
my $IS_WIN = $^O eq 'MSWin32';
my $DAY    = 86400;

my ($root, $in, $dest, $corrupt, $log, $stderr, $db);

# Text file name to file system bytes.
sub fsn { encode(locale_fs => $_[0]) }

sub setup {
    $root    = tempdir(CLEANUP => 1);
    $in      = catfile($root, 'in');
    $dest    = catfile($root, 'dest');
    $corrupt = catfile($root, 'corrupt');
    $log     = catfile($root, 'ticmambo.log');
    $stderr  = catfile($root, 'stderr.txt');
    $db      = catfile($root, 'ticmambo.db');
    mkdir $_ or die "mkdir $_: $!" for $in, $dest, $corrupt;
}

# Runs ticmambo with the base config plus overrides, returns the exit code,
# or undef if it was killed by a signal.
# _preload is Perl code to run before the script, for simulations.
# _timeout is in seconds; on timeout ticmambo is killed and undef returned.
# With _background, returns the pid at once; see exit_code.
# The database is the default one, ticmambo.db next to the config ($db).
sub run_ticmambo {
    my (%opt) = @_;
    my $preload = delete $opt{_preload};
    my $timeout = delete $opt{_timeout};
    my $background = delete $opt{_background};
    my %cfg = (
        InboundPath    => $in,
        DestPath       => $dest,
        CorruptTicPath => $corrupt,
        LogFile        => $log,
        LogLevel       => 'debug',
        %opt,
    );
    my $cfg_file = catfile($root, 'ticmambo.cfg');
    open my $fh, '>:raw', $cfg_file or die $!;
    print $fh "; test config\r\n";
    for my $k (sort keys %cfg) {
        print $fh "$k $cfg{$k}\r\n" if defined $cfg{$k};
    }
    close $fh;
    my @cmd = ($^X, $SCRIPT, $cfg_file);
    if (defined $preload) {
        my $pre = put($root, 'preload.pl', "$preload;\n" . '$0 = shift; do $0; die $@ if $@; die "$0: $!" if $!;' . "\n");
        splice @cmd, 1, 0, $pre;
    }
    my $pid = spawn(@cmd);
    return $pid if $background;
    my $done = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm($timeout // 0);
        waitpid $pid, 0;
        alarm 0;
        1;
    };
    return exit_code($?) if $done;
    kill 'KILL', $pid;
    waitpid $pid, 0;
    return undef;
}

# The exit code from a wait status, or undef if the process was killed.
sub exit_code {
    my ($status) = @_;
    return $status & 127 ? undef : $status >> 8;
}

# Starts a command and returns its pid. Its output is appended to $stderr:
# it is shown only if a check fails. Not fork: on Windows that is a thread,
# and redirecting its STDERR redirects the test's own. open3 closes the
# handles given to it.
sub spawn {
    open my $null, '<', File::Spec->devnull or die "devnull: $!";
    open my $err, '>>', $stderr or die "$stderr: $!";
    return open3('<&' . fileno($null), '>&' . fileno($err), undef, @_);
}

# Runs a command like system, see spawn.
sub run_quiet {
    waitpid spawn(@_), 0;
    return $?;
}

# Writes raw content to a file (name is text). With $age, the file must be
# a tic in InboundPath, and it is made to have been waiting for so many
# days (see waited).
sub put {
    my ($dir, $name, $content, $age) = @_;
    my $path = catfile($dir, fsn($name));
    open my $fh, '>:raw', $path or die "$path: $!";
    print $fh $content;
    close $fh;
    waited($name, $age) if $age;
    return $path;
}

sub set_mtime {
    my ($path, $days) = @_;
    my $t = time - $days * $DAY;
    utime $t, $t, $path or die "utime $path: $!";
    return $path;
}

sub db_connect {
    my ($file) = @_;
    return DBI->connect('dbi:SQLite:dbname=' . ($file // $db), '', '', { RaiseError => 1, PrintError => 0 });
}

# The table as ticmambo.pl creates it; the test 'database schema' checks
# that they are the same.
my $SCHEMA = 'CREATE TABLE waiting (tic TEXT NOT NULL, reason TEXT NOT NULL,'
    . ' since INTEGER NOT NULL, PRIMARY KEY (tic, reason))';

sub db_schema {
    my $dbh = db_connect(@_);
    my ($sql) = $dbh->selectrow_array("SELECT sql FROM sqlite_master WHERE name = 'waiting'");
    $dbh->disconnect;
    return $sql;
}

# Records in the database that the tic (name is text) has been waiting for
# its file and while hidden for $days days.
sub waited {
    my ($name, $days) = @_;
    my $dbh = db_connect();
    # As ticmambo.pl creates it.
    $dbh->do('PRAGMA auto_vacuum = FULL');
    $dbh->do($SCHEMA =~ s/^CREATE TABLE /CREATE TABLE IF NOT EXISTS /r);
    $dbh->do('INSERT OR REPLACE INTO waiting VALUES (?, ?, ?)', undef, fsn($name), $_, time - $days * $DAY - 60)
        for qw(file hidden);
    $dbh->disconnect;
}

# Returns the names (as bytes) of the tics in the database, sorted.
sub db_tics {
    return [] unless -e $db;
    my $dbh = db_connect();
    my $tics = $dbh->selectcol_arrayref('SELECT DISTINCT tic FROM waiting ORDER BY tic');
    $dbh->disconnect;
    return $tics;
}

# Builds a tic from lines; lines are byte strings.
sub tic_text { join("\r\n", @_) . "\r\n" }

sub crc { sprintf '%08X', crc32($_[0]) }

# A typical tic for $name with $content; extra lines are appended.
sub std_tic {
    my ($name, $content, @extra) = @_;
    return tic_text(
        'Area TESTAREA', 'Origin 2:5020/1', 'From 2:5020/1',
        "File $name", 'Size ' . length($content), 'Crc ' . crc($content),
        'Path 2:5020/1 1415567298', 'Seenby 2:5020/1', @extra);
}

sub has { -e catfile($_[0], fsn($_[1])) }

# Returns the names in a directory as text, sorted.
sub dir_names {
    my ($dir) = @_;
    opendir my $dh, $dir or die "$dir: $!";
    return [sort map { decode(locale_fs => $_) } grep { !/^\.\.?\z/ } readdir $dh];
}

sub slurp {
    my ($path) = @_;
    open my $fh, '<:raw', $path or return undef;
    local $/;
    my $d = <$fh>;
    return $d;
}

# Reads a text file with either line ends, on any platform.
sub slurp_text {
    my ($path, $enc) = @_;
    open my $fh, "<:raw:crlf:encoding($enc)", $path or return '';
    local $/;
    return scalar <$fh>;
}

sub log_text { slurp_text($log, 'UTF-8') }

sub stderr_text { slurp_text($stderr, 'locale') }

# A failed check is followed at once by the log and stderr of the run it
# checked.
BEGIN {
    no strict 'refs';
    no warnings 'redefine';
    for my $name (qw(ok is isnt like unlike is_deeply)) {
        my $orig = \&{"Test::More::$name"};
        my $wrap = sub {
            local $Test::Builder::Level = $Test::Builder::Level + 1;
            my $ok = $orig->(@_);
            unless ($ok) {
                my ($text, $err) = (log_text(), stderr_text());
                diag("ticmambo log:\n$text") if length $text;
                diag("ticmambo stderr:\n$err") if length $err;
            }
            return $ok;
        };
        Scalar::Util::set_prototype(\&$wrap, prototype $orig);
        *{"main::$name"} = $wrap;
    }
}

# ---------------------------------------------------------------------------

subtest 'good pair is moved, other files are left alone' => sub {
    setup();
    put($in, 'file.zip', 'hello world');
    put($in, 'a.tic', std_tic('file.zip', 'hello world'));
    put($in, 'other.zip', 'x');
    put($in, '00000001.pkt', 'x');
    is(run_ticmambo(), 0, 'exit code');
    ok(has($dest, 'file.zip'), 'file moved');
    ok(has($dest, 'a.tic'), 'tic moved');
    ok(!has($in, 'file.zip') && !has($in, 'a.tic'), 'nothing left in inbound');
    ok(has($in, 'other.zip') && has($in, '00000001.pkt'), 'unrelated files untouched');
    is(slurp(catfile($dest, 'file.zip')), 'hello world', 'content intact');
    like(log_text(), qr/\[info\] a\.tic: file\.zip is good, moving to \Q$dest\E$/m, 'logged with DestPath');
};

subtest 'tic extension is case insensitive' => sub {
    setup();
    put($in, 'file.zip', 'data');
    put($in, 'A.TIC', std_tic('file.zip', 'data'));
    put($in, 'b.Tic', std_tic('file2.zip', 'data2'));
    put($in, 'file2.zip', 'data2');
    run_ticmambo();
    ok(has($dest, 'A.TIC') && has($dest, 'b.Tic'), 'both tics processed');
};

subtest 'Crc/Size variations that match' => sub {
    setup();
    my $c = 'content';
    put($in, 'lc.zip', $c);
    put($in, 'lc.tic', tic_text('File lc.zip', 'Crc ' . lc crc($c)));
    put($in, 'nosize.zip', $c);
    put($in, 'nosize.tic', tic_text('File nosize.zip', 'Crc ' . crc($c)));
    put($in, 'zeros.zip', $c);
    put($in, 'zeros.tic', tic_text('File zeros.zip', 'Size 000' . length($c), 'Crc ' . crc($c)));
    put($in, 'empty.zip', '');
    put($in, 'empty.tic', tic_text('File empty.zip', 'Size 0', 'Crc 00000000'));
    # 'x31' has CRC 001685F0.
    put($in, 'short.zip', 'x31');
    put($in, 'short.tic', tic_text('File short.zip', 'Crc 1685f0'));
    put($in, 'zero.zip', '');
    put($in, 'zero.tic', tic_text('File zero.zip', 'Crc 0'));
    run_ticmambo();
    ok(has($dest, "$_.zip") && has($dest, "$_.tic"), "$_ moved") for qw(lc nosize zeros empty short zero);
};

subtest 'CRC-32 check value' => sub {
    # Known value, independent of the crc32 implementation used by the tests.
    setup();
    put($in, 'check.txt', '123456789');
    put($in, 'check.tic', tic_text('File check.txt', 'Size 9', 'Crc CBF43926'));
    run_ticmambo();
    ok(has($dest, 'check.txt'), '"123456789" has CRC CBF43926');
};

subtest 'large file CRC is computed over all chunks' => sub {
    setup();
    my $c = join '', map { chr($_ % 251) } 1 .. 300_000;
    put($in, 'big.bin', $c);
    put($in, 'big.tic', std_tic('big.bin', $c));
    run_ticmambo();
    ok(has($dest, 'big.bin'), 'moved');
};

for my $case (
    ['size mismatch',  sub { std_tic('f.zip', 'other length!') }],
    ['crc mismatch',   sub { tic_text('File f.zip', 'Size 4', 'Crc ' . crc('ABCD')) }],
    ['short Crc',      sub { tic_text('File f.zip', 'Crc ' . substr(crc('abcd'), 1)) }],
    ['huge Size',      sub { tic_text('File f.zip', 'Size 99999999999999999999999', 'Crc ' . crc('abcd')) }],
    )
{
    my ($label, $tic) = @$case;
    subtest "non-matching file: $label" => sub {
        setup();
        put($in, 'f.zip', 'abcd');
        put($in, 'f.tic', $tic->(), 1);
        run_ticmambo(WaitForFileDays => 3);
        ok(has($in, 'f.zip') && has($in, 'f.tic'), 'young tic waits');

        waited('f.tic', 4);
        run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => 'No');
        ok(has($dest, 'f.tic') && !has($in, 'f.tic'), 'old tic moved');
        ok(has($in, 'f.zip') && !has($dest, 'f.zip'), 'file left in place');

        setup();
        put($in, 'f.zip', 'abcd');
        put($in, 'f.tic', $tic->(), 4);
        run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => 'Yes');
        ok(!has($in, 'f.tic') && !has($dest, 'f.tic'), 'old tic deleted');
        ok(has($in, 'f.zip') && !has($dest, 'f.zip'), 'file left in place');
    };
}

subtest 'copies renamed by the mailer' => sub {
    my $c = 'right content';
    for my $t (map({ ['file.zip', $_] } 'file.zip.1', 'file.zip.12', 'file.zip.anything', 'file.zi0',
                       'file.zia', 'file.z0a', 'file.00z', 'fil0.zip', 'fi0a.zip'),
               map({ ['readme', $_] } 'readme.1', 'readm0', 'read0a'),
               map({ ['film.mov', $_] } 'fil0.mov', 'fi0f.mov', 'film.mo0', 'film.mov.1')) {
        my ($name, $copy) = @$t;
        setup();
        put($in, $name, 'stale leftover');
        put($in, $copy, $c);
        put($in, 'f.tic', std_tic($name, $c));
        run_ticmambo();
        is(slurp(catfile($dest, $name)), $c, "$copy moved as $name");
        ok(!has($in, $copy), "$copy gone from inbound");
        is(slurp(catfile($in, $name)), 'stale leftover', "stale $name left alone ($copy)");
    }

    # The file itself is checked before its copies, whatever the order in
    # the directory; several copies make an accidental pass unlikely.
    for my $ic (qw(No Yes)) {
        setup();
        my @copies = ('file.zip.0', 'file.zip.1', 'file.zip.9', 'file.zi0', 'file.zia', 'file.z0a');
        put($in, $_, $c) for @copies;
        put($in, $ic eq 'No' ? 'file.zip' : 'FILE.ZIP', $c);
        put($in, 'f.tic', std_tic('file.zip', $c));
        run_ticmambo(IgnoreCase => $ic);
        ok(!has($in, 'file.zip') && !has($in, 'FILE.ZIP'), "IgnoreCase $ic: the file itself moved, not a copy");
        is(scalar(grep { has($in, $_) } @copies), scalar @copies, "IgnoreCase $ic: all copies left alone");
    }

    setup();
    put($in, 'file.zip.1', 'wrong 1');
    put($in, 'file.zip.2', $c);
    put($in, 'file.zip.3', 'wrong 3');
    put($in, 'f.tic', std_tic('file.zip', $c));
    run_ticmambo();
    is(slurp(catfile($dest, 'file.zip')), $c, 'only copies, the matching one moved');
    ok(has($in, 'file.zip.1') && has($in, 'file.zip.3'), 'other copies untouched');

    setup();
    put($in, 'file.zip', 'wrong');
    put($in, "file.zip.$_", "wrong $_") for 1 .. 5;
    put($in, 'f.tic', std_tic('file.zip', $c));
    run_ticmambo(WaitForFileDays => 3);
    ok(has($in, 'f.tic'), 'no matching file: tic waits');
    like(log_text(), qr/f\.tic: file\.zip has size 5, tic says 13, waiting/, 'no matching file: reason logged');
    unlike(log_text(), qr/file\.zip\.\d/, 'no matching file: copies not mentioned');

    setup();
    put($in, "file.zip.$_", "wrong $_") for 1 .. 5;
    put($in, 'f.tic', std_tic('file.zip', $c));
    run_ticmambo(WaitForFileDays => 3);
    like(log_text(), qr/f\.tic: file\.zip not found, waiting/, 'only non-matching copies: not found');
    unlike(log_text(), qr/file\.zip\.\d/, 'only non-matching copies: copies not mentioned');

    setup();
    put($in, 'long name.zip', 'wrong');
    put($in, 'f.tic', tic_text('File LONGNA~1.ZIP', 'Lfile long name.zip', 'Crc ' . crc($c)));
    run_ticmambo(WaitForFileDays => 3);
    like(log_text(), qr/f\.tic: long name\.zip has CRC [0-9A-F]{8}, tic says [0-9A-F]{8}; LONGNA~1\.ZIP not found, waiting/,
        'both names reported');

    # With IgnoreCase No, File that differs from Fullname only in case is a
    # different name, and so are its copies; with IgnoreCase Yes File is
    # not looked for again, and its copies are copies of Fullname.
    setup();
    put($in, 'FILE.ZIP', $c);
    put($in, 'f.tic', tic_text('File FILE.ZIP', 'Fullname file.zip', 'Crc ' . crc($c)));
    run_ticmambo(IgnoreCase => 'No');
    ok(has($dest, 'FILE.ZIP') && has($dest, 'f.tic'), 'IgnoreCase No: File same as Fullname but for case found');

    setup();
    put($in, 'FILE.ZIP', 'wrong');
    put($in, 'FILE.ZIP.1', $c);
    put($in, 'f.tic', tic_text('File FILE.ZIP', 'Fullname file.zip', 'Crc ' . crc($c)));
    run_ticmambo(IgnoreCase => 'No');
    is(slurp(catfile($dest, 'FILE.ZIP')), $c, 'IgnoreCase No: copy of File same as Fullname but for case moved');

    setup();
    put($in, 'FILE.ZIP', 'wrong');
    put($in, 'FILE.ZIP.1', $c);
    put($in, 'f.tic', tic_text('File FILE.ZIP', 'Fullname file.zip', 'Crc ' . crc($c)));
    run_ticmambo(IgnoreCase => 'Yes');
    is(slurp(catfile($dest, 'file.zip')), $c, 'IgnoreCase Yes: copy of Fullname moved');

    setup();
    put($in, 'FILE.ZIP', 'wrong');
    put($in, 'f.tic', tic_text('File FILE.ZIP', 'Fullname file.zip', 'Crc ' . crc($c)));
    run_ticmambo(IgnoreCase => 'Yes', WaitForFileDays => 3);
    like(log_text(), qr/f\.tic: FILE\.ZIP has CRC [0-9A-F]{8}, tic says [0-9A-F]{8}, waiting/,
        'IgnoreCase Yes: File same as Fullname but for case not looked for again');

    setup();
    put($in, 'README.1', $c);
    put($in, 'Long Name.tar.gz.1', $c);
    put($in, 'a.tic', std_tic('README', $c));
    put($in, 'b.tic', tic_text('File LONGNA~1.GZ', 'Lfile Long Name.tar.gz', 'Crc ' . crc($c)));
    run_ticmambo();
    ok(has($dest, 'README'), 'name without extension');
    ok(has($dest, 'Long Name.tar.gz'), 'Lfile copy');

    setup();
    # Windows drops the trailing dot of 'file.zip.' and would create file.zip.
    put($in, $_, $c) for 'file.zip1', 'xfile.zip.1', 'file.zi', 'file.zipx', 'file.zi_', 'file.zi0.1',
        'fil_.zip', 'fil0.zi0', 'fil0.zip.1', 'file0.zip', 'fil.zip',
        $IS_WIN ? () : 'file.zip.';
    put($in, 'f.tic', std_tic('file.zip', $c));
    run_ticmambo(WaitForFileDays => 3);
    ok(has($in, 'f.tic'), 'similar names that are not copies are ignored');
    ok(!has($dest, 'file.zip'), 'nothing moved');

    setup();
    put($in, $_, $c) for 'readme1', 'xreadme', 'readm', 'readm_', 'readm0.1';
    put($in, 'f.tic', std_tic('readme', $c));
    run_ticmambo(WaitForFileDays => 3);
    ok(has($in, 'f.tic') && !has($dest, 'readme'), 'name without a dot: similar names that are not copies are ignored');

    setup();
    put($in, 'FILE.ZIP.1', $c);
    put($in, 'f.tic', std_tic('file.zip', $c));
    run_ticmambo(IgnoreCase => 'No', WaitForFileDays => 3);
    ok(has($in, 'FILE.ZIP.1') && has($in, 'f.tic'), 'No: copy in other case ignored');
    run_ticmambo(IgnoreCase => 'Yes');
    ok(has($dest, 'file.zip'), 'Yes: copy in other case moved under tic name');

    setup();
    put($in, 'file.zip.1', $c);
    put($in, 'f.tic', std_tic('file.zip', $c));
    put($dest, 'file.zip', 'previous');
    run_ticmambo();
    ok(has($in, 'file.zip.1') && has($in, 'f.tic'), 'name taken in DestPath: skipped');
    is(slurp(catfile($dest, 'file.zip')), 'previous', 'DestPath file intact');
};

subtest 'copies of Lfile are looked for before File' => sub {
    # A File that looks like a copy of Lfile is File itself.
    setup();
    put($in, 'file.zi0', 'x');
    put($in, 'f.tic', tic_text('File file.zi0', 'Lfile file.zip', 'Crc ' . crc('x')));
    run_ticmambo();
    ok(has($dest, 'file.zi0') && !has($dest, 'file.zip'), 'File found by its own name');

    setup();
    put($in, 'LONGNA~1.ZIP', 'x');
    put($in, 'long name.zip.1', 'x');
    put($in, 'f.tic', tic_text('File LONGNA~1.ZIP', 'Lfile long name.zip', 'Crc ' . crc('x')));
    run_ticmambo();
    ok(has($dest, 'long name.zip') && has($in, 'LONGNA~1.ZIP'), 'copy of Lfile moved');
};

subtest 'several tics for one file: the matching one wins' => sub {
    for my $order (['a.tic', 'b.tic'], ['b.tic', 'a.tic']) {
        my ($bad, $good) = @$order;
        setup();
        put($in, 'f.zip', 'real content');
        put($in, $bad,  tic_text('File f.zip', 'Size 12', 'Crc 12345678'), 1);
        put($in, $good, std_tic('f.zip', 'real content'), 1);
        run_ticmambo(WaitForFileDays => 7);
        ok(has($dest, 'f.zip') && has($dest, $good), "good tic $good moved with file");
        ok(has($in, $bad) && !has($dest, $bad), "bad tic $bad stays waiting");
    }
};

subtest 'orphan tics' => sub {
    setup();
    put($in, 'young.tic', std_tic('none.zip', 'x'), 1);
    put($in, 'old.tic', std_tic('none.zip', 'x'), 4);
    run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => 'No');
    ok(has($in, 'young.tic'), 'young orphan waits');
    ok(has($dest, 'old.tic'), 'old orphan moved to dest');

    setup();
    put($in, 'old.tic', std_tic('none.zip', 'x'), 4);
    run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => 'Yes');
    ok(!has($in, 'old.tic') && !has($dest, 'old.tic'), 'old orphan deleted');

    setup();
    put($in, 'now.tic', std_tic('none.zip', 'x'));
    run_ticmambo(WaitForFileDays => 0);
    ok(has($dest, 'now.tic'), 'WaitForFileDays 0 handles orphans immediately');
};

subtest 'tics without file names are corrupt' => sub {
    setup();
    put($in, 'nofile.tic', tic_text('Area X', 'Crc 12345678'));
    put($in, 'empty.tic', '');
    put($in, 'blank.tic', "\r\n\r\n   \t\r\n");
    put($in, 'emptyval.tic', tic_text('File', 'Lfile   ', 'Crc'));
    run_ticmambo(WaitForFileDays => 3);
    ok(has($corrupt, $_), "$_ in CorruptTicPath") for qw(nofile.tic empty.tic blank.tic emptyval.tic);
};

subtest 'tics without a valid Crc are corrupt' => sub {
    setup();
    put($in, 'f.zip', 'abcd');
    put($in, 'none.tic', tic_text('File f.zip', 'Size 4'));
    put($in, 'empty.tic', tic_text('File f.zip', 'Crc'));
    put($in, 'long.tic', tic_text('File f.zip', 'Crc 0' . crc('abcd')));
    put($in, 'nonhex.tic', tic_text('File f.zip', 'Crc XYZXYZXY'));
    put($in, 'junk.tic', tic_text('File f.zip', 'Crc ' . crc('abcd') . ' junk'));
    put($in, 'prefix.tic', tic_text('File f.zip', 'Crc 0x' . crc('abcd')));
    run_ticmambo(WaitForFileDays => 3);
    ok(has($corrupt, $_), "$_ in CorruptTicPath") for qw(none.tic empty.tic long.tic nonhex.tic junk.tic prefix.tic);
    ok(has($in, 'f.zip'), 'file left in place');
};

SKIP: {
    skip 'no /dev/urandom', 1 unless -r '/dev/urandom';
    subtest 'random binary garbage without NUL bytes' => sub {
        setup();
        open my $r, '<:raw', '/dev/urandom' or die $!;
        for my $i (1 .. 20) {
            read $r, my $junk, 4000;
            $junk =~ tr/\0//d;
            put($in, "junk$i.tic", $junk);
        }
        close $r;
        is(run_ticmambo(MaxTicSize => 65536), 0, 'exit code');
        my @left = grep { has($in, "junk$_.tic") || has($corrupt, "junk$_.tic") } 1 .. 20;
        is(scalar @left, 20, 'every junk tic is either waiting or in CorruptTicPath');
    };
}

subtest 'Lfile, Fullname and File' => sub {
    setup();
    put($in, 'Long File Name.zip', 'long');
    # Not LONGFI~1.ZIP: on Windows that may be the short name of the file above.
    put($in, 'LFN.ZIP', 'short');
    put($in, '1.tic', tic_text('File LFN.ZIP', 'Lfile Long File Name.zip', 'Crc ' . crc('long')));
    run_ticmambo();
    ok(has($dest, 'Long File Name.zip'), 'Lfile preferred');
    ok(has($in, 'LFN.ZIP'), 'short name untouched');

    setup();
    put($in, 'SHORT.ZIP', 'short');
    put($in, '2.tic', tic_text('File SHORT.ZIP', 'Lfile Not here.zip', 'Crc ' . crc('short')));
    run_ticmambo();
    ok(has($dest, 'SHORT.ZIP'), 'falls back to File');

    setup();
    put($in, 'Full Name.zip', 'full');
    put($in, '3.tic', tic_text('Fullname Full Name.zip', 'Crc ' . crc('full')));
    run_ticmambo();
    ok(has($dest, 'Full Name.zip'), 'Fullname is an alias for Lfile');

    setup();
    put($in, 'odd.', 'dot');
    put($in, '4.tic', tic_text('Lfile odd.', 'Crc ' . crc('dot')));
    run_ticmambo();
    ok(has($dest, 'odd.'), 'trailing dot in a long name is fine') unless $IS_WIN;
    ok(!has($corrupt, '4.tic'), 'not considered corrupt');
};

# FSC-0087 allows a long name in File.
subtest 'long name in File' => sub {
    my $c = 'long';
    my $name = 'Long File Name v1.2.zip';
    for my $copy ($name, "$name.1", 'Long File Name v1.2.zi0') {
        setup();
        put($in, $copy, $c);
        put($in, 'f.tic', std_tic($name, $c));
        run_ticmambo();
        is(slurp(catfile($dest, fsn($name))), $c, "$copy moved as $name");
    }

    setup();
    put($in, $name, $c);
    put($in, 'f.tic', tic_text("File $name", 'Lfile Not here.zip', 'Crc ' . crc($c)));
    run_ticmambo();
    ok(has($dest, $name), 'Lfile not found: falls back to long File');
};

subtest 'first keyword occurrence wins' => sub {
    setup();
    put($in, 'f.zip', 'abc');
    put($in, 'f.tic', tic_text('File f.zip', 'Crc ' . crc('abc'), 'File g.zip', 'Crc 00000000'));
    run_ticmambo();
    ok(has($dest, 'f.zip'), 'first File and Crc used');
};

subtest 'line endings and keyword formatting' => sub {
    setup();
    my $c = 'payload';
    my $crc = crc($c);
    my %tics = (
        'lf.tic'    => "File lf.zip\nCrc $crc\n",
        'cr.tic'    => "File cr.zip\rCrc $crc\r",
        'mixed.tic' => "File mixed.zip\r\nSize 7\nCrc $crc\r",
        'case.tic'  => "fIlE case.zip\r\ncRc $crc",
        'space.tic' => "  \tFile\t\tspace.zip  \t\r\n   CRC   $crc   \r\n",
    );
    for my $t (keys %tics) {
        (my $f = $t) =~ s/\.tic$/.zip/;
        put($in, $f, $c);
        put($in, $t, $tics{$t});
    }
    run_ticmambo();
    for my $t (sort keys %tics) {
        (my $f = $t) =~ s/\.tic$/.zip/;
        ok(has($dest, $f) && has($dest, $t), $t);
    }
};

subtest 'IgnoreCase' => sub {
    # The same on every file system, Windows included.
    setup();
    put($in, 'file.zip', 'x');
    put($in, 'f.tic', tic_text('File FILE.ZIP', 'Crc ' . crc('x')));
    run_ticmambo(IgnoreCase => 'No', WaitForFileDays => 3);
    ok(has($in, 'f.tic') && has($in, 'file.zip'), 'No: different case is not found');
    run_ticmambo(IgnoreCase => 'Yes');
    ok(has($dest, 'file.zip'), 'Yes: found and moved under its own name');

    setup();
    put($in, 'file.zip', 'x');
    put($in, 'f.tic', tic_text('File FILE.ZIP', 'Crc ' . crc('x')));
    run_ticmambo(WaitForFileDays => 3);
    if ($IS_WIN) {
        ok(has($dest, 'file.zip'), 'default on Windows: Yes');
    }
    else {
        ok(has($in, 'file.zip') && has($in, 'f.tic'), 'default outside Windows: No');
    }
};

subtest 'non-ASCII names' => sub {
    setup();
    put($in, 'Тест.zip', 'kirill');
    put($in, 'a.tic', tic_text('File ' . encode('cp866', 'Тест.zip'), 'Crc ' . crc('kirill')));
    run_ticmambo();
    ok(has($dest, 'Тест.zip'), 'cp866 name found');

    setup();
    put($in, 'тЕСТ.ZIP', 'kirill');
    put($in, 'b.tic', tic_text('Lfile ' . encode('cp866', 'Тест.zip'), 'Crc ' . crc('kirill')));
    run_ticmambo(IgnoreCase => 'Yes');
    ok(has($dest, 'тЕСТ.ZIP'), 'case insensitive Cyrillic match');

    setup();
    put($in, 'Ёжик.rar', 'hedgehog');
    put($in, 'c.tic', tic_text('File ' . encode('cp1251', 'Ёжик.rar'), 'Crc ' . crc('hedgehog')));
    run_ticmambo(TicCharset => 'cp1251');
    ok(has($dest, 'Ёжик.rar'), 'TicCharset cp1251');

    setup();
    put($in, 'Тест.zip', 'kirill');
    put($in, 'd.tic', tic_text('File ' . encode('cp866', 'Тест.zip'), 'Crc ' . crc('kirill')));
    run_ticmambo(TicCharset => 'cp1251', WaitForFileDays => 3);
    ok(has($in, 'd.tic'), 'wrong TicCharset: file not found, tic waits');
};

my $nfd = "\x{0438}\x{0306}\x{0436}\x{0438}\x{043A}.zip";    # и + breve
my $nfc = "\x{0439}\x{0436}\x{0438}\x{043A}.zip";
SKIP: {
    # Not on Windows: the ANSI code page has no combining characters.
    skip 'decomposed names cannot be represented in the file system encoding', 1
        unless defined eval { encode(locale_fs => $nfd, Encode::FB_CROAK | Encode::LEAVE_SRC) };
    subtest 'names in another Unicode normalization form' => sub {
        # As on macOS HFS+: the name on disk is decomposed, the one in the tic
        # is not.
        for my $ic (qw(No Yes)) {
            setup();
            put($in, $nfd, 'x');
            put($in, 'f.tic', tic_text('File ' . encode('cp866', $nfc), 'Crc ' . crc('x')));
            run_ticmambo(IgnoreCase => $ic);
            ok(has($dest, $nfd) && has($dest, 'f.tic'), "IgnoreCase $ic: found");
        }

        setup();
        put($in, $nfc, 'x');
        put($in, 'f.tic', tic_text('File ' . encode('UTF-8', $nfd), 'Crc ' . crc('x')));
        run_ticmambo(TicCharset => 'UTF-8');
        ok(has($dest, $nfc), 'decomposed name in the tic: found');

        setup();
        put($in, "$nfd.1", 'x');
        put($in, 'f.tic', tic_text('File ' . encode('cp866', $nfc), 'Crc ' . crc('x')));
        run_ticmambo();
        ok(has($dest, $nfc), 'renamed copy found, moved under the name from the tic');
    };
}

SKIP: {
    skip 'the file system encoding is set by the locale on Unix only', 1 if $IS_WIN;
    subtest 'name that cannot be represented in the file system encoding' => sub {
        local $ENV{LC_ALL} = 'C';
        my $tic = tic_text('File TEST.ZIP', 'Lfile ' . encode('cp866', 'Тест.zip'), 'Crc ' . crc('x'));
        setup();
        put($in, 'f.tic', $tic);
        is(run_ticmambo(WaitForFileDays => 3), 0, 'exit code');
        ok(has($in, 'f.tic'), 'tic waits as any other');
        like(log_text(), qr/\[info\] f\.tic: .* cannot be represented in the file system encoding; TEST\.ZIP not found, waiting 3 days/,
            'reason logged');

        setup();
        put($in, 'TEST.ZIP', 'x');
        put($in, 'f.tic', $tic, 10);
        run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => 'Yes');
        ok(has($dest, 'TEST.ZIP') && has($dest, 'f.tic'), 'found by the other name');
    };
}

subtest 'TicCharset with NUL bytes' => sub {
    # NUL characters are looked for in the decoded tic, not in its bytes.
    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', encode('UTF-16LE', std_tic('f.zip', 'x')));
    run_ticmambo(TicCharset => 'UTF-16LE');
    ok(has($dest, 'f.zip') && has($dest, 'f.tic'), 'UTF-16LE tic: pair moved');

    setup();
    put($in, 'f.tic', encode('UTF-16LE', std_tic('f.zip', 'x') . "\0"));
    run_ticmambo(TicCharset => 'UTF-16LE');
    ok(has($corrupt, 'f.tic'), 'UTF-16LE tic with a NUL character: corrupt');
};

subtest 'tic not valid in TicCharset is corrupt' => sub {
    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', tic_text('File f.zip', "Desc caf\xE9", 'Crc ' . crc('x')));
    is(run_ticmambo(TicCharset => 'UTF-8'), 0, 'exit code');
    ok(has($corrupt, 'f.tic') && has($in, 'f.zip'), 'tic in CorruptTicPath, file untouched');
    like(log_text(), qr/f\.tic: corrupt \(not valid in UTF-8\), moving to \Q$corrupt\E$/m, 'logged');
};

SKIP: {
    skip 'Win32 only', 1 unless $IS_WIN;
    # Such a name is simply not found.
    subtest 'names impossible on Windows' => sub {
        setup();
        put($in, 'file.zip', 'x');
        put($in, 'f.tic', tic_text('Lfile file.zip.', 'Crc ' . crc('x')), 10);
        is(run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => 'Yes'), 0, 'dot at the end: exit code');
        ok(!has($in, 'f.tic') && has($in, 'file.zip'), 'dot at the end: orphan deleted, file.zip untouched');

        setup();
        put($in, 'f.tic', tic_text('Lfile what?.zip', 'Crc ' . crc('x')), 10);
        is(run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => 'Yes'), 0, 'question mark: exit code');
        ok(!has($in, 'f.tic'), 'question mark: orphan deleted');
    };
}

my @evil_names = (
    '../victim', '..\\victim', '../../../../../../etc/passwd', '/etc/passwd',
    '\\windows\\win.ini', 'C:victim', 'C:\\victim', 'c:/victim', 'file.zip:stream',
    '..', '.', "a\x01b", "tab\there", "esc\x1b[2J", "del\x7f",
    'CON', 'con', 'NUL.txt', 'aux.zip', 'COM1', 'lpt9.bin', 'PRN', 'CONIN$',
    'sub/file.zip', '\\\\server\\share\\x',
);

for my $action (qw(Move Delete Keep)) {
    subtest "corrupt file names, CorruptTicAction $action" => sub {
        setup();
        my $victim = put($root, 'victim', 'secret');
        my $i = 0;
        for my $n (@evil_names) {
            $i++;
            put($in, "evil$i.tic", tic_text("File $n", 'Crc ' . crc('secret')));
            $i++;
            put($in, "evil$i.tic", tic_text('File OK.ZIP', "Lfile $n", 'Crc ' . crc('secret')));
        }
        put($in, 'OK.ZIP', 'secret');
        is(run_ticmambo(CorruptTicAction => $action), 0, 'exit code');
        is(slurp($victim), 'secret', 'victim outside inbound untouched');
        ok(has($in, 'OK.ZIP'), 'innocent file referenced by corrupt tic untouched');
        for my $n (1 .. $i) {
            my $t = "evil$n.tic";
            if ($action eq 'Move') {
                ok(has($corrupt, $t) && !has($in, $t), "$t in CorruptTicPath");
            }
            elsif ($action eq 'Delete') {
                ok(!has($corrupt, $t) && !has($in, $t), "$t deleted");
            }
            else {
                ok(!has($corrupt, $t) && has($in, $t), "$t kept");
            }
        }
        is_deeply(dir_names($dest), [], 'nothing reached dest');
        unlike(log_text(), qr/[\x00-\x09\x0b\x0c\x0e-\x1f\x7f]/, 'no control characters in the log');
    };
}

subtest 'invalid Size makes the tic corrupt' => sub {
    my $crc = crc('abcd');
    my %tics = (
        'k.tic'     => "Size 4k",
        'neg.tic'   => "Size -4",
        'plus.tic'  => "Size +4",
        'hex.tic'   => "Size 0x4",
        'float.tic' => "Size 4.0",
        'space.tic' => "Size 4 bytes",
        'empty.tic' => "Size",
        'blank.tic' => "Size   \t",
        'arab.tic'  => "Size \xD9\xA4",
        'wide.tic'  => "Size \xEF\xBC\x94",
    );
    for my $charset (qw(cp866 UTF-8)) {
        setup();
        put($in, 'f.zip', 'abcd');
        put($in, $_, tic_text('File f.zip', $tics{$_}, "Crc $crc")) for keys %tics;
        run_ticmambo(TicCharset => $charset);
        ok(has($corrupt, $_), "$charset, $_: in CorruptTicPath") for sort keys %tics;
        ok(has($in, 'f.zip'), "$charset: file untouched");
    }
};

subtest 'NUL bytes and oversized tics are corrupt' => sub {
    setup();
    put($in, 'f.zip', 'x');
    # Not nul.tic: NUL is a device on Windows, whatever the extension.
    put($in, 'zero.tic', "File f.zip\r\nCrc " . crc('x') . "\r\n\0");
    put($in, 'big.tic', std_tic('f.zip', 'x') . ('Ldesc ' . ('x' x 70) . "\r\n") x 1000);
    put($in, 'limit.tic', std_tic('g.zip', 'y'));
    run_ticmambo(MaxTicSize => 2000);
    ok(has($corrupt, 'zero.tic'), 'tic with NUL in CorruptTicPath');
    ok(has($corrupt, 'big.tic'), 'oversized tic in CorruptTicPath');
    like(log_text(), qr/big\.tic: corrupt \(size \d+ exceeds 2000\)/, 'oversized tic: size and limit logged');
    ok(has($in, 'f.zip'), 'file untouched');
    ok(has($in, 'limit.tic'), 'small tic processed normally');

    setup();
    my $tic = std_tic('none.zip', 'x');
    put($in, 'f.tic', $tic);
    run_ticmambo(MaxTicSize => length $tic);
    ok(has($in, 'f.tic'), 'tic of exactly MaxTicSize processed normally');
    run_ticmambo(MaxTicSize => length($tic) - 1);
    ok(has($corrupt, 'f.tic'), 'one byte more is corrupt');
};

SKIP: {
    skip 'no /dev/urandom', 1 unless -r '/dev/urandom';
    subtest 'random binary tic' => sub {
        setup();
        open my $r, '<:raw', '/dev/urandom' or die $!;
        read $r, my $junk, 1_000_000;
        close $r;
        put($in, 'rnd.tic', $junk);
        put($in, 'rnd2.tic', "File x\r\n\0" . substr($junk, 0, 1000));
        is(run_ticmambo(), 0, 'exit code');
        ok(has($corrupt, 'rnd.tic'), '1 MB random tic moved to CorruptTicPath');
        ok(has($corrupt, 'rnd2.tic'), 'small binary tic moved to CorruptTicPath');
    };
}

SKIP: {
    skip 'sparse files are not cheap here', 1 if $IS_WIN;
    subtest '2+ GB tic' => sub {
        setup();
        my $p = catfile($in, 'huge.tic');
        open my $fh, '>:raw', $p or die $!;
        print $fh "File x.zip\r\n";
        truncate $fh, 2**31 + 4096 or die "truncate: $!";
        close $fh;
        my $t0 = time;
        is(run_ticmambo(), 0, 'exit code');
        ok(time - $t0 < 30, 'did not read the whole file');
        ok(has($corrupt, 'huge.tic'), 'moved to CorruptTicPath');
    };
}

SKIP: {
    skip 'no symlinks/fifos on Win32', 1 if $IS_WIN;
    subtest 'special files' => sub {
        setup();
        require POSIX;
        my $victim = put($root, 'victim', 'secret');
        symlink $victim, catfile($in, 'link.zip') or die $!;
        put($in, 'link.tic', std_tic('link.zip', 'secret'), 10);
        symlink '/dev/urandom', catfile($in, 'urandom.tic') or die $!;
        symlink $victim, catfile($in, 'victim.tic') or die $!;
        POSIX::mkfifo(catfile($in, 'fifo.tic'), 0600) or die $!;
        POSIX::mkfifo(catfile($in, 'fifo.zip'), 0600) or die $!;
        put($in, 'fifo-ref.tic', std_tic('fifo.zip', ''), 10);
        mkdir catfile($in, 'dir.tic') or die $!;
        mkdir catfile($in, 'dir.zip') or die $!;
        put($in, 'dir-ref.tic', std_tic('dir.zip', ''), 10);

        is(run_ticmambo(WaitForFileDays => 3, _timeout => 30), 0, 'finished without hanging');
        is(slurp($victim), 'secret', 'victim untouched');
        # The tics are old, so they are moved alone as orphans.
        ok(-l catfile($in, 'link.zip') && !has($dest, 'link.zip') && has($dest, 'link.tic'), 'symlinked data file not used');
        ok(-l catfile($in, 'urandom.tic') && -l catfile($in, 'victim.tic'), 'symlinked tics ignored');
        ok(-p catfile($in, 'fifo.tic'), 'fifo tic ignored');
        ok(-p catfile($in, 'fifo.zip') && !has($dest, 'fifo.zip') && has($dest, 'fifo-ref.tic'), 'fifo data file not used');
        ok(-d catfile($in, 'dir.tic') && -d catfile($in, 'dir.zip') && has($dest, 'dir-ref.tic'), 'directories ignored');
        like(log_text(), qr/\[debug\] dir-ref\.tic: dir\.zip is not a regular file, ignoring it/, 'directory data file logged');
    };
}

subtest 'existing files in DestPath' => sub {
    setup();
    put($in, 'f.zip', 'new');
    put($in, 'f.tic', std_tic('f.zip', 'new'));
    put($dest, 'f.zip', 'old');
    is(run_ticmambo(), 2, 'file exists in dest: exit code');
    ok(has($in, 'f.zip') && has($in, 'f.tic'), 'file exists in dest: pair skipped');
    is(slurp(catfile($dest, 'f.zip')), 'old', 'dest file not overwritten');

    setup();
    put($in, 'f.zip', 'new');
    put($in, 'f.tic', std_tic('f.zip', 'new'));
    put($dest, 'f.tic', 'old tic');
    is(run_ticmambo(), 2, 'tic exists in dest: exit code');
    ok(has($in, 'f.zip') && has($in, 'f.tic'), 'tic exists in dest: pair skipped');

    setup();
    put($in, 'f.tic', std_tic('f.zip', 'new'), 10);
    put($dest, 'f.tic', 'old tic');
    is(run_ticmambo(WaitForFileDays => 3), 2, 'orphan tic exists in dest: exit code');
    ok(has($in, 'f.tic'), 'orphan tic exists in dest: tic skipped');
    is_deeply(db_tics(), ['f.tic'], 'orphan tic exists in dest: record kept');

    setup();
    put($in, 'f.zip', 'new');
    put($in, 'f.tic', std_tic('f.zip', 'new'));
    put($dest, 'f.zip', 'old');
    put($dest, 'f.tic', 'old tic');
    is(run_ticmambo(OverwriteExisting => 'Yes'), 0, 'OverwriteExisting: exit code');
    is(slurp(catfile($dest, 'f.zip')), 'new', 'OverwriteExisting: file replaced');
    is(slurp(catfile($dest, 'f.tic')), std_tic('f.zip', 'new'), 'OverwriteExisting: tic replaced');

    # The directory is reported even if the other name is taken too.
    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    put($dest, 'f.zip', 'old');
    mkdir catfile($dest, 'f.tic') or die $!;
    is(run_ticmambo(), 0, 'directory and file in dest: exit code');
    like(log_text(), qr/\[error\] f\.tic: f\.tic is a directory in /, 'directory and file in dest: directory reported');

    # move() would put the file into the directory.
    for my $overwrite (qw(Yes No)) {
        setup();
        put($in, 'f.zip', 'x');
        put($in, 'f.tic', std_tic('f.zip', 'x'));
        mkdir catfile($dest, 'f.zip') or die $!;
        is(run_ticmambo(OverwriteExisting => $overwrite), 0, "directory in dest, OverwriteExisting $overwrite: exit code");
        ok(has($in, 'f.zip') && has($in, 'f.tic') && !has($dest, 'f.tic'),
            "directory in dest, OverwriteExisting $overwrite: pair skipped");
        like(log_text(), qr/\[error\] f\.tic: f\.zip is a directory in /, "directory in dest, OverwriteExisting $overwrite: logged");
    }

    setup();
    put($in, 'evil.tic', tic_text('File ../x'));
    my $sub = 'sub { $! = 13; 0 }';
    is(run_ticmambo(_preload => "require File::Copy; no warnings; *File::Copy::move = $sub"), 0,
        'corrupt tic cannot be moved to CorruptTicPath: exit code');
    ok(has($in, 'evil.tic'), 'corrupt tic cannot be moved to CorruptTicPath: left in place');

    setup();
    put($in, 'evil.tic', tic_text('File ../x'));
    put($corrupt, 'evil.tic', 'previous');
    is(run_ticmambo(), 0, 'corrupt tic exists in CorruptTicPath: exit code');
    ok(has($in, 'evil.tic'), 'corrupt tic kept when CorruptTicPath already has one');
};

subtest 'pair is moved all or none' => sub {
    # The tic cannot be moved; the file that was already moved must come back.
    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    my $sub = 'sub { if ($_[0] =~ /\.tic\z/) { $! = 13; return 0 } goto &$orig }';
    is(run_ticmambo(_preload => "require File::Copy; no warnings; my \$orig = \\&File::Copy::move; *File::Copy::move = $sub"),
        2, 'exit code');
    ok(has($in, 'f.zip') && has($in, 'f.tic'), 'file moved back, tic in place');
    ok(!has($dest, 'f.zip') && !has($dest, 'f.tic'), 'nothing in DestPath');
    like(log_text(), qr/f\.tic: cannot move \S*f\.tic to/, 'error logged');
};

subtest 'InboundPath cannot be read' => sub {
    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'), 1);
    is(run_ticmambo(_preload => 'package Fake; *main::opendir = sub { $! = 13; 0 }; package main'),
        2, 'exit code');
    ok(has($in, 'f.tic') && has($in, 'f.zip'), 'nothing moved');
    is_deeply(db_tics(), ['f.tic'], 'records kept');
    like(log_text(), qr/\[error\] cannot read \Q$in\E: /, 'error logged');
};

subtest 'InboundPath cannot be read when looking for the file' => sub {
    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'), 10);
    # The first opendir is the main loop; the next ones fail. The override
    # is imported into main only: a global one would break Cwd.
    my $sub = 'sub { if ($n++) { $! = 13; return 0 } CORE::opendir($_[0], $_[1]) }';
    is(run_ticmambo(DeleteOrphanTics => 'Yes', WaitForFileDays => 3,
        _preload => "package Fake; my \$n = 0; *main::opendir = $sub; package main"), 2, 'exit code');
    ok(has($in, 'f.tic') && has($in, 'f.zip'), 'old tic not taken for an orphan');
    like(log_text(), qr/\[error\] f\.tic: cannot read \Q$in\E: [^\n]*, skipping/, 'error logged');
};

SKIP: {
    skip 'needs Unix permissions and no root', 1 if $IS_WIN || $> == 0;
    subtest 'unreadable tic or file' => sub {
        setup();
        put($in, 'f.zip', 'x');
        chmod 0, put($in, 'f.tic', std_tic('f.zip', 'x'));
        is(run_ticmambo(), 2, 'unreadable tic: exit code');
        ok(has($in, 'f.tic') && has($in, 'f.zip'), 'unreadable tic: left in place');

        # An old tic is not taken for an orphan while a file cannot be checked.
        for my $delete (qw(Yes No)) {
            setup();
            chmod 0, put($in, 'f.zip', 'x');
            put($in, 'f.tic', std_tic('f.zip', 'x'), 10);
            is(run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => $delete), 2,
                "unreadable file, DeleteOrphanTics $delete: exit code");
            ok(has($in, 'f.tic') && has($in, 'f.zip'), "unreadable file, DeleteOrphanTics $delete: left in place");
            like(log_text(), qr/\[error\] f\.tic: cannot open f\.zip/, "unreadable file, DeleteOrphanTics $delete: error logged");
        }

        # readdir works, lstat fails.
        setup();
        put($in, 'f.zip', 'x');
        put($in, 'f.tic', std_tic('f.zip', 'x'));
        chmod 0444, $in;
        my $rc = run_ticmambo();
        chmod 0755, $in;
        is($rc, 2, 'InboundPath not searchable: exit code');
        ok(has($in, 'f.tic') && has($in, 'f.zip'), 'InboundPath not searchable: left in place');
        like(log_text(), qr/\[error\] f\.tic: cannot stat/, 'InboundPath not searchable: error logged');

        setup();
        chmod 0, put($in, 'f.zip.1', 'x');
        put($in, 'f.tic', std_tic('f.zip', 'x'), 10);
        is(run_ticmambo(WaitForFileDays => 3), 2, 'unreadable renamed copy: exit code');
        ok(has($in, 'f.tic') && !has($dest, 'f.tic'), 'unreadable renamed copy: tic left in place');
        like(log_text(), qr/\[error\] f\.tic: cannot open f\.zip\.1/, 'unreadable renamed copy: error logged');

        # Running again may help with the unreadable file, so 2 wins.
        {
            local $ENV{LC_ALL} = 'C';
            setup();
            chmod 0, put($in, 'f.zip', 'x');
            put($in, 'f.tic', tic_text('File f.zip', 'Lfile ' . encode('cp866', 'Тест.zip'), 'Crc ' . crc('x')), 10);
            is(run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => 'Yes'), 2,
                'unreadable file and a name that cannot be looked for: exit code');
            ok(has($in, 'f.tic'), 'unreadable file and a name that cannot be looked for: tic left in place');
        }

        setup();
        chmod 0, put($in, 'f.zip', 'x');
        put($in, 'f.zip.1', 'x');
        put($in, 'f.tic', std_tic('f.zip', 'x'));
        is(run_ticmambo(), 0, 'unreadable file, readable copy matches: exit code');
        ok(has($dest, 'f.zip') && has($dest, 'f.tic'), 'readable copy moved');
    };
}

subtest 'tic or file gone before it is stat()ed' => sub {
    # As if moved away earlier in the same run: not there, not an error.
    my $sub = 'sub { if ($_[0] =~ /%s\z/) { $! = 2; return } CORE::lstat($_[0]) }';
    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    is(run_ticmambo(_preload => sprintf("package Fake; *main::lstat = $sub; package main", 'f\\.tic')),
        0, 'tic: exit code');
    like(log_text(), qr/\[debug\] f\.tic: gone or not a regular file, skipping/, 'tic: skipped');

    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'), 10);
    is(run_ticmambo(WaitForFileDays => 3,
        _preload => sprintf("package Fake; *main::lstat = $sub; package main", '\\.zip')), 0, 'file: exit code');
    ok(has($dest, 'f.tic') && has($in, 'f.zip'), 'file: not there, tic is an orphan');
};

subtest 'file cannot be stat()ed' => sub {
    # The tic is stat()ed normally, the file is not. The override is
    # imported into main only, as for opendir.
    my $sub = 'sub { if ($_[0] =~ /\.zip\z/) { $! = 5; return } CORE::lstat($_[0]) }';
    for my $delete (qw(Yes No)) {
        setup();
        put($in, 'f.zip', 'x');
        put($in, 'f.tic', std_tic('f.zip', 'x'), 10);
        is(run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => $delete,
            _preload => "package Fake; *main::lstat = $sub; package main"), 2, "DeleteOrphanTics $delete: exit code");
        ok(has($in, 'f.tic') && has($in, 'f.zip'), "DeleteOrphanTics $delete: old tic not taken for an orphan");
        like(log_text(), qr/\[error\] f\.tic: cannot stat f\.zip/, "DeleteOrphanTics $delete: error logged");
    }
};

subtest 'read errors' => sub {
    # Tics are read in one go, files in 64 KB chunks.
    my $sub = 'sub { if (%s) { $! = 5; return undef } CORE::read($_[0], $_[1], $_[2]) }';
    my $tic_err  = sprintf $sub, '$_[2] != 65536';
    my $file_err = sprintf $sub, '$_[2] == 65536';

    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    is(run_ticmambo(_preload => "package Fake; *main::read = $tic_err; package main"), 2, 'tic: exit code');
    ok(has($in, 'f.tic') && has($in, 'f.zip'), 'tic: left in place');
    like(log_text(), qr/\[error\] f\.tic: cannot read/, 'tic: error logged');

    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'), 10);
    is(run_ticmambo(WaitForFileDays => 3, DeleteOrphanTics => 'Yes',
        _preload => "package Fake; *main::read = $file_err; package main"), 2, 'file: exit code');
    ok(has($in, 'f.tic') && has($in, 'f.zip'), 'file: old tic not taken for an orphan');
    like(log_text(), qr/\[error\] f\.tic: cannot read f\.zip/, 'file: error logged');
};

subtest 'TouchFiles' => sub {
    setup();
    set_mtime(put($in, 'f.zip', 'x'), 10);
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    run_ticmambo(TouchFiles => 'Yes');
    ok(time - (stat catfile($dest, 'f.zip'))[9] < 120, 'Yes: file mtime is now');

    setup();
    set_mtime(put($in, 'f.zip', 'x'), 10);
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    run_ticmambo(TouchFiles => 'No');
    ok(has($dest, 'f.zip') && time - (stat catfile($dest, 'f.zip'))[9] > 9 * $DAY, 'No: mtime preserved');

    setup();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    is(run_ticmambo(TouchFiles => 'Yes', _preload => 'package Fake; *main::utime = sub { $! = 1; 0 }; package main'),
        0, 'cannot touch: exit code');
    ok(has($dest, 'f.zip') && has($dest, 'f.tic'), 'cannot touch: pair moved anyway');
    like(log_text(), qr/\[warning\] f\.tic: cannot touch f\.zip/, 'cannot touch: logged');
};

subtest 'AddFullname' => sub {
    my $c = 'long';
    my $lfile = encode('cp866', 'Длинное имя.zip');
    my $tic = tic_text('Area TEST', 'File DLINNO~1.ZIP', "Lfile $lfile", 'Crc ' . crc($c), 'Seenby 2:5020/1');
    my $want = tic_text('Area TEST', 'File DLINNO~1.ZIP', "Lfile $lfile", "Fullname $lfile",
        'Crc ' . crc($c), 'Seenby 2:5020/1');

    setup();
    put($in, 'Длинное имя.zip', $c);
    set_mtime(put($in, 'f.tic', $tic), 10);
    run_ticmambo(AddFullname => 'Yes');
    is(slurp(catfile($dest, 'f.tic')), $want, 'Fullname added after Lfile, the rest intact');
    ok(time - (stat catfile($dest, 'f.tic'))[9] > 9 * $DAY, 'tic mtime preserved');
    is_deeply(dir_names($dest), [sort 'f.tic', 'Длинное имя.zip'], 'no temporary file left');
    like(log_text(), qr/f\.tic: field Fullname added/, 'logged');

    setup();
    put($in, 'Длинное имя.zip', $c);
    put($in, 'f.tic', $tic);
    run_ticmambo(AddFullname => 'No');
    is(slurp(catfile($dest, 'f.tic')), $tic, 'No: tic unchanged');

    setup();
    put($in, 'f.zip', $c);
    put($in, 'f.tic', "File F.ZIP\nCrc " . crc($c) . "\rLfile f.zip");
    run_ticmambo(AddFullname => 'Yes');
    is(slurp(catfile($dest, 'f.tic')), tic_text('File F.ZIP', 'Crc ' . crc($c), 'Lfile f.zip', 'Fullname f.zip'),
        'LF and CR line endings, last line without EOL: written with CR LF');

    for my $t ([has_fullname => tic_text('File f.zip', 'Lfile f.zip', 'Fullname f.zip', 'Crc ' . crc($c))],
               [no_lfile => tic_text('File f.zip', 'Fullname f.zip', 'Crc ' . crc($c))],
               [no_long => tic_text('File f.zip', 'Crc ' . crc($c))]) {
        setup();
        put($in, 'f.zip', $c);
        put($in, 'f.tic', $t->[1]);
        run_ticmambo(AddFullname => 'Yes');
        is(slurp(catfile($dest, 'f.tic')), $t->[1], "$t->[0]: tic unchanged");
    }

    for my $t (['empty Fullname before Lfile', ['File F.ZIP', 'Fullname', 'Lfile f.zip'],
                ['File F.ZIP', 'Fullname f.zip', 'Lfile f.zip']],
               ['empty Fullname after Lfile', ['File F.ZIP', 'Lfile f.zip', "Fullname \t"],
                ['File F.ZIP', 'Lfile f.zip', "Fullname \tf.zip"]]) {
        setup();
        put($in, 'f.zip', $c);
        put($in, 'f.tic', tic_text(@{$t->[1]}, 'Crc ' . crc($c)));
        run_ticmambo(AddFullname => 'Yes');
        is(slurp(catfile($dest, 'f.tic')), tic_text(@{$t->[2]}, 'Crc ' . crc($c)), "$t->[0]: filled in");
    }

    setup();
    my $bom = "\xEF\xBB\xBF" . tic_text('Lfile f.zip', 'Crc ' . crc($c));
    put($in, 'f.zip', $c);
    put($in, 'f.tic', $bom);
    run_ticmambo(AddFullname => 'Yes', TicCharset => 'UTF-8');
    is(slurp(catfile($dest, 'f.tic')), tic_text('Lfile f.zip', 'Fullname f.zip', 'Crc ' . crc($c)),
        'BOM before Lfile: Fullname added, BOM dropped');

    setup();
    put($in, 'f.tic', tic_text('File f.zip', 'Lfile f.zip', 'Crc ' . crc($c)), 10);
    run_ticmambo(AddFullname => 'Yes', WaitForFileDays => 3);
    is(slurp(catfile($dest, 'f.tic')), tic_text('File f.zip', 'Lfile f.zip', 'Crc ' . crc($c)),
        'orphan tic unchanged');

    setup();
    put($in, 'Длинное имя.zip', $c);
    put($in, 'f.tic', $tic);
    is(run_ticmambo(AddFullname => 'Yes',
        _preload => 'require File::Temp; no warnings; *File::Temp::tempfile = sub { die "simulated\n" }'),
        0, 'cannot write: exit code');
    is(slurp(catfile($dest, 'f.tic')), $tic, 'cannot write: tic moved unchanged');
    ok(has($dest, 'Длинное имя.zip'), 'cannot write: file moved anyway');
    like(log_text(), qr/f\.tic: cannot add field Fullname: simulated/, 'cannot write: logged');

    # A file in DestPath with the name of the tic plus some suffix is not
    # taken for a temporary file.
    setup();
    put($dest, 'f.tic.tmp', 'data');
    put($in, 'Длинное имя.zip', $c);
    put($in, 'f.tic', $tic);
    run_ticmambo(AddFullname => 'Yes');
    is(slurp(catfile($dest, 'f.tic.tmp')), 'data', 'f.tic.tmp in DestPath untouched');
    like(log_text(), qr/f\.tic: field Fullname added/, 'tic edited anyway');

    unless ($IS_WIN) {
        setup();
        put($in, 'Длинное имя.zip', $c);
        chmod 0644, put($in, 'f.tic', $tic);
        run_ticmambo(AddFullname => 'Yes');
        is((stat catfile($dest, 'f.tic'))[2] & 07777, 0644, 'edited tic keeps its permissions');
    }
};

subtest 'FixShortName: cases that leave the tic alone' => sub {
    my $c = 'long';
    my $tic = tic_text('File WRONG~9.ZIP', 'Lfile Long File Name.zip', 'Crc ' . crc($c));

    setup();
    put($in, 'Long File Name.zip', $c);
    put($in, 'f.tic', $tic);
    run_ticmambo(FixShortName => 'No');
    is(slurp(catfile($dest, 'f.tic')), $tic, 'No: tic unchanged');

    setup();
    put($in, 'f.zip', $c);
    put($in, 'f.tic', tic_text('File F.ZIP', 'Lfile f.zip', 'Crc ' . crc($c)));
    run_ticmambo(FixShortName => 'Yes');
    is(slurp(catfile($dest, 'f.tic')), tic_text('File F.ZIP', 'Lfile f.zip', 'Crc ' . crc($c)),
        'long name equal to File: tic unchanged');

    # File already names the file, even if it is not an 8.3 name.
    for my $file ('Long File Name.zip', 'a+b.zip') {
        setup();
        put($in, $file, $c);
        my $t = tic_text("File $file", 'Lfile Not here.zip', 'Crc ' . crc($c));
        put($in, 'f.tic', $t);
        run_ticmambo(FixShortName => 'Yes');
        is(slurp(catfile($dest, 'f.tic')), $t, "file found by File $file: tic unchanged");
    }

    unless ($IS_WIN) {
        setup();
        put($in, 'Long File Name.zip', $c);
        put($in, 'f.tic', $tic);
        run_ticmambo(FixShortName => 'Yes');
        is(slurp(catfile($dest, 'f.tic')), $tic, 'not Windows: ignored');
    }
};

SKIP: {
    skip 'Win32 only', 2 unless $IS_WIN;

    # Needs 8.3 names on the volume of the temporary directory: without them
    # FixShortName cannot work, and this test fails.
    subtest 'FixShortName' => sub {
        my $c = 'long';
        setup();
        put($in, 'Long File Name.zip', $c);
        put($in, 'f.tic', tic_text('File WRONG~9.ZIP', 'Lfile Long File Name.zip', 'Crc ' . crc($c)));
        run_ticmambo(FixShortName => 'Yes');
        ok(has($dest, 'Long File Name.zip'), 'file moved');
        my $short = Win32::GetShortPathName(catfile($dest, fsn('Long File Name.zip')));
        $short = (File::Spec->splitpath($short))[2] if defined $short;
        like($short, qr/^[^.]{1,8}\.[^.]{1,3}\z/, 'file has an 8.3 short name');
        is(slurp(catfile($dest, 'f.tic')), tic_text("File $short", 'Lfile Long File Name.zip', 'Crc ' . crc($c)),
            'File replaced with the short name');
    };

    subtest 'FixShortName: no short name (simulated)' => sub {
        my $c = 'long';
        my $tic = tic_text('File WRONG~9.ZIP', 'Lfile Long File Name.zip', 'Crc ' . crc($c));
        for my $t (['8.3 names disabled', 'sub { $_[0] }', qr/has no short name, field File left as is/],
                   ['GetShortPathName fails', 'sub { undef }', qr/cannot get the short name of .*, field File left as is/]) {
            my ($label, $sub, $warning) = @$t;
            setup();
            put($in, 'Long File Name.zip', $c);
            put($in, 'f.tic', $tic);
            run_ticmambo(FixShortName => 'Yes',
                _preload => "require Win32; no warnings; *Win32::GetShortPathName = $sub");
            ok(has($dest, 'Long File Name.zip'), "$label: file moved");
            is(slurp(catfile($dest, 'f.tic')), $tic, "$label: tic unchanged");
            like(log_text(), $warning, "$label: warning logged");
        }
    };
}

subtest 'tic referring to a tic is corrupt' => sub {
    # The file found as a renamed copy would be moved under the tic's own
    # name and then overwritten by the tic.
    setup();
    put($in, 'b.tic.1', 'x');
    put($in, 'b.tic', std_tic('b.tic', 'x'));
    put($in, 'c.tic', tic_text('File c.zip', 'Lfile Other.TIC', 'Crc ' . crc('x')));
    is(run_ticmambo(), 0, 'exit code');
    ok(has($corrupt, 'b.tic') && has($in, 'b.tic.1'), 'File: corrupt, file left alone');
    ok(has($corrupt, 'c.tic'), 'Lfile in another case: corrupt');

    setup();
    put($in, 'f.zip', 'x');
    put($in, 'd.tic', tic_text('File f.zip', 'Lfile f.zip', 'Fullname evil.tic', 'Crc ' . crc('x')));
    run_ticmambo();
    ok(has($corrupt, 'd.tic') && has($in, 'f.zip'), 'Fullname checked even with Lfile');
};

SKIP: {
    skip 'Win32 only', 1 unless $IS_WIN;
    subtest 'hidden files and tics' => sub {
        require Win32::File;
        my $hide = sub { Win32::File::SetAttributes($_[0], Win32::File::HIDDEN()) or die; $_[0] };
        my $hidden = sub {
            Win32::File::GetAttributes($_[0], my $attr) or die;
            return $attr & Win32::File::HIDDEN();
        };

        setup();
        $hide->(put($in, 'empty.tic', '', 1));
        $hide->(put($in, 'f.tic', std_tic('f.zip', 'x'), 1));
        put($in, 'f.zip', 'x');
        run_ticmambo(WaitForHiddenTicDays => 7, WaitForFileDays => 0);
        ok(has($in, 'empty.tic') && has($in, 'f.tic') && has($in, 'f.zip'), 'young hidden tics skipped');

        run_ticmambo(WaitForHiddenTicDays => 0, WaitForFileDays => 0);
        ok(has($dest, 'f.tic') && has($dest, 'f.zip'), '0: hidden tic processed at once');
        ok(!$hidden->(catfile($dest, 'f.tic')), 'attribute cleared on tic in DestPath');
        ok(has($corrupt, 'empty.tic'), 'hidden corrupt tic moved to CorruptTicPath');
        ok($hidden->(catfile($corrupt, 'empty.tic')), 'attribute kept outside DestPath');

        setup();
        $hide->(put($in, 'f.tic', std_tic('f.zip', 'x'), 8));
        $hide->(put($in, 'g.tic', std_tic('none.zip', 'x'), 8));
        put($in, 'f.zip', 'x');
        run_ticmambo(WaitForHiddenTicDays => 7, WaitForFileDays => 3);
        ok(has($dest, 'f.tic') && has($dest, 'f.zip'), 'old hidden tic processed');
        ok(has($dest, 'g.tic') && !$hidden->(catfile($dest, 'g.tic')), 'orphan moved to DestPath unhidden');

        setup();
        $hide->(put($in, 'f.zip', 'x'));
        $hide->(put($in, 'g.zip', 'other'));
        put($in, 'f.tic', std_tic('f.zip', 'x'));
        put($in, 'g.tic', std_tic('g.zip', 'x'));
        run_ticmambo(WaitForFileDays => 3);
        ok(has($dest, 'f.zip') && !$hidden->(catfile($dest, 'f.zip')), 'hidden file processed, unhidden');
        ok(has($in, 'g.zip') && $hidden->(catfile($in, 'g.zip')), 'non-matching hidden file untouched');
    };
}

subtest 'waiting for the file' => sub {
    setup();
    # The file time does not matter: the wait starts when the tic is seen.
    set_mtime(put($in, 'f.tic', std_tic('none.zip', 'x')), 10);
    run_ticmambo(WaitForFileDays => 3);
    ok(has($in, 'f.tic'), 'tic with an old file time waits');
    like(log_text(), qr/f\.tic: none\.zip not found, waiting 3 days/, 'wait logged with its length');
    is_deeply(db_tics(), ['f.tic'], 'tic recorded');

    unlink $log;
    run_ticmambo(WaitForFileDays => 3, LogLevel => 'info');
    is(log_text(), '', 'second run: nothing logged at info');
    run_ticmambo(WaitForFileDays => 3);
    like(log_text(), qr/f\.tic: none\.zip not found, waited \d+ seconds? of 3 days/, 'second run: debug message');

    waited('f.tic', 1.5);
    run_ticmambo(WaitForFileDays => 1);
    ok(has($dest, 'f.tic'), 'tic moved when the wait is over');
    like(log_text(), qr/f\.tic: none\.zip not found, waited 1 day and 12 hours, moving tic to \S*dest/, 'how long it waited logged');
    unlike(log_text(), qr/no longer in /, 'nothing lost');
    is_deeply(db_tics(), [], 'record deleted');

    setup();
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    run_ticmambo(WaitForFileDays => 3);
    put($in, 'f.zip', 'x');
    run_ticmambo(WaitForFileDays => 3);
    ok(has($dest, 'f.tic') && has($dest, 'f.zip'), 'late file moved with its tic');
    is_deeply(db_tics(), [], 'record deleted when the file arrives');

    setup();
    put($in, 'f.tic', std_tic('none.zip', 'x'));
    put($in, 'g.tic', std_tic('none.zip', 'x'));
    run_ticmambo(WaitForFileDays => 3);
    unlink catfile($in, 'f.tic') or die;
    run_ticmambo(WaitForFileDays => 3);
    is_deeply(db_tics(), ['g.tic'], 'record of a tic gone from InboundPath deleted');

    like(log_text(), qr/\[warning\] f\.tic: no longer in \Q$in\E, forgetting it/, 'lost tic logged');

    # The clock was set back after the tic started waiting.
    setup();
    put($in, 'f.tic', std_tic('none.zip', 'x'), -1);
    run_ticmambo(WaitForFileDays => 3);
    ok(has($in, 'f.tic'), 'clock set back: tic waits');
    like(log_text(), qr/waited 0 seconds of 3 days/, 'clock set back: waited 0 seconds');

    # A hidden tic has a record before it turns out to be corrupt.
    setup();
    put($in, 'f.tic', 'garbage', 1);
    run_ticmambo();
    ok(has($corrupt, 'f.tic'), 'corrupt tic moved');
    is_deeply(db_tics(), [], 'record of a corrupt tic deleted');
    unlike(log_text(), qr/no longer in /, 'corrupt tic is not lost');

};

# The database must not grow with records added and deleted.
subtest 'database space is reused' => sub {
    setup();
    run_ticmambo();
    my $dbh = db_connect();
    is($dbh->selectrow_array('PRAGMA auto_vacuum'), 1, 'auto_vacuum FULL');
    $dbh->disconnect;
    my $empty = -s $db;
    put($in, sprintf('%04d%s.tic', $_, 'x' x 100), std_tic('none.zip', 'x')) for 1 .. 300;
    run_ticmambo(WaitForFileDays => 3);
    is(scalar @{db_tics()}, 300, 'tics recorded');
    ok(-s $db > $empty, 'database grew');
    unlink glob catfile($in, '*.tic');
    run_ticmambo(WaitForFileDays => 3);
    is(scalar @{db_tics()}, 0, 'records deleted');
    is(-s $db, $empty, 'database shrank back');
};

subtest 'DatabaseFile' => sub {
    setup();
    my $other = catfile($root, 'other.sqlite');
    put($in, 'f.tic', std_tic('none.zip', 'x'));
    is(run_ticmambo(DatabaseFile => $other, WaitForFileDays => 3), 0, 'exit code');
    ok(-e $other && !-e $db, 'database created where set');

    setup();
    put($in, 'f.tic', std_tic('none.zip', 'x'));
    is(run_ticmambo(DatabaseFile => catfile($root, 'no', 'such.db')), 1, 'cannot open: exit code 1');
    like(log_text(), qr/cannot open database /, 'cannot open: logged');
    ok(has($in, 'f.tic'), 'cannot open: tic left alone');

    setup();
    is(run_ticmambo(DatabaseFile => catfile($root, fsn('нет'), fsn('база.db'))), 1, 'non-ASCII name: exit code 1');
    like(log_text(), qr{cannot open database \S*нет\S+база\.db: unable to open database file$}m,
        'non-ASCII name: reported readably, once');

    setup();
    is(run_ticmambo(DatabaseFile => catfile($root, 'a;b.db')), 1, "';' in the name: exit code 1");
    like(stderr_text(), qr/must not contain ';'/, "';' in the name: reported");

};

subtest 'database schema' => sub {
    setup();
    run_ticmambo();
    is(db_schema(), $SCHEMA, 'the tests create the same table as ticmambo.pl');
};

subtest 'second copy waits for the first' => sub {
    # The second copy waits for 0.2 s instead of 30.
    my $short_wait = 'require DBI; DBI->install_driver("SQLite"); no warnings;'
        . ' my $t = \&DBI::db::sqlite_busy_timeout; *DBI::db::sqlite_busy_timeout = sub { $t->($_[0], 200) }';

    # The first copy takes 3 s to check the file. The second one is started
    # once the first holds the lock.
    setup();
    run_ticmambo();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    my $pid = run_ticmambo(_background => 1, _preload => 'require Compress::Zlib; no warnings;'
        . ' my $c = \&Compress::Zlib::crc32; *Compress::Zlib::crc32 = sub { sleep 3; goto &$c }');
    my $probe = db_connect();
    $probe->sqlite_busy_timeout(0);
    for (my $n = 0; eval { $probe->do('BEGIN IMMEDIATE'); $probe->rollback; 1 }; $n++) {
        die 'the first copy did not take the lock' if $n > 200;
        select undef, undef, undef, 0.05;
    }
    $probe->disconnect;
    is(run_ticmambo(_preload => $short_wait), 1, 'second copy: exit code 1');
    like(log_text(), qr/database is locked, another copy of TicMambo is probably running/, 'second copy: logged');
    waitpid $pid, 0;
    is(exit_code($?), 0, 'first copy: exit code');
    ok(has($dest, 'f.zip') && has($dest, 'f.tic'), 'first copy: pair moved');

    # The first copy is played by a transaction held here.
    setup();
    run_ticmambo();
    put($in, 'f.zip', 'x');
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    my $first = db_connect();
    $first->do('BEGIN IMMEDIATE');
    is(run_ticmambo(_preload => $short_wait), 1, 'busy: exit code 1');
    like(log_text(), qr/database is locked, another copy of TicMambo is probably running/, 'busy: logged');
    ok(has($in, 'f.zip') && has($in, 'f.tic'), 'busy: nothing touched');
    $first->rollback;
    $first->disconnect;
    is(run_ticmambo(_preload => $short_wait), 0, 'free: exit code');
    ok(has($dest, 'f.zip') && has($dest, 'f.tic'), 'free: pair moved');
};

subtest 'run aborted' => sub {
    setup();
    put($in, 'f.tic', std_tic('f.zip', 'x'));
    run_ticmambo(WaitForFileDays => 3);
    put($in, 'f.zip', 'x');
    is(run_ticmambo(_preload => 'require DBI; no warnings; my $do = \&DBI::db::do;'
        . ' *DBI::db::do = sub { die "simulated\n" if $_[1] =~ /^DELETE/; goto &$do }'), 1, 'exit code 1');
    like(log_text(), qr/\[error\] run aborted: simulated/, 'logged');
    ok(has($dest, 'f.zip') && has($dest, 'f.tic'), 'pair moved before the error stays moved');
    is_deeply(db_tics(), ['f.tic'], 'database rolled back');

    run_ticmambo();
    like(log_text(), qr/\[warning\] f\.tic: no longer in \Q$in\E, forgetting it/, 'next run: lost tic logged');
    is_deeply(db_tics(), [], 'next run: record deleted');
};

subtest 'record of a tic that cannot be stat()ed is kept' => sub {
    setup();
    put($in, 'f.tic', std_tic('none.zip', 'x'));
    run_ticmambo(WaitForFileDays => 3);
    is(run_ticmambo(WaitForFileDays => 3,
        _preload => 'package Fake; *main::lstat = sub { $! = 13; return }; package main'), 2, 'exit code 2');
    my @errors = log_text() =~ /\[error\] f\.tic: cannot stat/g;
    is(scalar @errors, 2, 'logged by process_tic and when looking for lost tics');
    unlike(log_text(), qr/no longer in /, 'not taken for lost');
    is_deeply(db_tics(), ['f.tic'], 'record kept');
};

SKIP: {
    skip 'Win32 only', 1 unless $IS_WIN;
    subtest 'file open for writing is not moved' => sub {
        setup();
        my $path = put($in, 'f.zip', 'x');
        put($in, 'f.tic', std_tic('f.zip', 'x'));
        open my $fh, '>>', $path or die "$path: $!";
        run_ticmambo();
        close $fh;
        ok(has($in, 'f.zip') && has($in, 'f.tic'), 'file and tic left in place');
        is(slurp($path), 'x', 'content intact');
        ok(!has($dest, 'f.zip') && !has($dest, 'f.tic'), 'nothing in DestPath');
        like(log_text(), qr/cannot move/, 'error logged');

        run_ticmambo();
        ok(has($dest, 'f.zip') && has($dest, 'f.tic'), 'moved on the next run');
    };
}

subtest 'config line endings' => sub {
    for my $eol ("\r\n", "\n", "\r") {
        setup();
        put($in, 'f.zip', 'x');
        put($in, 'f.tic', std_tic('f.zip', 'x'));
        my $name = join '', map { sprintf '%02X', ord } split //, $eol;
        my $text = "\xEF\xBB\xBF; comment$eol${eol}InboundPath $in${eol}DestPath $dest$eol"
            . "CorruptTicAction Keep${eol}LogFile $log$eol";
        my $cfg = put($root, 'eol.cfg', $text);
        is(exit_code(run_quiet($^X, $SCRIPT, $cfg)), 0, "$name: config accepted");
        ok(has($dest, 'f.zip'), "$name: config applied");

        put($root, 'eol.cfg', $text . "TouchFiles Maybe$eol");
        run_quiet($^X, $SCRIPT, $cfg);
        like(stderr_text(), qr/line 7: invalid value 'Maybe'/, "$name: error line number");
    }
};

subtest 'non-ASCII paths in a UTF-8 config' => sub {
    setup();
    my $in2 = catfile($root, fsn('входящие'));
    mkdir $in2 or die $!;
    put($in2, 'f.zip', 'x');
    put($in2, 'f.tic', std_tic('f.zip', 'x'));
    my ($r, $d, $l) = map { decode(locale_fs => $_) } $root, $dest, $log;
    my $cfg = put($root, 'utf8.cfg', encode('UTF-8', "InboundPath $r/входящие\r\nDestPath $d\r\n"
        . "CorruptTicAction Keep\r\nLogFile $l\r\n"));
    is(exit_code(run_quiet($^X, $SCRIPT, $cfg)), 0, 'config accepted');
    ok(has($dest, 'f.zip') && has($dest, 'f.tic'), 'InboundPath found');
};

subtest 'config errors' => sub {
    # Exit code 1 and the reason on stderr.
    my $error = sub {
        my ($opt, $re, $name) = @_;
        unlink $stderr;
        is(run_ticmambo(%$opt), 1, "$name: exit code 1");
        like(stderr_text(), $re, "$name: reported");
    };
    setup();
    $error->({ InboundPath => undef }, qr/'InboundPath' is not set/, 'missing InboundPath');
    $error->({ DestPath => undef }, qr/'DestPath' is not set/, 'missing DestPath');
    $error->({ DestPath => catfile($root, 'nope') }, qr/'DestPath' .* is not a directory/, 'nonexistent DestPath');
    $error->({ CorruptTicPath => undef }, qr/'CorruptTicPath' must be set/, 'Move without CorruptTicPath');
    is(run_ticmambo(CorruptTicPath => undef, CorruptTicAction => 'Keep'), 0, 'Keep without CorruptTicPath');
    $error->({ CorruptTicAction => 'Explode' }, qr/invalid value 'Explode' for 'CorruptTicAction'/, 'bad CorruptTicAction');
    $error->({ TouchFiles => 'Maybe' }, qr/invalid value 'Maybe' for 'TouchFiles'/, 'bad boolean');
    $error->({ WaitForFileDays => '-1' }, qr/invalid value '-1' for 'WaitForFileDays'/, 'bad number');
    $error->({ TicCharset => 'no-such-charset' }, qr/invalid value 'no-such-charset'/, 'bad charset');
    $error->({ LogLevel => 'chatty' }, qr/invalid value 'chatty' for 'LogLevel'/, 'bad log level');
    $error->({ NoSuchKeyword => 1 }, qr/unknown keyword 'NoSuchKeyword'/, 'unknown keyword');
    my $same = sub { qr/'$_[0]' must not be the same directory as '$_[1]'/ };
    $error->({ DestPath => $in }, $same->(qw(DestPath InboundPath)), 'DestPath is InboundPath');
    $error->({ DestPath => "$in/../in" }, $same->(qw(DestPath InboundPath)), 'DestPath is InboundPath, other spelling');
    $error->({ CorruptTicPath => $in }, $same->(qw(CorruptTicPath InboundPath)), 'CorruptTicPath is InboundPath');
    $error->({ CorruptTicPath => $dest }, $same->(qw(CorruptTicPath DestPath)), 'CorruptTicPath is DestPath');
    -d catfile($root, 'IN') or mkdir catfile($root, 'IN') or die $!;
    $error->({ DestPath => catfile($root, 'IN') }, $same->(qw(DestPath InboundPath)),
        'DestPath is InboundPath but for case');
    if ($IS_WIN) {
        my $long = catfile($root, 'Long Directory Name');
        mkdir $long or die "mkdir $long: $!";
        my $short = Win32::GetShortPathName($long);
        SKIP: {
            skip 'no 8.3 names on this volume', 2 if !defined $short || $short eq $long;
            $error->({ InboundPath => $long, DestPath => $short }, $same->(qw(DestPath InboundPath)),
                'DestPath is InboundPath by its short name');
        }
    }
    unlink $stderr;
    is(exit_code(run_quiet($^X, $SCRIPT, catfile($root, 'missing.cfg'))), 1, 'missing config file: exit code 1');
    like(stderr_text(), qr/cannot open config/, 'missing config file: reported');
    is(run_ticmambo(LogLevel => undef, touchfiles => "yes", LOGLEVEL => "INFO"), 0, 'keywords and values are case insensitive');
};

done_testing();
