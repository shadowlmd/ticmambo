#!/usr/bin/perl
#
# TicMambo - matches incoming TIC files (FTS-5006, FSC-0087) with the
# files they describe and moves the good pairs to a separate directory
# for the file echo processor.
#
# Usage: ticmambo.pl [config]
#
# Without arguments ticmambo.cfg next to the script is used.
#
# Free software under the WTFPL, version 2. See COPYING.

use 5.016;
use warnings;
use constant DAY => 86400;

our $VERSION = '1.1.0';

use Cwd qw(abs_path);
use DBI;
use DBD::SQLite::Constants qw(SQLITE_BUSY);
use Encode qw(decode encode find_encoding);
use Encode::Locale;
use File::Spec;
use File::Copy qw(move);
use File::Temp qw(tempfile);
use FindBin;
use Compress::Zlib qw(crc32);
use POSIX qw(strftime);
use Time::Duration qw(duration);
use Unicode::Normalize qw(NFC);

my $IS_WIN = $^O eq 'MSWin32';
if ($IS_WIN) {
    require Win32;
    require Win32::File;
}

my %LEVELS = (error => 0, warning => 1, info => 2, debug => 3);

# Keyword => [type, default]. Types: dir, path, bool, int, charset, level,
# action.
my %OPTIONS = (
    InboundPath            => ['dir',     undef],
    DestPath               => ['dir',     undef],
    TicCharset             => ['charset', 'cp866'],
    IgnoreCase             => ['bool',    $IS_WIN ? 1 : 0],
    WaitForFileDays        => ['int',     3],
    DeleteOrphanTics       => ['bool',    0],
    WaitForHiddenTicDays   => ['int',     7],
    TouchFiles             => ['bool',    0],
    FixShortName           => ['bool',    0],
    AddFullname            => ['bool',    0],
    OverwriteExisting      => ['bool',    0],
    MaxTicSize             => ['int',     65536],
    CorruptTicAction       => ['action',  'move'],
    CorruptTicPath         => ['dir',     undef],
    DatabaseFile           => ['path',    undef],
    LogFile                => ['path',    undef],
    LogLevel               => ['level',   'info'],
);

my %cfg;
# TicCharset as an encoding; %cfg keeps its name as written in the config.
my $tic_enc;
my $log_fh;
my $db;
my $now = time;
# Set when a tic that may be good is left in InboundPath because DestPath
# is not empty yet or because of an error that may be temporary: running
# again after the file echo processor may move it to DestPath.
my $rerun = 0;
# The tic being handled, as text: every message logged meanwhile starts
# with its name.
our $log_tic;

binmode STDERR, ':encoding(console_out)';

my $cfg_file = @ARGV ? $ARGV[0] : File::Spec->catfile($FindBin::Bin, 'ticmambo.cfg');
eval { load_config($cfg_file); 1 } or do {
    print STDERR "ticmambo: $@";
    exit 1;
};

if (defined $cfg{LogFile}) {
    open $log_fh, '>>:encoding(UTF-8)', $cfg{LogFile} or do {
        print STDERR "ticmambo: cannot open log file " . disp($cfg{LogFile}) . ": $!\n";
        exit 1;
    };
    $log_fh->autoflush(1);
}
else {
    $log_fh = \*STDERR;
}

logmsg('debug', "TicMambo $VERSION started, config " . disp($cfg_file));

eval { open_db(); 1 } or do {
    # $@ repeats the file name, as bytes.
    my $err = $DBI::errstr // $@ =~ s/\s+\z//r;
    $err .= ', another copy of TicMambo is probably running' if ($DBI::err // 0) == SQLITE_BUSY;
    logmsg('error', 'cannot open database ' . disp($cfg{DatabaseFile}) . ": $err");
    exit 1;
};

opendir(my $dh, $cfg{InboundPath}) or do {
    # It was a directory when the config was loaded, so this may be temporary.
    logmsg('error', 'cannot read ' . disp($cfg{InboundPath}) . ": $!, exit code 2");
    exit 2;
};
# The whole run is one transaction: if it is interrupted, the database is
# left as the previous run left it.
eval {
    # Tics are handled as they are read. An entry moved away in the
    # meantime may still be returned; process_tic skips what is no longer
    # there.
    while (defined(my $e = readdir $dh)) {
        process_tic($e) if $e =~ /\.tic\z/i;
    }
    forget_lost();
    $db->commit;
    1;
} or do {
    chomp(my $err = $@);
    logmsg('error', "run aborted: $err");
    exit 1;
};
closedir $dh;

logmsg('info', 'some tics are left for the next run, exit code 2') if $rerun;
logmsg('debug', 'finished');
exit($rerun ? 2 : 0);


sub load_config {
    my ($file) = @_;
    my $file_disp = disp($file);

    open my $fh, '<:raw', $file or die "cannot open config $file_disp: $!\n";
    my $data = do { local $/; <$fh> } // '';
    close $fh;
    # UTF-8, or the system encoding if the config is not valid UTF-8.
    my $text = eval { decode('UTF-8', $data, Encode::FB_CROAK | Encode::LEAVE_SRC) }
        // decode(locale => $data);
    $text =~ s/^\x{FEFF}//;

    my (%seen, $n);
    for my $line (split /\r\n|\r|\n/, $text) {
        $n++;
        next if $line =~ /^\s*(?:[;#]|\z)/;

        my ($key, $value) = $line =~ /^\s*(\S+)\s*(.*?)\s*\z/;
        my ($name) = grep { lc $_ eq lc $key } keys %OPTIONS;
        die "$file_disp line $n: unknown keyword '$key'\n" unless defined $name;
        die "$file_disp line $n: no value for '$name'\n" unless length $value;
        die "$file_disp line $n: '$name' is set twice\n" if $seen{$name}++;

        $cfg{$name} = parse_value($name, $value)
            // die "$file_disp line $n: invalid value '$value' for '$name'\n";
    }

    for my $name (keys %OPTIONS) {
        $cfg{$name} = $OPTIONS{$name}[1] unless exists $cfg{$name};
    }
    # ticmambo.cfg -> ticmambo.db
    $cfg{DatabaseFile} //= $file =~ s/(?:\.[^.\/\\]*)?\z/.db/r;
    # DBD::SQLite splits its connection string at ';'.
    die "'DatabaseFile' must not contain ';'\n" if $cfg{DatabaseFile} =~ /;/;

    for my $name (qw(InboundPath DestPath)) {
        die "'$name' is not set\n" unless defined $cfg{$name};
    }
    die "'CorruptTicPath' must be set when 'CorruptTicAction' is Move\n"
        if $cfg{CorruptTicAction} eq 'move' && !defined $cfg{CorruptTicPath};
    $tic_enc = find_encoding($cfg{TicCharset});

    my %real;
    for my $name (grep { $OPTIONS{$_}[0] eq 'dir' && defined $cfg{$_} } keys %OPTIONS) {
        die "'$name' " . disp($cfg{$name}) . " is not a directory\n" unless -d $cfg{$name};
        my $real = abs_path($cfg{$name}) // $cfg{$name};
        # abs_path does not expand short (8.3) names.
        $real = Win32::GetLongPathName($real) // $real if $IS_WIN;
        $real{$name} = fc NFC(disp($real));
    }
    # Files must not be moved to the directory they are taken from, and
    # corrupt tics must not get to the file echo processor. Paths are
    # compared ignoring case, whatever the file system.
    for my $pair ([qw(DestPath InboundPath)], [qw(CorruptTicPath InboundPath)], [qw(CorruptTicPath DestPath)]) {
        my ($to, $from) = @$pair;
        die "'$to' must not be the same directory as '$from'\n"
            if defined $real{$to} && $real{$to} eq $real{$from};
    }
}

sub parse_value {
    my ($name, $value) = @_;
    my $type = $OPTIONS{$name}[0];

    return encode(locale_fs => $value) if $type eq 'dir' || $type eq 'path';
    if ($type eq 'bool') {
        return 1 if $value =~ /^yes\z/i;
        return 0 if $value =~ /^no\z/i;
        return undef;
    }
    return $value =~ /^[0-9]+\z/ ? $value + 0 : undef if $type eq 'int';
    return find_encoding($value) ? $value : undef if $type eq 'charset';
    return exists $LEVELS{lc $value} ? lc $value : undef if $type eq 'level';
    return $value =~ /^(?:move|delete|keep)\z/i ? lc $value : undef if $type eq 'action';
    die "internal error: unknown option type $type\n";
}

sub logmsg {
    my ($level, $msg) = @_;
    return if $LEVELS{$level} > $LEVELS{$cfg{LogLevel}};
    # Names from tics and from the disk may contain control characters.
    $msg = "$log_tic: $msg" if defined $log_tic;
    $msg =~ s/([\x00-\x1f\x7f-\x9f])/sprintf '\\x%02X', ord $1/ge;
    printf $log_fh "%s [%s] %s\n", strftime('%Y-%m-%d %H:%M:%S', localtime), $level, $msg;
}

# File system name (bytes) to text, for messages.
sub disp {
    my ($bytes) = @_;
    return decode(locale_fs => $bytes);
}

# Returns 1 for a regular file, 0 for anything else (a symlink, a directory,
# no such file), or undef with $! set if lstat fails for another reason.
sub is_regular {
    my ($path) = @_;
    return -f _ ? 1 : 0 if lstat $path;
    return $!{ENOENT} ? 0 : undef;
}

# The database remembers since when each tic in InboundPath has been
# waiting, for each reason: 'hidden' or 'file' (for its file). auto_vacuum
# returns the space of deleted records to the file system.
#
# The whole run is one write transaction, started here before anything is
# done, so it also keeps a second copy of TicMambo with the same database
# from running at the same time: that copy waits for up to
# sqlite_busy_timeout and then fails.
sub open_db {
    # SQLite takes file names in UTF-8 on Windows.
    my $name = $IS_WIN ? encode('UTF-8', disp($cfg{DatabaseFile})) : $cfg{DatabaseFile};
    $db = DBI->connect("dbi:SQLite:dbname=$name", '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
    # 30 s, in milliseconds, as documented. It is also the default of
    # DBD::SQLite.
    $db->sqlite_busy_timeout(30_000);
    # Takes effect only in a new database, before the table is created, and
    # only outside a transaction. On an existing database it is still a
    # short write, so a second copy already waits here.
    $db->do('PRAGMA auto_vacuum = FULL');
    # DBD::SQLite starts it as BEGIN IMMEDIATE, which takes the write lock,
    # but only with the next statement.
    $db->begin_work;
    $db->do('CREATE TABLE IF NOT EXISTS waiting (tic TEXT NOT NULL, reason TEXT NOT NULL,'
        . ' since INTEGER NOT NULL, PRIMARY KEY (tic, reason))');
}

# Returns how many seconds the tic has been waiting for $reason, and true
# if it starts waiting now.
sub waiting {
    my ($tic, $reason) = @_;
    my ($since) = $db->selectrow_array('SELECT since FROM waiting WHERE tic = ? AND reason = ?',
        undef, $tic, $reason);
    # The clock may have been set back.
    return ($now > $since ? $now - $since : 0, 0) if defined $since;
    $db->do('INSERT INTO waiting (tic, reason, since) VALUES (?, ?, ?)', undef, $tic, $reason, $now);
    return (0, 1);
}

# Called when the tic leaves InboundPath.
sub forget {
    my ($tic) = @_;
    $db->do('DELETE FROM waiting WHERE tic = ?', undef, $tic);
}

# Deletes the records of tics that are no longer in InboundPath. A tic is
# forgotten when it is moved or deleted, so this happens only if it was
# removed by someone else or a run was interrupted after moving it.
sub forget_lost {
    # Deleting the rows of the tic just read does not disturb the scan: the
    # rows of one tic come together and DISTINCT returns it once.
    my $sth = $db->prepare('SELECT DISTINCT tic FROM waiting');
    $sth->execute;
    while (my ($tic) = $sth->fetchrow_array) {
        next if lstat File::Spec->catfile($cfg{InboundPath}, $tic);
        local $log_tic = disp($tic);
        if ($!{ENOENT}) {
            logmsg('warning', 'no longer in ' . disp($cfg{InboundPath}) . ', forgetting it');
            forget($tic);
        }
        else {
            logmsg('error', "cannot stat: $!");
        }
    }
}

sub is_hidden {
    my ($path) = @_;
    return 0 unless $IS_WIN;
    my $attr;
    return Win32::File::GetAttributes($path, $attr) && ($attr & Win32::File::HIDDEN());
}

sub unhide {
    my ($path) = @_;
    my $attr;
    my $ok = Win32::File::GetAttributes($path, $attr);
    return if $ok && !($attr & Win32::File::HIDDEN());
    $ok &&= Win32::File::SetAttributes($path, $attr & ~Win32::File::HIDDEN());
    logmsg('warning', 'cannot clear hidden attribute of ' . disp($path)) unless $ok;
}

sub process_tic {
    my ($tic) = @_;
    my $tic_path = File::Spec->catfile($cfg{InboundPath}, $tic);
    local $log_tic = disp($tic);

    my $regular = is_regular($tic_path);
    unless (defined $regular) {
        logmsg('error', "cannot stat: $!");
        $rerun = 1;
        return;
    }
    unless ($regular) {
        logmsg('debug', 'gone or not a regular file, skipping');
        return;
    }

    if ($cfg{WaitForHiddenTicDays} && is_hidden($tic_path)) {
        my $wait = $cfg{WaitForHiddenTicDays} * DAY;
        my ($waited) = waiting($tic, 'hidden');
        if ($waited < $wait) {
            logmsg('debug', 'hidden, waited ' . duration($waited) . ' of ' . duration($wait));
            return;
        }
        logmsg('debug', 'hidden, waited ' . duration($waited) . ', checking anyway');
    }

    my $size = (-s $tic_path) || 0;
    return corrupt_tic($tic, "size $size exceeds $cfg{MaxTicSize}") if $size > $cfg{MaxTicSize};
    open my $fh, '<:raw', $tic_path or do {
        logmsg('error', "cannot open: $!");
        $rerun = 1;
        return;
    };
    my $data;
    unless (defined(read $fh, $data, $size)) {
        logmsg('error', "cannot read: $!");
        $rerun = 1;
        return;
    }
    close $fh;

    my $text = eval { $tic_enc->decode($data, Encode::FB_CROAK | Encode::LEAVE_SRC) };
    return corrupt_tic($tic, "not valid in $cfg{TicCharset}") unless defined $text;
    return corrupt_tic($tic, 'contains NUL characters') if $text =~ /\0/;
    $text =~ s/^\x{FEFF}//;

    # Keywords are case insensitive; the first occurrence wins.
    my %kw;
    for my $line (split /\r\n|\r|\n/, $text) {
        my ($key, $value) = $line =~ /^[ \t]*(\S+)[ \t]*(.*?)[ \t]*\z/a or next;
        $kw{lc $key} //= $value;
    }

    my $long_kw = length($kw{lfile} // '') ? 'Lfile' : 'Fullname';
    my $long = $kw{lc $long_kw} // '';
    my $short = $kw{file} // '';
    # Fullname is checked even when Lfile is used: file echo processors may
    # use it.
    for my $key (qw(Lfile Fullname File)) {
        my $name = $kw{lc $key} // '';
        next unless length $name;
        if (my $why = invalid_name($name)) {
            return corrupt_tic($tic, "field $key '$name' $why");
        }
    }
    return corrupt_tic($tic, 'no field File, Lfile or Fullname') unless length $long || length $short;
    return corrupt_tic($tic, "invalid field Size '$kw{size}'")
        if defined $kw{size} && $kw{size} !~ /^[0-9]+\z/;
    return corrupt_tic($tic, 'no field Crc') unless length($kw{crc} // '');
    # Some file echo processors drop leading zeros from Crc.
    return corrupt_tic($tic, "invalid field Crc '$kw{crc}'") unless $kw{crc} =~ /^[0-9A-Fa-f]{1,8}\z/;

    # Lfile (or Fullname), then the copies of it that the mailer renamed,
    # then File and its copies; each is a separate pass over InboundPath.
    # A File that is the same as Lfile (but for case, with IgnoreCase) is
    # not looked for again. Copies that do not match are not reported,
    # unless they cannot be read.
    $short = '' if length $long && name_key($short) eq name_key($long);
    my ($l, $l_fs, $l_why) = tic_name($long);
    my ($s, $s_fs, $s_why) = tic_name($short);
    my ($unread, $found);
    eval {
        for my $n (grep { defined $_->[0] } [$l, $l_fs, \$l_why], [$s, $s_fs, \$s_why]) {
            my ($name, $fs_name, $why) = @$n;
            $found = find_file(\%kw, $why, \$unread, sub { $_[0] eq $name ? $_[1] : undef })
                || find_file(\%kw, undef, \$unread, sub {
                    my ($have) = @_;
                    # The names themselves are looked for in their own passes.
                    return undef if (defined $l && $have eq $l) || (defined $s && $have eq $s);
                    return is_renamed_copy($have, $name) ? $fs_name : undef;
                })
                and last;
        }
        1;
    };
    if ($@) {
        # Without a full search the tic must not be taken for an orphan.
        chomp(my $err = $@);
        logmsg('error', "$err, skipping");
        $rerun = 1;
        return;
    }
    if ($found) {
        my ($file, $dest_name) = @$found;
        my $file_path = File::Spec->catfile($cfg{InboundPath}, $file);
        logmsg('info', disp($file) . ' is good, moving to ' . disp($cfg{DestPath})
            . ($dest_name eq $file ? '' : ' as ' . disp($dest_name)));
        return unless move_files($cfg{DestPath}, [$file_path, $dest_name], [$tic_path, $tic]);
        forget($tic);
        if ($cfg{TouchFiles}) {
            utime undef, undef, File::Spec->catfile($cfg{DestPath}, $dest_name)
                or logmsg('warning', "cannot touch " . disp($dest_name) . ": $!");
        }
        edit_tic($tic, $text, \%kw, $dest_name);
        return;
    }
    my $why = join '; ',
        (length $long ? $l_why // "$long not found" : ()),
        (length $short ? $s_why // "$short not found" : ());

    if ($unread) {
        # The matching file may be among those that could not be read, so
        # the tic must not be taken for an orphan.
        logmsg('info', "$why, not all files could be checked, skipping");
        $rerun = 1;
    }
    else {
        my $wait = $cfg{WaitForFileDays} * DAY;
        my ($waited, $new) = waiting($tic, 'file');
        if ($waited < $wait) {
            # Logged once, when the tic starts waiting.
            if ($new) {
                logmsg('info', "$why, waiting " . duration($wait));
            }
            else {
                logmsg('debug', "$why, waited " . duration($waited) . ' of ' . duration($wait));
            }
        }
        elsif ($cfg{DeleteOrphanTics}) {
            logmsg('info', "$why, waited " . duration($waited) . ', deleting tic');
            forget($tic) if delete_file($tic_path);
        }
        else {
            logmsg('info', "$why, waited " . duration($waited) . ', moving tic to ' . disp($cfg{DestPath}));
            forget($tic) if move_files($cfg{DestPath}, [$tic_path, $tic]);
        }
    }
}

# Applies FixShortName and AddFullname to a tic already moved to DestPath
# together with its file $dest_name. $text is the original tic as text
# without a BOM. On failure the tic is left as it is.
sub edit_tic {
    my ($tic, $text, $kw, $dest_name) = @_;
    # %set: keyword => [new value, [what was done, what to do]], for the log.
    my (%set, %add);

    # File echo processors that only know File open the file by its short
    # name, which Windows generates on its own. File may be a long name
    # (FSC-0087): if the file was found by it, File is left alone.
    if ($IS_WIN && $cfg{FixShortName} && length($kw->{file} // '')
        && fc disp($dest_name) ne fc $kw->{file})
    {
        my $path = File::Spec->catfile($cfg{DestPath}, $dest_name);
        my $short = Win32::GetShortPathName($path);
        $short = disp((File::Spec->splitpath($short))[2]) if defined $short;
        if (!defined $short) {
            logmsg('warning', 'cannot get the short name of ' . disp($dest_name) . ', field File left as is');
        }
        elsif ($short !~ /^[^. "*+,\/:;<=>?\[\\\]|]{1,8}(?:\.[^. "*+,\/:;<=>?\[\\\]|]{1,3})?\z/) {
            logmsg('warning', disp($dest_name) . ' has no short name, field File left as is');
        }
        elsif (fc $short eq fc $kw->{file}) {
            logmsg('debug', "short name $short matches field File");
        }
        elsif (!defined eval { $tic_enc->encode($short, Encode::FB_CROAK | Encode::LEAVE_SRC) }) {
            logmsg('warning', "short name $short cannot be represented in $cfg{TicCharset},"
                . ' field File left as is');
        }
        else {
            $set{file} = [$short, ["field File changed from $kw->{file} to $short",
                "change field File from $kw->{file} to $short"]];
        }
    }

    if ($cfg{AddFullname} && length($kw->{lfile} // '') && !length($kw->{fullname} // '')) {
        if (defined $kw->{fullname}) {
            $set{fullname} = [$kw->{lfile}, ['empty field Fullname filled in', 'fill in empty field Fullname']];
        }
        else {
            $add{lfile} = 'Fullname';
        }
    }

    return unless %set || %add;

    # The tic is edited as text and written with CR LF line separators, as
    # FTS-5006 requires.
    my @lines = split /\r\n|\r|\n/, $text, -1;
    pop @lines if @lines > 1 && $lines[-1] eq '';
    # Lines are matched exactly as in process_tic, so every keyword in
    # %set and %add is found.
    my (%done, @what);
    for (my $i = 0; $i < @lines; $i++) {
        my ($pre, $key) = $lines[$i] =~ /^([ \t]*(\S+)[ \t]*)/a or next;
        $key = lc $key;
        next if $done{$key}++;
        if (my $s = $set{$key}) {
            $lines[$i] = ($pre =~ /[ \t]\z/ ? $pre : "$pre ") . $s->[0];
            push @what, $s->[1];
        }
        if (defined(my $name = $add{$key})) {
            splice @lines, ++$i, 0, "$name $kw->{$key}";
            push @what, ["field $name added", "add field $name"];
        }
    }

    my $path = File::Spec->catfile($cfg{DestPath}, $tic);
    # Any fixed name for the temporary file may belong to a file in DestPath.
    my ($fh, $tmp) = eval { tempfile("$tic.XXXXXX", DIR => $cfg{DestPath}) };
    my $ok = defined $fh
        && binmode($fh)
        && print({$fh} $tic_enc->encode(join '', map { "$_\r\n" } @lines))
        && close($fh);
    my $err = defined $fh ? $! : $@ =~ s/\s+\z//r;
    if ($ok) {
        # tempfile creates the file readable by its owner only.
        my @st = stat $path;
        if (@st) {
            chmod $st[2] & 07777, $tmp;
            utime @st[8, 9], $tmp;
        }
        $ok = rename $tmp, $path;
        $err = $!;
    }
    if ($ok) {
        logmsg('info', join ' and ', map { $_->[0] } @what);
    }
    else {
        logmsg('warning', 'cannot ' . join(' and ', map { $_->[1] } @what) . ": $err");
        close $fh if defined $fh && defined fileno $fh;
        unlink $tmp if defined $tmp;
    }
}

# Returns the reason why a file name from a tic must not be used, or undef.
sub invalid_name {
    my ($name) = @_;
    return 'contains a path separator or drive letter' if $name =~ m{[/\\:]};
    return 'contains control characters' if $name =~ /[\x00-\x1f\x7f]/;
    return 'refers to a directory' if $name eq '.' || $name eq '..';
    return 'refers to a tic' if $name =~ /\.tic\z/i;
    return 'is a reserved device name'
        if $name =~ /^(?:CON|PRN|AUX|NUL|(?:COM|LPT)[0-9\x{B9}\x{B2}\x{B3}]|CONIN\$|CONOUT\$)(?:\.|\z)/i;
    return undef;
}

# Returns a file name as it is compared with others: case folded with
# IgnoreCase, and in one Unicode normalization form, since the same name
# may be stored decomposed (macOS HFS+, for example).
sub name_key {
    my ($name) = @_;
    return NFC($cfg{IgnoreCase} ? fc $name : $name);
}

# Returns a name from a tic as it is compared with names on disk (see
# name_key) and in the file system encoding; or undef, undef and the reason
# why it is not looked for; or nothing for an empty name. A name that cannot
# be represented in the file system encoding cannot be on disk, and a copy
# found by it could not be given that name in DestPath.
sub tic_name {
    my ($name) = @_;
    return unless length $name;
    my $fs_name = eval { encode(locale_fs => $name, Encode::FB_CROAK | Encode::LEAVE_SRC) };
    return (undef, undef, "$name cannot be represented in the file system encoding") unless defined $fs_name;
    return (name_key($name), $fs_name);
}

# Goes through InboundPath and returns [name on disk, name for DestPath] for
# the first regular file that matches the tic among those $want accepts.
# $want gets the name on disk as text (see name_key) and as is, and returns
# the name for DestPath or undef. Unless $why is undef, the reason why the
# first such file does not match is stored in $$why. $$unread is set if such
# a file cannot be read; this is logged. Dies if InboundPath cannot be read.
sub find_file {
    my ($kw, $why, $unread, $want) = @_;

    opendir(my $dh, $cfg{InboundPath})
        or die 'cannot read ' . disp($cfg{InboundPath}) . ": $!\n";
    while (defined(my $e = readdir $dh)) {
        my $text = disp($e);
        my $dest_name = $want->(name_key($text), $e) // next;
        my $path = File::Spec->catfile($cfg{InboundPath}, $e);
        my $regular = is_regular($path);
        if (defined $regular && !$regular) {
            logmsg('debug', "$text is not a regular file, ignoring it");
            next;
        }
        my ($m, $io) = defined $regular ? mismatch($kw, $path, $text) : ("cannot stat $text: $!", 1);
        if (defined $m) {
            $$why //= $m if $why;
            if ($io) {
                logmsg('error', $m);
                $$unread = 1;
            }
            next;
        }
        closedir $dh;
        return [$e, $dest_name];
    }
    closedir $dh;
    return;
}

# Mailers rename a received file when one with the same name already exists:
# file.zip -> file.zip.1 (binkd "postfix" style) or file.zi0, file.z0a
# (binkd "extension" style; a name without a dot is changed the same way
# from its end: readme -> readm0). binkd always renames *.pkt, *.req,
# *.?ic and arcmail (*.mo? and so on) in the part before the extension:
# film.mov -> fil0.mov; any name is accepted renamed like this.
sub is_renamed_copy {
    my ($cand, $name) = @_;

    return 1 if length $cand > length($name) + 1 && substr($cand, 0, length($name) + 1) eq "$name.";

    return 0 if length $cand != length $name;
    my $dot = rindex $name, '.';
    return changed_end($cand, $name, $dot + 1, length $name)
        || ($dot > 0 && changed_end($cand, $name, 0, $dot));
}

# Returns true if $cand differs from $name (of the same length) only in
# letters and digits at the end of the part from $start to $end.
sub changed_end {
    my ($cand, $name, $start, $end) = @_;
    return 0 unless substr($cand, 0, $start) eq substr($name, 0, $start)
        && substr($cand, $end) eq substr($name, $end);
    my $i = $start;
    $i++ while $i < $end && substr($cand, $i, 1) eq substr($name, $i, 1);
    return $i < $end && substr($cand, $i, $end - $i) =~ /^[0-9A-Za-z]+\z/;
}

# Returns the reason why the file does not match the tic and, if the file
# cannot be read, true; or undef. $name is the file name for the reason.
sub mismatch {
    my ($kw, $path, $name) = @_;

    my $crc = $kw->{crc};

    open my $fh, '<:raw', $path or return ("cannot open $name: $!", 1);
    my $size = -s $fh;
    return "$name has size $size, tic says $kw->{size}" if defined $kw->{size} && $kw->{size} != $size;

    my ($buf, $sum, $n) = ('', 0);
    $sum = crc32($buf, $sum) while $n = read $fh, $buf, 65536;
    return ("cannot read $name: $!", 1) unless defined $n;
    close $fh;

    return sprintf '%s has CRC %08X, tic says %08X', $name, $sum, hex $crc if $sum != hex $crc;
    return undef;
}

# Moves [path, name] pairs to $dir, all or none. Nothing is moved if a
# directory with the same name is there, or a file, unless OverwriteExisting
# is set.
sub move_files {
    my ($dir, @files) = @_;

    # move() would put the file into the directory. This is checked first:
    # running again does not help with it.
    if (my ($f) = grep { -d File::Spec->catfile($dir, $_->[1]) } @files) {
        logmsg('error', disp($f->[1]) . ' is a directory in ' . disp($dir) . ', skipping');
        return 0;
    }
    unless ($cfg{OverwriteExisting}) {
        for my $f (@files) {
            if (-e File::Spec->catfile($dir, $f->[1])) {
                logmsg('warning', disp($f->[1]) . ' already exists in ' . disp($dir) . ', skipping');
                $rerun = 1 if $dir eq $cfg{DestPath};
                return 0;
            }
        }
    }
    my @moved;
    for my $f (@files) {
        my ($src, $name) = @$f;
        my $dst = File::Spec->catfile($dir, $name);
        unless (move($src, $dst)) {
            logmsg('error', 'cannot move ' . disp($src) . ' to ' . disp($dst) . ": $!");
            $rerun = 1 if $dir eq $cfg{DestPath};
            # Do not leave a file in DestPath without its tic.
            for my $m (reverse @moved) {
                move($m->[1], $m->[0])
                    or logmsg('error', 'cannot move ' . disp($m->[1]) . " back: $!");
            }
            return 0;
        }
        logmsg('debug', 'moved ' . disp($src) . ' to ' . disp($dst));
        push @moved, [$src, $dst];
    }
    # The file echo processor must not overlook anything in DestPath.
    if ($IS_WIN && $dir eq $cfg{DestPath}) {
        unhide($_->[1]) for @moved;
    }
    return 1;
}

sub delete_file {
    my ($path) = @_;
    if (unlink $path) {
        logmsg('debug', 'deleted ' . disp($path));
        return 1;
    }
    logmsg('error', 'cannot delete ' . disp($path) . ": $!");
    return 0;
}

sub corrupt_tic {
    my ($tic, $why) = @_;
    my $tic_path = File::Spec->catfile($cfg{InboundPath}, $tic);
    my $action = $cfg{CorruptTicAction};

    logmsg('warning', "corrupt ($why), " . ($action eq 'move' ? 'moving to ' . disp($cfg{CorruptTicPath})
        : $action eq 'delete' ? 'deleting' : 'leaving in place'));
    # The tic may have a record.
    if ($action eq 'delete') {
        forget($tic) if delete_file($tic_path);
    }
    elsif ($action eq 'move') {
        forget($tic) if move_files($cfg{CorruptTicPath}, [$tic_path, $tic]);
    }
    return;
}
