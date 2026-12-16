#!/bin/bash
#
# Checks for the review findings on the lr-stop lane: a stop at the fork, a
# stop as the wrapper is about to wait, and the guard at the --kill-after
# SIGKILL. Each signal is injected at an exact point with a BASH_ENV DEBUG
# trap, so no check depends on timing. Loads the harness from run.sh without
# running its suite.
#
#   bash tests/lr_56_fix.sh     # also under /bin/bash 3.2

# The harness globals come from the eval, which shellcheck cannot follow.
# shellcheck disable=SC2034,SC2154
eval "$(/usr/bin/sed '/^main "\$@"$/d' "$(dirname "$0")/run.sh")"

#######################################
# Like lr_stop_start, with a directory list appended to PATH.
# Globals:
#   LR_LAUNCHER, LR_WPID (set)
# Arguments:
#   The PATH tail, then arguments for launchd-run.sh.
#######################################
lr56_start() {
  local tail="$1"
  shift
  /bin/rm -f "${CASE_DIR}/wrapper.pid" "${CASE_DIR}/killed-by"
  # shellcheck disable=SC2016  # $SIG, $p, $s and the rest belong to perl.
  env HOME="${CASE_HOME}" PATH="${STUB_BIN}:${SYS_PATH}:${tail}" \
    OSASCRIPT_CALLS="${CASE_DIR}/osascript.calls" \
    REPO_VERSION="${TEST_VERSION}" \
    /usr/bin/perl -e '$SIG{INT} = $SIG{QUIT} = $SIG{PIPE} = "DEFAULT";
      my ($pf, $kf) = splice(@ARGV, 0, 2);
      my $p = fork();
      defined($p) or die;
      if ($p == 0) { exec { $ARGV[0] } @ARGV; exit 127; }
      open(my $h, ">", "$pf.new") or die;
      print $h "$p\n";
      close($h);
      rename("$pf.new", $pf) or die;
      waitpid($p, 0);
      my $s = $?;
      open($h, ">", $kf) or die;
      print $h ($s & 127);
      close($h);
      exit(($s & 127) ? 128 + ($s & 127) : $s >> 8)' \
    "${CASE_DIR}/wrapper.pid" "${CASE_DIR}/killed-by" "${WRAPPER}" "$@" \
    >"${CASE_DIR}/out" 2>"${CASE_DIR}/err" &
  LR_LAUNCHER=$!
  LR_WPID=''
  if lr_stop_wait_for "${CASE_DIR}/wrapper.pid"; then
    LR_WPID="$(cat "${CASE_DIR}/wrapper.pid")"
  fi
}

#######################################
# Writes a BASH_ENV file that makes the wrapper's main shell (not a subshell
# of it) run one action at the Nth DEBUG event whose command matches a
# pattern, then writes $HOME/injected. A command follows the action inside
# the DEBUG trap, so a trap the action sets off runs there, before the
# wrapper's command.
# Arguments:
#   The file, the case pattern (no single quotes), N, then the action.
#######################################
lr56_env() {
  # shellcheck disable=SC2016  # Expanded by the wrapper's bash.
  printf '%s\n' 'set -T' '_lr56_n=0' \
    'trap '\''if [ "${BASH_SUBSHELL}" = 0 ]; then case "${BASH_COMMAND}" in '"$2"')
  _lr56_n=$((_lr56_n + 1))
  if [ "${_lr56_n}" = '"$3"' ]; then '"$4"'; echo x >>"${HOME}/injected"; fi ;;
esac; fi'\'' DEBUG' >"$1"
}

#######################################
# Writes the BASH_ENV file for the at-wait and at-reset cases (#88, #89):
# they wait on the job's events, not on the wall clock. At the main shell's
# Nth DEBUG event whose command matches the pattern, it waits until the job
# has set its traps (its pid file is written), then SIGTERMs the wrapper and
# writes $HOME/injected. At the --kill-after SIGKILL it waits until the job
# has recorded each named signal (PIDFILE.<ext> is written), so a slow host
# cannot let the deadline kill the job first. Each wait gives up after
# ~10 s, under lr_stop_finish's limit, so a wrapper that never forwards a
# signal fails.
# Arguments:
#   The file, the job's pid file, the case pattern (neither with single
#   quotes), N, then the record extensions (terms, usr1).
#######################################
lr56_event_env() {
  local file="$1" pid_file="$2" pattern="$3" n="$4" ext waits=''
  shift 4
  for ext in "$@"; do
    waits="${waits}
    _lr56_i=0
    while [ ! -s \"${pid_file}.${ext}\" ] && [ \"\${_lr56_i}\" -lt 100 ]; do
      /bin/sleep 0.1
      _lr56_i=\$((_lr56_i + 1))
    done"
  done
  # shellcheck disable=SC2016  # Expanded by the wrapper's bash.
  printf '%s\n' 'set -T' '_lr56_n=0' \
    'trap '\''if [ "${BASH_SUBSHELL}" = 0 ]; then case "${BASH_COMMAND}" in
  '"${pattern}"')
    _lr56_n=$((_lr56_n + 1))
    if [ "${_lr56_n}" = '"${n}"' ]; then
      _lr56_i=0
      while [ ! -s "'"${pid_file}"'" ] && [ "${_lr56_i}" -lt 100 ]; do
        /bin/sleep 0.1
        _lr56_i=$((_lr56_i + 1))
      done
      kill -TERM $$
      echo x >>"${HOME}/injected"
    fi ;;
  kill\ -KILL*)'"${waits}"' ;;
esac; fi'\'' DEBUG' >"${file}"
}

lr56_injected() { [ -s "${CASE_HOME}/injected" ]; }
lr56_job_gone() {
  local child
  child="$(cat "${CASE_DIR}/child.pid" 2>/dev/null)"
  [ -z "${child}" ] || ! pid_alive "${child}"
}

# F1: a stop forwarded to the job before it has exec'd. A 60,000-entry PATH
# keeps the forked process looking the command up; the wrapper SIGTERMs
# itself at its first poll for the job, once it knows the job's pid. The
# job must get the stop: the wrapper ends, logs it and exits 143.
test_lr56_stop_before_exec() {
  local junk env_file
  echo '# lr-56: a stop forwarded before the job has exec'"'"'d'
  junk="$(/usr/bin/perl -e 'print join(":", map { "/nx$_" } 1..60000)')"
  new_case
  mkdir -p "${CASE_DIR}/jobbin"
  # shellcheck disable=SC2016  # Expanded by the job script.
  printf '%s\n' '#!/bin/sh' 'echo $$ >"$1"' 'exec /bin/sleep 30' \
    >"${CASE_DIR}/jobbin/slowjob"
  chmod +x "${CASE_DIR}/jobbin/slowjob"
  env_file="${CASE_DIR}/env.bash"
  lr56_env "${env_file}" 'kill\ -0*' 1 'kill -TERM $$'
  BASH_ENV="${env_file}" lr56_start "${junk}:${CASE_DIR}/jobbin" \
    svc -- slowjob "${CASE_DIR}/child.pid"
  lr_stop_finish 15
  check 'lr-56-guard: before exec: SIGTERM injected' lr56_injected
  check 'lr-56: before exec: wrapper ended by itself' lr_stop_not_killed
  check 'lr-56: before exec: exits 143' lr_stop_exited_with 143
  check 'lr-56: before exec: logged as a stop' \
    audit_has 'stopped by signal (exit 143,'
  check 'lr-56: before exec: job not left running' lr56_job_gone
  lr_stop_reap
}

# F2: with --kill-after, a stop whose trap runs as the wrapper is about to
# sleep between polls (after its loop has looked for a stop) still starts the
# deadline. The job ignores SIGTERM; a USR1 is forwarded once, and SIGTERM is
# injected at the wrapper's second sleep (#52 replaced the wait), once the
# job has set its traps; the SIGKILL waits until the job has recorded both
# signals (#89).
# Issue #89: the optional arguments force a loaded host, as for "at reset".
test_lr56_stop_at_wait() {
  local env_file pre="${1:+/bin/sleep $1}" nap="${2:-0.1}"
  local at="at wait${3:+, $3}"
  echo "# lr-56: --kill-after, a stop as the wrapper is about to wait" \
    "${3:+($3)}"
  new_case
  lr_stop_job "${pre}
trap 'echo TERM >>\"\$1.terms\"' TERM
trap 'echo USR1 >>\"\$1.usr1\"' USR1
echo \$\$ >\"\$1\"
while :; do /bin/sleep ${nap}; done"
  env_file="${CASE_DIR}/env.bash"
  lr56_event_env "${env_file}" "${CASE_DIR}/child.pid" '/bin/sleep\ 1' 2 \
    terms usr1
  BASH_ENV="${env_file}" lr_stop_start svc --kill-after 2 -- \
    "${CASE_DIR}/job.sh" "${CASE_DIR}/child.pid"
  if ! lr_stop_wait_for "${CASE_DIR}/child.pid"; then
    check "lr-56-guard: ${at}: wrapper started the job" false
    lr_stop_finish 0
  else
    sleep 1
    kill -USR1 "${LR_WPID}"
    lr_stop_finish 15
    check "lr-56-guard: ${at}: SIGTERM injected" lr56_injected
    check "lr-56-guard: ${at}: the job got the USR1" \
      lr_stop_file_is "${CASE_DIR}/child.pid.usr1" USR1
    check "lr-56: ${at}: the job got the SIGTERM" \
      lr_stop_file_is "${CASE_DIR}/child.pid.terms" TERM
    check "lr-56: ${at}: wrapper ended by itself" lr_stop_not_killed
    check "lr-56: ${at}: killed at the deadline, 137" \
      lr_stop_exited_with 137
    check "lr-56: ${at}: the SIGKILL is logged" \
      audit_has 'stopped by signal, SIGKILL after 2s (exit 137, '
    check "lr-56: ${at}: job gone" lr56_job_gone
  fi
  lr_stop_reap
}

# N2: a stop whose trap runs as the poll loop looks for the job again still
# starts the deadline. Same setup as the check above; SIGTERM is injected at
# the second kill -0 (#52 replaced the wait loop and its woke reset).
# Issue #88: the optional arguments stand in for a loaded host. The first is
# a sleep the job takes before it sets its traps, the second how long
# each sleep of its loop takes, so its SIGTERM trap runs late (a trap waits
# for the command in hand); the third names the case.
test_lr56_stop_at_reset() {
  local env_file pre="${1:+/bin/sleep $1}" nap="${2:-0.1}"
  local at="at reset${3:+, $3}"
  echo "# lr-56: --kill-after, a stop as the wait loop resets woke${3:+ ($3)}"
  new_case
  lr_stop_job "${pre}
trap 'echo TERM >>\"\$1.terms\"' TERM
trap 'echo USR1 >>\"\$1.usr1\"' USR1
echo \$\$ >\"\$1\"
while :; do /bin/sleep ${nap}; done"
  env_file="${CASE_DIR}/env.bash"
  lr56_event_env "${env_file}" "${CASE_DIR}/child.pid" 'kill\ -0*' 2 terms
  BASH_ENV="${env_file}" lr_stop_start svc --kill-after 2 -- \
    "${CASE_DIR}/job.sh" "${CASE_DIR}/child.pid"
  if ! lr_stop_wait_for "${CASE_DIR}/child.pid"; then
    check "lr-56-guard: ${at}: wrapper started the job" false
    lr_stop_finish 0
  else
    sleep 1
    kill -USR1 "${LR_WPID}"
    lr_stop_finish 15
    check "lr-56-guard: ${at}: SIGTERM injected" lr56_injected
    check "lr-56-guard: ${at}: the job got the SIGTERM" \
      lr_stop_file_is "${CASE_DIR}/child.pid.terms" TERM
    check "lr-56: ${at}: wrapper ended by itself" lr_stop_not_killed
    check "lr-56: ${at}: killed at the deadline, 137" \
      lr_stop_exited_with 137
    check "lr-56: ${at}: the SIGKILL is logged" \
      audit_has 'stopped by signal, SIGKILL after 2s (exit 137, '
  fi
  lr_stop_reap
}

# F3: from the --kill-after SIGKILL on, USR1, USR2 and ALRM are ignored like
# HUP, INT and TERM, so none can interrupt the reap (issue #52). The traps in
# force are read as the wrapper is about to send the SIGKILL.
test_lr56_guard_at_sigkill() {
  local env_file sig
  echo '# lr-56: the traps in force at the --kill-after SIGKILL'
  new_case
  lr_stop_job "trap '' TERM
echo \$\$ >\"\$1\"
while :; do /bin/sleep 0.1; done"
  env_file="${CASE_DIR}/env.bash"
  # shellcheck disable=SC2016  # Expanded by the wrapper's bash.
  lr56_env "${env_file}" 'kill\ -KILL*' 1 \
    'trap -p HUP INT TERM USR1 USR2 ALRM >"${HOME}/traps"'
  BASH_ENV="${env_file}" lr_stop_start svc --kill-after 1 -- \
    "${CASE_DIR}/job.sh" "${CASE_DIR}/child.pid"
  if ! lr_stop_wait_for "${CASE_DIR}/child.pid"; then
    check 'lr-56-guard: at SIGKILL: wrapper started the job' false
    lr_stop_finish 0
  else
    sleep 1
    kill -TERM "${LR_WPID}"
    lr_stop_finish 15
    check 'lr-56-guard: at SIGKILL: traps read' lr56_injected
    # HUP, INT and TERM were guarded before the fix already.
    for sig in HUP INT TERM; do
      check "lr-56-guard: at SIGKILL: SIG${sig} ignored" \
        grep -q -x -- "trap -- '' SIG${sig}" "${CASE_HOME}/traps"
    done
    for sig in USR1 USR2 ALRM; do
      check "lr-56: at SIGKILL: SIG${sig} ignored" \
        grep -q -x -- "trap -- '' SIG${sig}" "${CASE_HOME}/traps"
    done
    check 'lr-56-guard: at SIGKILL: exits 137' lr_stop_exited_with 137
    check 'lr-56-guard: at SIGKILL: the SIGKILL is logged' \
      audit_has 'stopped by signal, SIGKILL after 1s (exit 137, '
  fi
  lr_stop_reap
}

# F4: a stop that reaches the wrapper's trap at the last command it runs
# before it forks the job means the job never runs. That command is found by
# counting the main shell's DEBUG events up to, but excluding, the command
# that reads the job's pid.
test_lr56_stop_before_fork() {
  local env_file n
  echo '# lr-56: a stop at the last command before the fork'
  new_case
  env_file="${CASE_DIR}/trace.bash"
  # Count DEBUG events just as lr56_env does. A single command can span
  # many lines (for example the checkout lookup in lib/version.sh).
  cat >"${env_file}" <<'TRACE'
set -T
_lr56_n=0
trap '
  if [ "${BASH_SUBSHELL}" = 0 ]; then
    if [ "${BASH_COMMAND}" = "pid=\$!" ]; then
      echo "${_lr56_n}" >>"${HOME}/trace"
    fi
    _lr56_n=$((_lr56_n + 1))
  fi
' DEBUG
TRACE
  BASH_ENV="${env_file}" lr_stop_start svc -- /usr/bin/true
  lr_stop_finish 15
  n="$(/usr/bin/head -n 1 "${CASE_HOME}/trace" 2>/dev/null)"
  if [ -z "${n}" ] || [ "${n}" -lt 1 ]; then
    check 'lr-56-guard: before fork: the fork found' false
    return
  fi
  new_case
  seed_counter svc 1
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr_stop_job 'echo started >>"$1"'
  env_file="${CASE_DIR}/env.bash"
  lr56_env "${env_file}" '*' "${n}" 'kill -TERM $$'
  BASH_ENV="${env_file}" lr_stop_start svc -- \
    "${CASE_DIR}/job.sh" "${CASE_DIR}/ran"
  lr_stop_finish 15
  check 'lr-56-guard: before fork: SIGTERM injected' lr56_injected
  check 'lr-56: before fork: wrapper not killed' lr_stop_not_killed
  check 'lr-56: before fork: exits 143' lr_stop_exited_with 143
  check 'lr-56: before fork: logged as a stop before the job started' \
    audit_has 'stopped by signal before the job started - not counted'
  check 'lr-56: before fork: job not run' path_absent "${CASE_DIR}/ran"
  check 'lr-56: before fork: streak of 1 untouched' counter_is svc 1
}

#######################################
# Writes a BASH_ENV file that holds the wrapper's main shell at its first
# command that is not a trap: it writes $HOME/ready, then waits for
# $HOME/go (~20 s at most) before running that command.
# Arguments:
#   The file.
#######################################
lr80_env() {
  # shellcheck disable=SC2016  # Expanded by the wrapper's bash.
  printf '%s\n' 'set -T' '_lr80_held=' \
    'trap '\''if [ "${BASH_SUBSHELL}" = 0 ] && [ -z "${_lr80_held}" ]; then
  case "${BASH_COMMAND}" in
    trap\ *) ;;
    *)
      _lr80_held=1
      echo held >"${HOME}/ready"
      _lr80_i=0
      while [ ! -e "${HOME}/go" ] && [ "${_lr80_i}" -lt 200 ]; do
        /bin/sleep 0.1
        _lr80_i=$((_lr80_i + 1))
      done ;;
  esac
fi'\'' DEBUG' >"$1"
}

# Issue #80: a stop that reaches the wrapper before main has run must not
# kill it silently. The wrapper is held at its first command that is not a
# trap, so the traps, if they come first, are in place; it gets SIGTERM a
# fixed 5 ms after it reports the hold, then is let go. The stop is
# recorded, the job never runs, and both audit lines are written.
test_lr80_stop_at_first_statement() {
  local env_file
  echo '# lr-80: a stop before main, after the first statement'
  new_case
  seed_counter svc 1
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr_stop_job 'echo started >>"$1"'
  env_file="${CASE_DIR}/env.bash"
  lr80_env "${env_file}"
  BASH_ENV="${env_file}" lr_stop_start svc -- \
    "${CASE_DIR}/job.sh" "${CASE_DIR}/ran"
  if lr_stop_wait_for "${CASE_HOME}/ready"; then
    /usr/bin/perl -e 'select(undef, undef, undef, 0.005)'
    kill -TERM "${LR_WPID}" 2>/dev/null
  fi
  : >"${CASE_HOME}/go"
  lr_stop_finish 15
  check 'lr-80-guard: wrapper held after its first statement' \
    file_not_empty "${CASE_HOME}/ready"
  check 'lr-80: wrapper not killed by the SIGTERM' lr_stop_not_killed
  check 'lr-80: exits 143' lr_stop_exited_with 143
  check 'lr-80: start line written' audit_has 'started: launchd-run'
  check 'lr-80: logged as a stop before the job started' \
    audit_has 'stopped by signal before the job started - not counted'
  check 'lr-80: job not run' path_absent "${CASE_DIR}/ran"
  check 'lr-80: streak of 1 untouched' counter_is svc 1
}

main() {
  make_stubs
  echo "lr-56 checks (bash ${BASH_VERSION}) against ${WRAPPER}"
  test_lr56_stop_before_exec
  test_lr56_stop_at_wait
  test_lr56_stop_at_wait 3 '' 'job slow to start'
  test_lr56_stop_at_wait '' 8 'job slow to record'
  test_lr56_stop_at_reset
  test_lr56_stop_at_reset 3 '' 'job slow to start'
  test_lr56_stop_at_reset '' 4 'job slow to record'
  test_lr56_guard_at_sigkill
  test_lr56_stop_before_fork
  test_lr80_stop_at_first_statement
  printf '\n%d passed, %d failed\n' "${passes}" "${failures}"
  [ "${failures}" -eq 0 ]
}

main "$@"
