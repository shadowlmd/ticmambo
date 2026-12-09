# TicMambo

> Mambo is a title given to the most respected and knowledgeable women in
> the Voodoo religion.
>
> — Rue Allyn, *The Creole Duchess*

TicMambo is a pre-processor for Fidonet file echo inbound. It checks each
incoming TIC file ([FTS-5006](http://ftsc.org/docs/fts-5006.001),
[FSC-0087](http://ftsc.org/docs/fsc-0087.001)) against the file it
describes. Only pairs that really match go on to the file echo
processor.

## Why

Sometimes several tics arrive for the same file. Many file echo processors
check the file against the first tic they find, and if the size or CRC
doesn't match, the tic is rejected as bad: renamed or moved to a bad tics
directory. Often the file goes with it, and the remaining tics, including
the one that matches, end up rejected as well.

TicMambo looks at every tic on its own and moves a file only together with
a tic that matches it. Tics that don't match yet wait for their file, so
the file echo processor only gets pairs that are already known to be good.

## How it works

TicMambo handles every `*.tic` file in `InboundPath`:

1. **Hidden tic** (Windows). A tic with the hidden attribute may still be
   being received, so it is skipped for `WaitForHiddenTicDays` days from
   the run that first found it hidden.
2. **Corrupt tic.** The tic is larger than `MaxTicSize`, is not valid in
   `TicCharset`, contains NUL characters, has none of `File`, `Lfile` and
   `Fullname`, has no `Crc`, has a `Size` that is not a decimal number or a
   `Crc` that is not a hexadecimal number of up to 8 digits, or names a
   file with a path, a drive letter, control characters, `.`, `..`, a
   device name such as `CON` or `NUL`, or another tic. Such a tic is moved
   to `CorruptTicPath`, deleted, or left in place, depending on
   `CorruptTicAction`.
3. **Looking for the file.** The file is looked for by `Lfile` (or
   `Fullname`), then by `File`. Copies that the mailer renamed because a
   file with the same name already existed are found too, in all binkd
   styles: `file.zip.1`, `file.zi0`, `fil0.zip`. The copies of `Lfile` are
   looked for before `File`.
4. **Match.** A file matches if its CRC-32 equals `Crc` and, when the tic has
   a `Size`, its size equals `Size`. The first matching file is moved to
   `DestPath` together with the tic, and a renamed copy gets the name from
   the tic. If a file or tic with the same name is already in `DestPath`,
   the pair is left for the next run (see `OverwriteExisting`). A pair is
   never split.
5. **No match.** A tic without a matching file waits `WaitForFileDays` days
   from the run that first found it without one, then it is moved to
   `DestPath` alone or deleted (see `DeleteOrphanTics`). The wait is logged
   when it starts and when it ends. Files that don't match are never
   touched. When each tic started waiting is kept in an SQLite database
   (`DatabaseFile`).

Nothing in `DestPath` is left hidden: the hidden attribute is cleared on
every file and tic moved there.

Tics are not modified unless `FixShortName` or `AddFullname` is set: they
adapt tics to file echo processors that don't understand `Lfile`.

## Requirements

Perl 5.16 or later with the following modules:

- `Encode`, `Compress::Zlib`, `Cwd`, `File::Copy`, `File::Spec`,
  `File::Temp`, `FindBin`, `POSIX`, `Unicode::Normalize` (part of standard
  Perl);
- `Encode::Locale`;
- `DBI` and `DBD::SQLite`;
- `Time::Duration`;
- `Win32` and `Win32::File` (Windows only).

Strawberry Perl includes all of them but `Time::Duration`, which can be
installed with `cpanm Time::Duration`. On Linux, the others are usually
available as distribution packages (for example `libencode-locale-perl`,
`libdbd-sqlite3-perl` and `libtime-duration-perl` on Debian and Ubuntu).

## Usage

```
perl ticmambo.pl [config]
```

Without an argument, `ticmambo.cfg` next to the script is used. Copy
[ticmambo.cfg.sample](ticmambo.cfg.sample), adjust the paths, and set
`DestPath` as the inbound in your file echo processor's config.

Run TicMambo right before the file echo processor, for example from the
same script or scheduler job. Two copies with the same `DatabaseFile` never
run at the same time: the second one waits for the first for up to 30
seconds, then exits with an error without touching anything.

The exit code is 0 after a normal run, 1 on an error, and 2 in the cases
described below. Problems with individual tics and files are logged and do
not stop the run.

The exit code is 2 if a tic that may be good was left in `InboundPath`
because a file or tic with the same name is already in `DestPath`, or
because of an error that may be temporary (a tic, a file or `InboundPath`
could not be read, or a move to `DestPath` failed). Run TicMambo again after
the file echo processor has emptied `DestPath`. Limit the number of such
reruns: if the cause does not go away, TicMambo returns 2 every time.

## Configuration

All keywords are described in [ticmambo.cfg.sample](ticmambo.cfg.sample).
Only `InboundPath`, `DestPath` and, with the default `CorruptTicAction Move`,
`CorruptTicPath` are required. `DestPath` and `CorruptTicPath` must be
different from `InboundPath` and from each other.

## Logging

Messages go to `LogFile` (UTF-8) or, if it is not set, to stderr. `LogLevel`
selects how much is logged: `error`, `warning`, `info` (default) or `debug`.

## Tests

```
prove t
```

Tests that need Windows or Unix are skipped on other systems.

## License

TicMambo is free software under the [WTFPL](http://www.wtfpl.net/), version 2.
See [COPYING](COPYING).
