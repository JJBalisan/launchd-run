#!/bin/bash
#
# Wrap a launchd job so its failures are visible.
#
#   launchd-run.sh LABEL [--after N] [--kill-after SECONDS] -- command [args...]
#
# Runs the command, passes its stdout/stderr and exit code straight through, and
# raises a Notification Center banner once it has failed N consecutive times
# (default 2), re-raising every run it stays broken and once more on recovery.
#
# Under launchd the wrapper is the job's main process, so a stop (launchctl
# kill, bootout, logout, a KeepAlive restart) signals the wrapper, not the
# command. SIGHUP, SIGINT and SIGTERM are therefore forwarded to the command
# as SIGTERM, and the stop is logged once the command has exited, however many
# more arrive meanwhile. SIGUSR1, SIGUSR2 and SIGALRM are forwarded as
# themselves, and SIGPIPE and SIGQUIT are ignored: none of them ends the
# wrapper and orphans the command. SIGSTOP cannot be trapped.
#
# launchd's SIGKILL, ExitTimeOut seconds after its SIGTERM, also lands on the
# wrapper alone and cannot be trapped: a command that ignores SIGTERM would
# outlive the wrapper as an orphan with no outcome logged. With --kill-after
# the wrapper sends the command SIGKILL itself that many seconds after
# forwarding SIGTERM. Set it a few seconds below the plist's ExitTimeOut.
#
# Why a wrapper and not a line in each script: the jobs it guards are written in
# different languages and live in different places (a git clone, a cloud mount,
# another repo). Wrapping at the plist level guards all of them without editing
# a single working script.
#
# A job that knows better than "exit 1" what to tell can send its own banner,
# or decide that there is nothing new to tell. Its plist sets
# LAUNCHD_RUN_OWN_BANNER=1, the wrapper puts the path of a file in its place,
# and a job that makes that file gets no "Job failing" banner for that run.
# Nothing else changes, and a job that never makes it, or cannot, gets the
# banner. Why this way: an exit status of its own would hide the real one; a
# flag alone would silence a job that dies before it has told anyone, and is a
# usage error, so no run at all, under an older wrapper; and a variable that
# every job got would change the environment of those that never asked.

# The stop traps are the first statement, so a stop at any later point is
# recorded and never takes bash's default action, which would kill the wrapper
# with no audit line. Nothing is defined yet, so the handlers only note the
# signal number in element 1 of an array that main reads once its own traps
# are in (main's `local stopped` would shadow a plain global). An array element
# because an inherited environment variable of this name can only be element 0,
# so it never reads as a stop; it is among the names saved below. USR1, USR2
# and ALRM are swallowed until the job exists, as main's traps do.
trap 'launchd_run_early_stop[1]=15' TERM
trap 'launchd_run_early_stop[1]=2' INT
trap 'launchd_run_early_stop[1]=1' HUP
trap : USR1 USR2 ALRM

# The job gets the environment the wrapper was started with, but for what
# bash itself changes (it adds PWD, sets SHLVL, resets IFS and OPTIND, and an
# exported function named like one of the wrapper's is the wrapper's; see the
# README). The wrapper assigns many names of its own, and one the caller also
# exported would reach the job with the wrapper's value, so the caller's
# values of them are taken here, before the first assignment, and put back by
# exec_job. Only names the caller set are put back: an unset one stays unset.
# Keep the list in step with every global and every local of main
# (tests/lr_env_s3_boundary.sh checks). The two names used to do this are put
# back too, read before they are first assigned.
# shellcheck disable=SC2128  # Read as the caller's scalar, before the array.
launchd_run_job_env=(/usr/bin/env --
  ${launchd_run_job_env+"launchd_run_job_env=${launchd_run_job_env}"}
  ${launchd_run_name+"launchd_run_name=${launchd_run_name}"})
for launchd_run_name in REPO_ROOT LIB LABEL AUDIT EX_USAGE AUDIT_MAX_BYTES \
  AUDIT_KEEP_LINES AUDIT_WARNED alert_after kill_after state fails_file prev \
  fails started pid stopped code elapsed sig killed woke deadline_done \
  stop_pid told next_wait own_banner left BASH_REMATCH launchd_run_early_stop; do
  if [[ -n "${!launchd_run_name+x}" ]]; then
    launchd_run_job_env+=("${launchd_run_name}=${!launchd_run_name}")
  fi
done
# bash always sets SHELLOPTS, and exports it only when the caller did; then
# set -uo pipefail below would add nounset:pipefail to the job's copy (#63).
# So it is read before that, and only when exported.
launchd_run_name="$(declare -p SHELLOPTS)"
launchd_run_name="${launchd_run_name#declare -}"
if [[ "${launchd_run_name%% *}" == *x* ]]; then
  launchd_run_job_env+=("SHELLOPTS=${SHELLOPTS}")
fi
unset launchd_run_name

set -uo pipefail

# Names the checkout this run comes from, resolved through the installed
# symlink; "unknown" if the wrapper was copied out of the repo. Sourced
# before anything else so $0 still resolves. The lib is tested first: bash
# 3.2 exits on a `.` it cannot read, even after `||`, in POSIX mode (a
# POSIXLY_CORRECT in the job's environment), so the fallback would never run.
# A lib that is readable but fails to source logs "broken" and the job still
# runs: one bad lib must not stop every wrapped job (PR #103).
LIB="$(dirname "$(/usr/bin/readlink -f "$0")")/lib/version.sh"
if [[ -r "${LIB}" ]]; then
  # shellcheck source=lib/version.sh
  . "${LIB}" || repo_version() { printf 'broken\n'; }
else
  repo_version() { printf '%s\n' "${REPO_VERSION:-unknown}"; }
fi

# Exit status for a malformed command line (EX_USAGE in sysexits.h).
readonly EX_USAGE=64

# The audit log is trimmed to its last AUDIT_KEEP_LINES lines once it passes
# AUDIT_MAX_BYTES. At about 84 bytes a line and 270 lines a day (measured on a
# live log, November 2026) 16 MB is about 200,000 lines, two years of use, and
# the 100,000 lines kept cover about one year.
readonly AUDIT_MAX_BYTES=16777216
readonly AUDIT_KEEP_LINES=100000

# Set once the arguments are parsed; read by note() and notify().
LABEL=''
AUDIT=''
AUDIT_WARNED=''

#######################################
# Replaces the calling process with the job, in the caller's environment.
# The program is found on PATH by env, never among the wrapper's functions.
# env reads any argument with an "=" as an assignment, so such a command
# goes through a bash that execs it instead.
# Globals:
#   launchd_run_job_env
# Arguments:
#   The command and its arguments.
#######################################
exec_job() {
  if [[ "$1" == *=* ]]; then
    exec "${launchd_run_job_env[@]}" /bin/bash -c 'exec "$@"' launchd-run "$@"
  fi
  exec "${launchd_run_job_env[@]}" "$@"
}

#######################################
# Reports a malformed command line on stderr and exits with EX_USAGE.
# Arguments:
#   The complaint.
#######################################
usage_error() {
  echo "launchd-run: $*" >&2
  echo 'usage: launchd-run.sh LABEL [--after N] [--kill-after SECONDS]' \
    '-- cmd...' >&2
  exit "${EX_USAGE}"
}

#######################################
# Appends one timestamped line to the central audit log. A log that cannot
# be written is reported once per run, as one line of the wrapper's own on
# stderr (which launchd sends to the job's StandardErrorPath), never as
# bash's own error for each line.
# Globals:
#   LABEL
#   AUDIT
#   AUDIT_WARNED (set once the failure has been reported)
# Arguments:
#   Message words, joined with spaces.
#######################################
note() {
  if ! { printf '%s  %-38s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" \
    "${LABEL}" "$*" >>"${AUDIT}"; } 2>/dev/null \
    && [[ -z "${AUDIT_WARNED}" ]]; then
    AUDIT_WARNED=1
    echo "launchd-run: cannot write the audit log ${AUDIT};" \
      'this run is not logged' >&2
  fi
  return 0
}

#######################################
# Trims the audit log to its last AUDIT_KEEP_LINES lines (or fewer, by
# bytes, see audit_tail) once it has grown past AUDIT_MAX_BYTES. The trimmed copy is written beside the log and renamed
# over it, so a reader never sees a torn file; a line another job appends
# during the rename can be lost, which is accepted. The trim is noted in the
# log so the gap is explained, and so is a trim that fails (a Logs directory
# that cannot be written to): its errors stay off the job's stderr.
# Globals:
#   AUDIT
#######################################
rotate_audit() {
  local size tmp kept
  size="$(/usr/bin/stat -f%z "${AUDIT}" 2>/dev/null)" || return 0
  ((size > AUDIT_MAX_BYTES)) || return 0
  tmp="${AUDIT}.$$"
  if kept="$(audit_tail "${tmp}" 2>/dev/null)" \
    && /bin/mv -f "${tmp}" "${AUDIT}" 2>/dev/null; then
    note "audit log trimmed to ${kept}"
  else
    rm -f "${tmp}" "${tmp}.b" 2>/dev/null
    note "audit log past ${AUDIT_MAX_BYTES} bytes and cannot be trimmed"
  fi
}

#######################################
# Writes the part of the audit log a trim keeps to a file and prints what
# it kept. That is the last AUDIT_KEEP_LINES lines, unless those still pass
# AUDIT_MAX_BYTES (lines over about 167 bytes): then the last half of
# AUDIT_MAX_BYTES, less the line the byte cut lands in, so the next run
# does not trim again (#68). A cut that lands on a line break drops one
# whole line too. If that would leave nothing (one line longer than the
# half), the raw last half is kept, its first line cut, and the note says so.
# Globals:
#   AUDIT
# Arguments:
#   The file to write.
# Outputs:
#   What was kept, for the trim note.
#######################################
audit_tail() {
  local out="$1" half=$((AUDIT_MAX_BYTES / 2)) size
  tail -n "${AUDIT_KEEP_LINES}" "${AUDIT}" >"${out}" || return 1
  size="$(/usr/bin/stat -f%z "${out}")" || return 1
  if ((size <= AUDIT_MAX_BYTES)); then
    echo "the last ${AUDIT_KEEP_LINES} lines"
    return 0
  fi
  tail -c "${half}" "${out}" | tail -n +2 >"${out}.b" || return 1
  if [ -s "${out}.b" ]; then
    /bin/mv -f "${out}.b" "${out}" || return 1
    echo "at most the last ${half} bytes, from a line break"
    return 0
  fi
  # One line longer than half: keep its tail rather than nothing.
  tail -c "${half}" "${out}" >"${out}.b" \
    && /bin/mv -f "${out}.b" "${out}" || return 1
  echo "the last ${half} bytes, its first line cut"
}

#######################################
# Raises a Notification Center banner and records the outcome in the audit log.
# Banners are attributed to Script Editor. The text reaches AppleScript as
# argv rather than being spliced into the source, so any characters are fine.
# Globals:
#   LABEL
# Arguments:
#   Subtitle, then the banner text.
#######################################
notify() {
  local subtitle="$1"
  local text="$2"
  if osascript -e 'on run argv' \
    -e 'set {msg, ttl, sub} to argv' \
    -e 'display notification msg with title ttl subtitle sub' \
    -e 'end run' -- "${text}" "launchd: ${LABEL}" "${subtitle}" \
    >/dev/null 2>&1; then
    note "alert sent: ${subtitle} - ${text}"
  else
    note "alert FAILED to send (osascript)"
  fi
}

#######################################
# Sends a signal to the job, if it has been started. Called from the traps.
# Globals:
#   pid (main's, empty until the job is forked)
# Arguments:
#   The signal name.
#######################################
# shellcheck disable=SC2329 # invoked from the traps in main
forward_signal() {
  [[ -n "${pid}" ]] && kill -s "$1" "${pid}" 2>/dev/null
  return 0
}

#######################################
# Records a stop and forwards it to the job as SIGTERM, if the job has been
# started. Called from the traps.
# Globals:
#   stopped, stop_pid, told (main's, set); pid (main's, read)
# Arguments:
#   The signal number.
#######################################
# shellcheck disable=SC2329 # invoked from the traps in main
on_stop() {
  # A first stop whose trap runs after the job has already gone, as it can
  # while the wrapper sleeps between polls, did not stop this run: the job
  # ended on its own and its outcome stands (#52). A later stop, after one
  # was forwarded, leaves the recorded stop as it is.
  if [[ -n "${pid}" && -z "${stopped}" ]] && ! kill -0 "${pid}" 2>/dev/null; then
    return 0
  fi
  # $! names the job only once it has been forked, so it tells which side of
  # the fork the first stop reached the wrapper on.
  if [[ -z "${stopped}" ]]; then
    # Until a job has been forked, bash 3.2 rejects $! under set -u even
    # with a default. -u is turned back on only by the call that turned it
    # off, so a second stop landing in between cannot turn it on early and
    # leave this call reading $! under it (#66).
    case $- in
      *u*)
        set +u
        stop_pid="$!"
        set -u
        ;;
      *) stop_pid="$!" ;;
    esac
  fi
  stopped="$1"
  if [[ -n "${pid}" ]]; then
    kill -s TERM "${pid}" 2>/dev/null
    told=1
  fi
  return 0
}

#######################################
# Enforces --kill-after on a job that has been sent SIGTERM: returns once the
# job has exited, or sends it SIGKILL when the deadline passes first. The
# deadline is read off SECONDS, bash's clock, not counted in polls, so it
# holds on a loaded machine. SECONDS ticks in whole seconds, so one tick more
# than asked is waited for: the job gets its full time, never less, and up to
# a second more, plus one poll. The caller reaps the job, under the same
# stderr redirect as this call: bash reports a job killed by a signal on
# stderr at whichever command it runs next after the job has died.
# Globals:
#   SECONDS (restarted from zero)
# Arguments:
#   The job's pid, then the deadline in whole seconds (at most 9 digits, so
#   the sum below cannot wrap).
# Returns:
#   0 if the job was sent SIGKILL, 1 if it exited in time.
#######################################
kill_at_deadline() {
  local job="$1"
  local deadline=$(($2 + 1))
  # Counted from zero, not added to SECONDS as it stands: a SECONDS inherited
  # from the environment can be large enough to wrap the sum round to the
  # past, and the job would be killed the moment it is stopped.
  SECONDS=0
  while kill -0 "${job}"; do
    if ((SECONDS >= deadline)); then
      # From here no trapped signal may interrupt the reap: one that lands
      # just after a job dies of a signal has hung bash 3.2 (issue #52). The
      # job is being killed, so there is nothing left to forward.
      trap '' HUP INT TERM USR1 USR2 ALRM
      kill -KILL "${job}" || return 1
      return 0
    fi
    /bin/sleep 0.1
  done
  return 1
} 2>/dev/null

#######################################
# Parses the command line, runs the job and updates its failure streak.
# Globals:
#   LABEL, AUDIT (set here, then read-only)
# Arguments:
#   LABEL [--after N] [--kill-after SECONDS] -- command [args...]
# Outputs:
#   The job's own stdout and stderr; usage errors on stderr.
# Returns:
#   Exits with the job's status, or EX_USAGE on a malformed command line.
#######################################
main() {
  local alert_after=2 kill_after=''
  local state fails_file prev fails started pid='' stopped='' code elapsed sig
  local killed='' deadline_done='' stop_pid='' told='' own_banner='' left=''

  LABEL="${1:-}"
  shift
  if [[ -z "${LABEL}" ]]; then
    usage_error 'no label given'
  fi
  # The label names the state directory, so it must be one path component that
  # is not hidden: a "/" would reach outside the state tree, and a leading "."
  # makes "." and ".." (the state tree itself, or its parent).
  if [[ "${LABEL}" == */* || "${LABEL}" == .* ]]; then
    usage_error "label must not contain '/' or start with '.', got '${LABEL}'"
  fi
  readonly LABEL

  while (($# > 0)); do
    case "$1" in
      --after)
        alert_after="${2:-}"
        if [[ ! "${alert_after}" =~ ^[1-9][0-9]*$ ]]; then
          usage_error "--after needs a positive integer, got '${alert_after}'"
        fi
        # Longer than this and the counter arithmetic could wrap round.
        if ((${#alert_after} > 9)); then
          usage_error "--after takes at most 9 digits, got '${alert_after}'"
        fi
        shift 2
        ;;
      --kill-after)
        kill_after="${2:-}"
        if [[ ! "${kill_after}" =~ ^[1-9][0-9]*$ ]]; then
          usage_error \
            "--kill-after needs a positive integer, got '${kill_after}'"
        fi
        # Longer than this and the deadline sum could wrap round to the
        # past, which would kill the job the moment it is stopped.
        if ((${#kill_after} > 9)); then
          usage_error \
            "--kill-after takes at most 9 digits, got '${kill_after}'"
        fi
        shift 2
        ;;
      --)
        shift
        break
        ;;
      *)
        usage_error "unexpected argument $1"
        ;;
    esac
  done
  if (($# == 0)); then
    usage_error 'no command given'
  fi

  # Without a HOME there is nowhere to keep the audit log or the counter (a
  # LaunchDaemon without UserName has none), so the job runs as it is: no
  # bookkeeping, no banner, and the wrapper's status is the job's. An empty
  # HOME counts as none.
  if [[ -z "${HOME:-}" ]]; then
    # The early stop traps go back to their default first: a stop after this
    # takes it, and one before is read below, so none is lost and the job
    # never runs after a stop. USR1, USR2 and ALRM keep their early handler,
    # so one before the exec does not end the wrapper; the exec resets it.
    trap - HUP INT TERM
    if [[ -n "${launchd_run_early_stop[1]:-}" ]]; then
      echo 'launchd-run: stopped by signal before the job started' >&2
      exit $((128 + launchd_run_early_stop[1]))
    fi
    unset launchd_run_early_stop
    echo 'launchd-run: HOME is not set; running the job without bookkeeping' >&2
    exec_job "$@"
  fi

  # The early traps at the top of the script have held every stop until now.
  # These take over before the job, or any command of main's, is forked, so
  # that a stop at any later point is recorded and never takes its default
  # action, which would kill the wrapper and orphan the job. They hold the
  # signal number for the exit status of a stop before the job has started.
  trap 'on_stop 1' HUP
  trap 'on_stop 2' INT
  trap 'on_stop 15' TERM
  trap 'forward_signal USR1' USR1
  trap 'forward_signal USR2' USR2
  trap 'forward_signal ALRM' ALRM
  # A stop that came while the early traps were the only ones is taken here,
  # as one before the fork: the job is never run. stop_pid stays empty.
  stopped="${launchd_run_early_stop[1]:-${stopped}}"
  unset launchd_run_early_stop
  # A handler, not an ignore, until the job is forked: an ignored signal is
  # inherited, and the job must keep SIGPIPE's default.
  trap ':' PIPE
  # The job starts with SIGQUIT ignored in any case (see below).
  trap '' QUIT

  state="${HOME}/.local/state/launchd-run/${LABEL}"
  AUDIT="${HOME}/Library/Logs/launchd-run.log"
  readonly AUDIT
  # A home need not have ~/Library/Logs (a fresh account, a HOME that is not
  # a macOS home), so it is made like the state directory. One that cannot
  # be made is reported by note(); a state directory that cannot be made is
  # reported where the counter is written, in the audit log.
  mkdir -p "${state}" "${AUDIT%/*}" 2>/dev/null
  rotate_audit

  # One start line per run, naming the wrapper's own checkout, so an audit
  # line maps to the commit that wrote it. A KeepAlive server that runs for
  # days leaves this line long before its outcome.
  note "started: launchd-run $(repo_version)"

  # Only for a job that asked (its plist sets the variable). Named by pid, so
  # two runs at once cannot answer for each other. What a killed run of the
  # same pid left there is removed; if that fails, the job is given no path,
  # so that it cannot be taken for this run's. Nor does it get a path the
  # caller had (a wrapper around this one).
  if [[ -n "${LAUNCHD_RUN_OWN_BANNER:-}" ]]; then
    unset LAUNCHD_RUN_OWN_BANNER
    own_banner="${state}/own-banner.$$"
    if rm -f "${own_banner}" 2>/dev/null; then
      launchd_run_job_env+=("LAUNCHD_RUN_OWN_BANNER=${own_banner}")
    else
      own_banner=''
    fi
  fi

  started="$(date +%s)"
  # The job runs in the background so that a stop signal reaches the wrapper's
  # trap instead of killing it outright. <&0 keeps stdin attached, which bash
  # would otherwise replace with /dev/null for a background job. One side
  # effect stays: bash starts a background job with SIGINT and SIGQUIT
  # ignored, and the job inherits that. launchd stops a job with SIGTERM and
  # then, once ExitTimeOut has passed, SIGKILL; the SIGKILL hits the wrapper
  # alone and cannot be trapped, which is what --kill-after is for.
  #
  # The job is exec'd from a subshell rather than run as a plain background
  # command. The forked process inherits a copy of stopped, so a stop the
  # wrapper has recorded by the fork means the job is never run. And the
  # subshell resets the wrapper's traps before the exec: under bash 3.2 a
  # background command would still hold them while it looks the command up,
  # and a SIGTERM forwarded then would be caught and lost at the exec. One
  # caught in the instant before the reset is sent again by bash to the
  # subshell, now with its default action (bash prints two warnings about
  # it), so a stop forwarded at any point reaches the job, before or after
  # it has exec'd. Before the exec it has its default action, which for
  # SIGUSR1, SIGUSR2 and SIGALRM too ends the job, as without the wrapper.
  (
    [[ -z "${stopped}" ]] || exit "$((128 + stopped))"
    exec_job "$@"
  ) <&0 &
  pid=$!
  trap '' PIPE
  if [[ -n "${stopped}" ]]; then
    if [[ "${stop_pid}" != "${pid}" ]]; then
      # The first stop came before the fork: the subshell saw it and exits
      # without running the job.
      trap '' HUP INT TERM USR1 USR2 ALRM
      wait "${pid}" 2>/dev/null
      note "stopped by signal before the job started - not counted"
      exit $((128 + stopped))
    fi
    # It came after the fork but before the pid was known, so no SIGTERM has
    # been forwarded yet. The job gets it now.
    if [[ -z "${told}" ]]; then
      kill -TERM "${pid}" 2>/dev/null
    fi
  fi
  # The job is polled for, not waited on: bash 3.2 can hang or crash when a
  # trapped stop interrupts its wait builtin as it reports a job killed by a
  # signal (issue #52). kill -0 stops succeeding once bash has reaped the
  # job, which it does as the job dies, keeping its status. A stop is
  # forwarded when its trap runs, after the current /bin/sleep: up to a
  # second late. With --kill-after a job that ignores the forwarded SIGTERM
  # is killed at the deadline instead of being polled for indefinitely, so
  # that the stop is logged before launchd's SIGKILL is due. The braces keep
  # bash's own "Segmentation fault ..." and "Killed" reports of the job off
  # the job's stderr.
  {
    while kill -0 "${pid}"; do
      if [[ -n "${stopped}" && -n "${kill_after}" && -z "${deadline_done}" ]]; then
        deadline_done=1
        if kill_at_deadline "${pid}" "${kill_after}"; then
          killed=1
        fi
        continue
      fi
      /bin/sleep 1
    done
    # The job is done; a further stop must not cut the bookkeeping short,
    # nor interrupt the wait that reads the job's status. Outside posix mode
    # bash keeps a reaped job's status for this wait. (POSIXLY_CORRECT in
    # the environment would put the wrapper in posix mode, and this wait
    # would then give 127.)
    trap '' HUP INT TERM USR1 USR2 ALRM
    wait "${pid}"
    code=$?
  } 2>/dev/null
  elapsed=$(($(date +%s) - started))
  # Read and removed once, whatever the outcome; only a failure uses it.
  if [[ -n "${own_banner}" && -f "${own_banner}" ]]; then
    left=1
    rm -f "${own_banner}" 2>/dev/null
  fi

  # Anything but a plain decimal (so no leading zero, which $(( )) would read
  # as octal) of at most 9 digits (so the sum below cannot wrap) means the
  # counter is missing or corrupt: start the streak over.
  fails_file="${state}/fail-count"
  prev="$(cat "${fails_file}" 2>/dev/null)"
  if [[ ! "${prev}" =~ ^(0|[1-9][0-9]{0,8})$ ]]; then
    prev=0
  fi

  # A stop is known from the wrapper itself having been signalled (launchd
  # signals the wrapper, never the job), not from the job's exit code: a job
  # that handles SIGTERM with any code was stopped. A stop is recorded and
  # ignored; it neither counts as a failure nor clears a real failure streak.
  # The converse also holds: 129/130/137/143 without a signal to the wrapper
  # (jetsam, the job's own timeout -s KILL, a manual kill -9) are failures
  # and are counted below.
  if [[ -n "${stopped}" ]]; then
    if [[ -n "${killed}" ]]; then
      note "stopped by signal, SIGKILL after ${kill_after}s" \
        "(exit ${code}, ${elapsed}s) - not counted"
    else
      note "stopped by signal (exit ${code}, ${elapsed}s) - not counted"
    fi
    exit "${code}"
  fi

  # Exit 75 (EX_TEMPFAIL) is a job saying it chose not to run now, such as
  # on battery or with no network (launchd-jobs#339): logged as deferred,
  # neither ok nor FAILED, with no banner. Like a stop it neither counts as
  # a failure nor clears a streak, and the code is passed on.
  if ((code == 75)); then
    note "deferred (${elapsed}s)"
    exit "${code}"
  fi

  if ((code == 0)); then
    # A counter that cannot be removed (a state directory left root-owned by
    # a sudo run) would read back the same streak on every success, so 0 is
    # written over it. Only a streak that was really cleared, by either way,
    # is reported as a recovery; if neither works the streak stands and
    # nothing is reported.
    if rm -f "${fails_file}" 2>/dev/null; then
      note "ok (${elapsed}s)"
    elif { printf '0' >"${fails_file}"; } 2>/dev/null; then
      note "ok (${elapsed}s) - cannot clear ${fails_file}, count reset to 0"
    else
      note "ok (${elapsed}s) - cannot clear ${fails_file}"
      prev=0
    fi
    if ((prev >= alert_after)); then
      notify "Back to normal" "succeeded after ${prev} failed runs"
    fi
  else
    fails=$((prev + 1))
    if { printf '%s' "${fails}" >"${fails_file}"; } 2>/dev/null; then
      note "FAILED exit ${code} (${elapsed}s, consecutive: ${fails})"
      # One bad run can be a flaky network or a host mid-deploy; a pattern
      # cannot.
      if ((fails >= alert_after)); then
        if [[ -n "${left}" ]]; then
          note 'alert left to the job'
        else
          notify "Job failing" \
            "exit ${code} on ${fails} consecutive runs - see the log"
        fi
      fi
    else
      # Without a counter the streak never reaches --after and a job that
      # fails every run would never alert, so alert on every failure. The
      # job does not know this, so its own banner does not replace this one.
      note "FAILED exit ${code} (${elapsed}s, consecutive: unknown -" \
        "cannot write ${fails_file})"
      notify "Job failing" \
        "exit ${code}; its failure count cannot be saved - see the log"
    fi
  fi

  # A job killed by a crash signal reaches the wrapper as 128+N. Die of the
  # same signal instead of exiting 128+N, so launchd still sees a crash and
  # KeepAlive's Crashed key works as it would without the wrapper. A job that
  # itself exits 128+N cannot be told apart, and is passed on the same way.
  # The wrapper's own bash must not leave a core behind.
  if ((code > 128)); then
    sig="$(kill -l "$((code - 128))" 2>/dev/null)"
    case "${sig}" in
      ILL | TRAP | ABRT | IOT | EMT | FPE | BUS | SEGV | SYS)
        ulimit -c 0
        trap - "${sig}"
        kill -s "${sig}" "$$"
        ;;
    esac
  fi
  exit "${code}"
}

main "$@"
