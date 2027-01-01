# launchd-run

A wrapper that makes launchd job failures visible. Without it a broken job exits
1 into a log nobody reads — which is how a weekly backup here missed two Sundays
unnoticed.

```text
launchd-run.sh LABEL [--after N] [--kill-after SECONDS] -- command [args...]
```

Runs the command, passes stdout, stderr and the exit code straight through, and
raises a Notification Center banner once the job has failed `N` consecutive
times (default 2), re-raising every run it stays broken and once more when it
recovers. `N` must be a positive integer of at most 9 digits, and the label
must not contain `/` or start with `.`; anything else is a usage error
(exit 64) and the command is not run. Central audit trail in
`~/Library/Logs/launchd-run.log`: every run writes a start line,
`started: launchd-run <version>`, naming the wrapper's own checkout (see
"Releasing"), then an outcome line; per-job counters in
`~/.local/state/launchd-run/<label>/`. Both directories are made if they are
missing. When the audit log cannot be written, the wrapper says so once per
run on stderr (`launchd-run: cannot write the audit log ...`), which launchd
sends to the job's `StandardErrorPath`; the job itself is run and counted as
usual. A counter file that does not hold a
plain decimal number of at most 9 digits reads as 0, so a corrupt one restarts
the streak rather than breaking the wrapper. A counter that cannot be written
at all (say, a root-owned `~/.local/state`) raises a banner on every failure
instead, and one
that cannot be removed gets `0` written over it, which ends the streak and
raises the "Back to normal" banner as usual (the audit line still says
"cannot clear" and adds that the count was reset); if that write fails too,
the streak stands and no recovery is reported. `--kill-after` is
for a command that ignores SIGTERM; see
["A command that ignores SIGTERM"](#a-command-that-ignores-sigterm).

The command runs in the environment the wrapper was started with, whatever
names the wrapper uses inside, except that bash adds `PWD` and sets `SHLVL`,
resets `IFS` and `OPTIND`, and replaces an exported function named like one of
the wrapper's (`note`, `on_stop` and the rest) with its own, and that
`LAUNCHD_RUN_OWN_BANNER`, if it was set, gets another value
([below](#a-job-that-sends-its-own-banner)). It is looked up on
`PATH` like any program, so a command called `note` or `main` is the program,
not one of the wrapper's functions. A job that has no `HOME` (a LaunchDaemon
without `UserName`) gets no bookkeeping: the wrapper prints one warning line on
stderr and runs the command directly, with no audit line, no counter and no
banner, and exits with the command's status. An empty `HOME` counts as none.
Without `HOME` the command replaces the wrapper and gets launchd's signals
itself (a SIGHUP, SIGINT or SIGTERM that came before then ends the wrapper with
128 plus the signal, and the command is not run), so the sections on signals
below, `--kill-after` and the notes on process groups do not apply to it.
Banners need a login session as well, so a job outside one never raises them.

The audit line `alert sent` means only that `osascript` exited 0. The wrapper
cannot tell that from a banner that was shown, and notifications turned off for
Script Editor or a Focus mode may leave a failing job unseen. The audit log is
the record to check; `alert FAILED` there means `osascript` exited non-zero.

## Install

The wrapper requires macOS 12.3 or later because it calls
`/usr/bin/readlink -f`. The version helper follows links one at a time
with plain `readlink`.

```sh
./install.sh
```

`./install.sh --check` writes nothing. It exits 0 when the wrapper is already
installed and an install would change nothing; otherwise it prints what differs
and exits 1. What it compares is the link in `~/.local/bin`, which must point
at this checkout's `launchd-run.sh`, and it needs that file to be readable and
executable and `lib/version.sh` to be readable. An edit or a `git pull` in the
checkout is live through the link, so it is not a difference. If a file is
missing from the checkout, restore it there: an install only makes the link.
Any other argument is refused with a usage line and exit 2, and nothing is
installed.

Then put the wrapper in front of a job's existing `ProgramArguments`:

```text
[ ~/.local/bin/launchd-run.sh, com.example.job, --after, 2, --, /bin/bash, ~/bin/job.sh ]
```

and `launchctl bootout` + `bootstrap` that agent. Daily jobs suit `--after 2`
(one flaky network night is not news); weekly ones suit `--after 1`, since a
missed weekly run is already a fortnight of drift by the time it happens twice.

## Exit 75 is deferred, not a failure

A job that exits 75 (`EX_TEMPFAIL`, from `sysexits.h`) is saying it chose not
to run now, for example on battery or with no network. The wrapper logs
`deferred (Ns)`, neither `ok` nor `FAILED`, raises no banner, and, like a stop,
neither raises the counter nor clears an existing streak. The exit code is
passed on. jobs-health counts only `ok` lines as runs, so a job deferred
past its stale limit is still reported (launchd-jobs#339).

## A job that sends its own banner

The wrapper's banner says only that a job failed, in the same words every time.
A job that can say more (which of its checks failed, and that it is a new
problem) may take the banner over, one run at a time. Its plist asks for that
with `LAUNCHD_RUN_OWN_BANNER` set to `1` in `EnvironmentVariables`. The wrapper
then gives the job the path of a file in that variable, and in a run that fails
the job

1. sends its own banner, or decides that there is nothing new to tell;
2. makes that file. The content does not matter. This should be the last thing
   it does, since a crash after it gets no banner from the wrapper;
3. exits with its real status.

```bash
if my_banner && [[ "${LAUNCHD_RUN_OWN_BANNER:-}" == /* ]]; then
  : >"${LAUNCHD_RUN_OWN_BANNER}"
fi
exit 1
```

For that run the wrapper leaves out its "Job failing" banner and logs
`alert left to the job` instead. All else stays: the `FAILED exit N` line, the
count, and "Back to normal" on the next success once the count had reached
`--after`, even if the wrapper itself had raised no banner. The banner for a
count that cannot be saved also still comes, as the job does not know of that.

When in doubt the banner comes: if the job dies before step 2, cannot make the
file, or never asked. The path holds the wrapper's pid, so two runs of one label
cannot answer for each other, and what a killed run left there is removed before
the next run with that pid; if it cannot be removed, the variable is unset. A
wrapper older than this feature, or one without a `HOME`, leaves the `1` as it
is. That is why the job has to check for a path; under an older wrapper both
banners come.

## Signals are not failures

A stop is recognised by the wrapper itself being signalled (SIGHUP, SIGINT or
SIGTERM: a logout, a `launchctl kill` or `kickstart -k`, a `KeepAlive`
restart), whatever exit code the job then returns. A stop is recorded and
ignored: it neither raises the counter nor clears an existing streak.

The exit code alone never marks a stop. A job that dies of SIGKILL or SIGTERM
(137, 143) while the wrapper was not signalled was killed by something else
(memory pressure, its own `timeout -s KILL`, a manual `kill -9`), and counts as
a failure. Crash signals (134 SIGABRT, 138 SIGBUS, 139 SIGSEGV) also count, and
the wrapper then dies of the same signal rather than exiting with the code, so
launchd still sees a crash and `KeepAlive`'s `Crashed` key works.

This matters for `KeepAlive` servers, which exit by signal in normal use.
Without it, two ordinary restarts look identical to two crashes.

launchd stops a job by signalling its main process, which with the wrapper in
front is the wrapper itself. The wrapper traps SIGHUP, SIGINT and SIGTERM,
forwards SIGTERM to the command, waits for it to exit and then logs the stop
(`stopped by signal`), so a `launchctl kickstart -k` leaves one audit line,
provided the command exits on SIGTERM (the next section covers one that does
not). The wrapper signals the command it started and nothing else. That
command's own children are left to launchd, which sends SIGTERM to whatever
remains in the process group once the wrapper has exited (`man launchd.plist`,
under `AbandonProcessGroup`; on macOS 27.0.1 it was seen after launchd killed
the wrapper, [#24](https://github.com/JJBalisan/launchd-run/issues/24)). That
sweep does not happen when the plist sets `AbandonProcessGroup` or when the
wrapper is run by hand, and a child that ignores SIGTERM survives it.
`--kill-after` bounds the wait when the command itself is slow to exit. A
command that handles SIGTERM is logged as stopped
whatever code it exits with, 0 or 1 included. Further SIGHUP, SIGINT or
SIGTERM during the shutdown are forwarded as SIGTERM again; the wrapper logs
and exits only once the command has exited, with the command's own status.
The traps are the first statement of the script, so a stop at any point after
it is recorded; the first ones only note it, and `main` takes it over once its
own traps are in. The traps are in place before the command is forked. A stop
the wrapper has seen by the time it forks the command means the command is
never run (the forked process checks for it before it execs the command): the
wrapper logs
`stopped by signal before the job started - not counted`, leaves the counter
alone and exits with 128 plus the signal number. A stop after the fork is
forwarded as SIGTERM, which reaches the command whether or not it has been
exec'd yet, and is logged as any other stop. (If it lands in the first instant
after the fork, bash 3.2 prints two `run_pending_traps` warnings on the
command's stderr as it passes the SIGTERM on.)

A stop is not acted on at once. bash runs a trap only between commands, and
while the command runs the wrapper looks for it once a second (`kill -0`, then
`/bin/sleep 1`), so a stop is forwarded, and a `--kill-after` deadline
started, when the current sleep ends: up to a second after the stop lands. A
stop that lands while the wrapper is still starting up is held the same way and
treated as one before the fork. Only one in the first instant, before the
script's first statement has run, takes bash's default action and kills the
wrapper with no audit line.

The wrapper polls rather than wait with bash's `wait` builtin
([#52](https://github.com/JJBalisan/launchd-run/issues/52)). Under
`/bin/bash` 3.2 a trapped signal that arrives as `wait` reports a command
killed by a signal (SIGKILL, or a crash such as SIGSEGV) jumps out of the
report and can leave a lock on stderr or the one-time set-up of
`strsignal()` taken: the shell then hangs or aborts ("BUG IN CLIENT OF
LIBPLATFORM: Trying to recursively lock an os_once_t"), or loses the
command's status. A short script with one trap, a background command, two
`wait`s and a command substitution hung or crashed in 9 of 200 such runs
under `/bin/bash` 3.2 and in none of 200 under bash 5.3. The wrapper reads
the command's status with one `wait` only once the command has gone, with
every stop signal ignored by then. The cost is the second of delay above,
one `/bin/sleep` a second for the life of the command, and up to a second
between the command's exit and the wrapper's (a command that exits at once
is logged as `ok (1s)`). With the old `wait`
loop, 8 stops in 2,000 runs were lost and the wrapper died in 3 (twice of
SIGSEGV inside bash's signal handling, once of SIGKILL), leaving the command
running as an orphan with only the start line logged (seen for 2 of them;
not recorded for the third); those runs have not been repeated with polling.

Other signals sent to the wrapper do not end it either:

- SIGUSR1, SIGUSR2 and SIGALRM are passed on to the command as themselves, and
  the wrapper keeps waiting. One that arrives before the command has set its
  own handler, the instant between the fork and the exec included, gets its
  default action, as it would without the wrapper: for these three that ends
  the command, and the run counts as a failure.
- SIGPIPE is ignored by the wrapper (the command keeps its default).
- SIGQUIT is ignored by the wrapper, as it is by the command (below).
- SIGSTOP cannot be trapped: it pauses only the wrapper, not the command, and
  the wrapper carries on when it is continued.

One side effect: the command runs as a background job of the wrapper, so it
starts with SIGINT and SIGQUIT ignored.

## A command that ignores SIGTERM

To stop a job, launchd sends SIGTERM to its main process and, if that process
is still there `ExitTimeOut` seconds later, SIGKILL. With the wrapper in front,
both land on the wrapper. It forwards the SIGTERM, but a SIGKILL cannot be
trapped: when the command ignores SIGTERM, the wrapper is killed while it is
still waiting, the command lives on as an orphan that launchd no longer knows
about, and the audit log holds a start line with no outcome. launchd's sweep of
the process group afterwards sends only one more SIGTERM (seen on macOS 27.0.1,
[#24](https://github.com/JJBalisan/launchd-run/issues/24)).

`--kill-after SECONDS` gives the wrapper a deadline of its own. If the command
is still running `SECONDS` seconds after the wrapper forwarded SIGTERM, the
wrapper sends it SIGKILL (never sooner, and about a second later at the most),
reaps it, logs

```text
stopped by signal, SIGKILL after 15s (exit 137, 86400s) - not counted
```

and exits 137. Like any other stop, this neither raises the counter nor clears
a streak. A command that exits before the deadline is left alone and logged as
an ordinary stop. Without the option nothing changes: the wrapper waits for the
command for as long as it takes.

```text
[ ~/.local/bin/launchd-run.sh, com.example.server, --kill-after, 15, --,
  ~/bin/server ]
```

goes with `<key>ExitTimeOut</key><integer>20</integer>` in the same plist.

- `SECONDS` is a positive integer of at most 9 digits; anything else is a
  usage error (exit 64) and the command is not run.
- It must be below the plist's `ExitTimeOut` by a few seconds: the stop is
  seen up to a second after it lands, the SIGKILL can land a little over a
  second after `SECONDS` (the wrapper's clock ticks in whole seconds and it
  looks ten times a second), and the wrapper then needs a moment to reap the
  command and write its line. At or above `ExitTimeOut` the
  option does nothing, because launchd kills the wrapper first.
- Set `ExitTimeOut` in the plist rather than relying on the default, which
  `man launchd.plist` only calls "system-defined". The wrapper cannot read the
  plist, which is why it is told the number.
- The SIGKILL goes to the command's own pid, as the forwarded SIGTERM does.
  Processes the command started are not signalled
  ([#44](https://github.com/JJBalisan/launchd-run/issues/44)).
- The deadline starts when the wrapper first sees the stop, up to a second
  after it lands, and is not restarted by later signals.

## Log rotation

The wrapper trims `~/Library/Logs/launchd-run.log` itself. Once the file passes
16 MB (16,777,216 bytes; about 200,000 lines, some two years at the usual rate
of 84 bytes a line and 270 lines a day, measured on a live log in November
2026) it keeps the last 100,000 lines, about a year: the trimmed copy is
written beside the log and renamed over it, and the trim is noted in the log.
If those lines are long enough (over about 167 bytes each) that they still
pass 16 MB, it keeps the last 8 MB (8,388,608 bytes) instead, from the first
line break, so the next run does not trim again. A single line longer than
that keeps its last 8 MB, cut, and the note says so.
A line another job appends during that rename can be lost, which is accepted
for an audit trail of this kind. A trim that fails (a `~/Library/Logs` the
wrapper cannot write to) is noted in the log and tried again on the next run.
Nothing in `/etc/newsyslog.d` is needed.

## Releasing

`install.sh` symlinks the wrapper into this checkout, so deploying is
`git pull` here and a release is just a name for what is deployed. Each
start line shows the checkout version from `git describe --tags --long --always`.
For example, `v1.0.0-0-g<sha>` marks a release and `v1.0.0-3-g<sha>` is three
commits later. Before the first tag, the version is the abbreviated commit ID.

`lib/version.sh` checks `git status` separately and appends `-dirty` for
changes to tracked files. Both Git commands run with optional locks off
to keep the index unchanged. If Git cannot describe the checkout or check
its status, the version is `unknown`. This can happen if the wrapper was
copied out of the repository. `./install.sh` prints the version it installs.

1. Move the `[Unreleased]` entries in `CHANGELOG.md` under a new
   `[X.Y.Z] - date` heading and update the compare links at the bottom.
2. Merge to `main`, pull, then tag the merge commit and push the tag over
   SSH (the https remote pushes only through the gh credential helper):

   ```bash
   git tag -a vX.Y.Z -m vX.Y.Z \
     && git push git@github.com:JJBalisan/launchd-run.git vX.Y.Z
   ```

3. The next run of any wrapped job starts with
   `started: launchd-run vX.Y.Z-0-g<sha>` in the audit log.

MAJOR when the wrapper changes what it counts, when it alerts or where it
writes, MINOR for a new flag or behaviour, PATCH for a fix.

## Why a wrapper rather than a line in each script

The jobs it guards are written in different languages and live in different
places — a git clone, a cloud mount, another repo. Wrapping at the plist level
guards all of them without editing a single working script, and it catches
non-zero exits uniformly.

Its blind spot is the job that exits 0 having done nothing. No wrapper can see
that; the job itself has to notice. Two jobs in
[launchd-jobs](https://github.com/JJBalisan/launchd-jobs) do:
`miniflux-healthcheck` fails when no feed has been polled for 3 h even though
the health endpoint answers, and `spicetify-autoupgrade` compares the
`spicetify` on PATH with the version Homebrew installed, so a shadowed binary
is not taken for an up-to-date one.

## Do not wrap a job that drives the GUI

macOS attributes Automation permission (`tell application "System Events" …`) to
the process launchd started. Inserting this wrapper changes that process from,
say, `python3` to `bash`, so the existing grant no longer applies and the job
blocks on a permission prompt that a background agent cannot show. A
wallpaper-setting job here hung exactly this way.

`display notification` is a *different* permission class and is unaffected —
this wrapper's own banners work fine from the same bash context.

A job that signals its own process group is also affected. `kill 0` (or
`kill -TERM 0`) reaches the wrapper, which shares the job's group: it takes
the SIGTERM as a stop, logs `stopped by signal ... - not counted`, exits with
the job's status, and neither counts the run nor raises a banner, so a run
that then fails goes uncounted. `kill -- -$$` signals nothing under the
wrapper (when it has a `HOME`): the job does not lead a group, so `kill` fails with "No such
process", and the job's own children are not signalled either.

Other privacy grants are attributed the same way as Automation, to the
process launchd started, so a job that relies on Full Disk Access (or another
grant) made to its own binary should expect to lose it once wrapped: grant
`/bin/bash` instead, or leave the job unwrapped. This was not tested here.

A `pgrep -f` single-instance guard inside the job is not fooled by the
wrapper, although the wrapper's command line holds the job's: macOS `pgrep`
leaves out its own ancestors unless given `-a`. A guard run from anywhere
else (another job asking whether this one is running) does match the wrapper
as well as the job.

A job that checks in with launchd for `MachServices` or `Sockets` should not
be wrapped: launchd ties those to the process it started, which would be the
wrapper. This was not tested here either.
