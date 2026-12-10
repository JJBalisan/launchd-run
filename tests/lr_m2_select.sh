#!/bin/bash
#
# Selection checks for issue #80: a HUP, INT or TERM that reaches the wrapper
# at any point after its first statement is recorded as a stop before the
# job started (start line, job never run, the stop line, counter untouched,
# exit 128+N), and USR1, USR2 or ALRM before the job exists does not end the
# wrapper. Each signal is sent by the wrapper's own main shell from a
# BASH_ENV DEBUG trap at a chosen command, so no check depends on timing.
# Loads the harness from run.sh without running its suite.
#
#   bash tests/lr_m2_select.sh     # also under /bin/bash 3.2
#
# LR_M2_BASH, if set, names the bash that runs the wrapper (default: its
# shebang, /bin/bash).

# The harness globals come from the eval, which shellcheck cannot follow.
# shellcheck disable=SC2034,SC2154
eval "$(/usr/bin/sed '/^main "\$@"$/d' "$(dirname "$0")/run.sh")"

readonly LR_M2_BASH="${LR_M2_BASH:-}"

#######################################
# Writes a BASH_ENV file that makes the wrapper's main shell run an action
# at each DEBUG event whose command matches a pattern and whose running
# count of such events matches another pattern, after it appends a line to
# a marker file. The action runs before the wrapper's command, and a trap it
# sets off runs there too.
# Arguments:
#   The file, the marker file, the command pattern, the count pattern (case
#   patterns, no single quotes), then the action.
#######################################
lrm2_env() {
  # shellcheck disable=SC2016  # Expanded by the wrapper's bash.
  printf '%s\n' 'set -T' '_lrm2_n=0' \
    'trap '\''if [ "${BASH_SUBSHELL}" = 0 ]; then case "${BASH_COMMAND}" in
  '"$3"')
  _lrm2_n=$((_lrm2_n + 1))
  case "${_lrm2_n}" in '"$4"') echo x >>"'"$2"'"; '"$5"' ;; esac ;;
esac; fi'\'' DEBUG' >"$1"
}

#######################################
# Starts the wrapper like lr_stop_start, with a chosen HOME, extra
# variables and, if LR_M2_BASH is set, that bash in front of it.
# Globals:
#   LR_LAUNCHER, LR_WPID (set)
# Arguments:
#   HOME: "case" or "unset"; then NAME=value pairs; then "::"; then
#   arguments for launchd-run.sh.
#######################################
lrm2_start() {
  local home="$1"
  local cmd=(/usr/bin/env)
  shift
  case "${home}" in
    unset) cmd+=(-u HOME) ;;
    *) cmd+=("HOME=${CASE_HOME}") ;;
  esac
  cmd+=("PATH=${STUB_BIN}:${SYS_PATH}" "OSASCRIPT_CALLS=${CASE_CALLS}"
    "REPO_VERSION=${TEST_VERSION}")
  while [ "$#" -gt 0 ] && [ "$1" != '::' ]; do
    cmd+=("$1")
    shift
  done
  shift
  /bin/rm -f "${CASE_DIR}/wrapper.pid" "${CASE_DIR}/killed-by"
  # shellcheck disable=SC2016  # $SIG, $p, $s and the rest belong to perl.
  "${cmd[@]}" /usr/bin/perl -e '$SIG{INT} = $SIG{QUIT} = $SIG{PIPE} = "DEFAULT";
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
    "${CASE_DIR}/wrapper.pid" "${CASE_DIR}/killed-by" \
    ${LR_M2_BASH:+"${LR_M2_BASH}"} "${WRAPPER}" "$@" \
    >"${CASE_DIR}/out" 2>"${CASE_DIR}/err" &
  LR_LAUNCHER=$!
  LR_WPID=''
  if lr_stop_wait_for "${CASE_DIR}/wrapper.pid"; then
    LR_WPID="$(cat "${CASE_DIR}/wrapper.pid")"
  fi
}

lrm2_injected() { [ -s "${CASE_DIR}/injected" ]; }
lrm2_injected_twice() { lr_stop_lines_are "${CASE_DIR}/injected" 2; }
lrm2_ran() { [ -e "${CASE_DIR}/ran" ]; }
lrm2_count() {
  if [ -e "${CASE_LOG}" ]; then
    grep -c -F -- "$1" "${CASE_LOG}"
  else
    echo 0
  fi
}
lrm2_audit_count_is() { [ "$(lrm2_count "$1")" = "$2" ]; }
lrm2_rc_is() { rc_is "$1"; }
lrm2_job_saw() {
  [ "$(
    cat "${CASE_DIR}/env/$1" 2>/dev/null
    echo x
  )" = "$2x" ]
}

#######################################
# Runs one case: a job that records it ran, the counter at 1, and the given
# action at the given point of the wrapper.
# Arguments:
#   HOME mode, command pattern, count pattern, action.
#######################################
lrm2_run_at() {
  local env_file
  new_case
  seed_counter svc 1
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr_stop_job 'echo started >>"$1"'
  env_file="${CASE_DIR}/env.bash"
  lrm2_env "${env_file}" "${CASE_DIR}/injected" "$2" "$3" "$4"
  lrm2_start "$1" "BASH_ENV=${env_file}" :: svc -- \
    "${CASE_DIR}/job.sh" "${CASE_DIR}/ran"
  lr_stop_finish 15
}

#######################################
# Asserts the outcome of a stop before the job started.
# Arguments:
#   The case name, then the exit status expected.
#######################################
lrm2_expect_early_stop() {
  check "lr-m2-guard: $1: signal injected" lrm2_injected
  check "lr-m2: $1: wrapper not killed" lr_stop_not_killed
  check "lr-m2: $1: exits $2" lr_stop_exited_with "$2"
  check "lr-m2: $1: one start line" \
    lrm2_audit_count_is 'started: launchd-run' 1
  check "lr-m2: $1: one stop line" lrm2_audit_count_is \
    'stopped by signal before the job started - not counted' 1
  check "lr-m2: $1: no other outcome" lrm2_audit_count_is ' ok (' 0
  check "lr-m2: $1: job not run" path_absent "${CASE_DIR}/ran"
  check "lr-m2: $1: streak of 1 untouched" counter_is svc 1
}

# A stop at points from the first statements to the traps' old place.
test_lrm2_stop_points() {
  local name pat
  echo '# lr-m2: TERM at each point before main set its traps'
  for name in 'capture-array' 'capture-loop' 'set-u' 'LIB' \
    'readonly' 'main-first' 'readonly-LABEL' 'HOME-test'; do
    case "${name}" in
      capture-array) pat='launchd_run_job_env=\(*' ;;
      capture-loop) pat='*launchd_run_name+x*' ;;
      set-u) pat='set\ -uo\ pipefail' ;;
      LIB) pat='LIB=*' ;;
      readonly) pat='readonly\ EX_USAGE*' ;;
      main-first) pat='local\ alert_after*' ;;
      readonly-LABEL) pat='readonly\ LABEL' ;;
      HOME-test) pat='*HOME:-*' ;;
    esac
    lrm2_run_at case "${pat}" 1 'kill -TERM $$'
    lrm2_expect_early_stop "TERM at ${name}" 143
  done
  # A later round of the capture loop, well inside it.
  lrm2_run_at case '*launchd_run_name+x*' 7 'kill -TERM $$'
  lrm2_expect_early_stop 'TERM at capture-loop round 7' 143
}

test_lrm2_int_hup() {
  local sig pat
  echo '# lr-m2: INT and HUP before main'
  for sig in INT HUP; do
    for pat in '*launchd_run_name+x*' 'LIB=*' 'local\ alert_after*'; do
      lrm2_run_at case "${pat}" 1 "kill -${sig} \$\$"
      if [ "${sig}" = INT ]; then
        lrm2_expect_early_stop "INT at ${pat}" 130
      else
        lrm2_expect_early_stop "HUP at ${pat}" 129
      fi
    done
  done
}

test_lrm2_second_stop() {
  echo '# lr-m2: a second stop before the fork'
  lrm2_run_at case 'set\ -uo\ pipefail|local\ alert_after*' '1|2' \
    'kill -TERM $$'
  check 'lr-m2-guard: second stop: both injected' lrm2_injected_twice
  lrm2_expect_early_stop 'two TERMs' 143
  lrm2_run_at case '*launchd_run_name+x*' '2|5' 'kill -TERM $$'
  check 'lr-m2-guard: two in capture loop: both injected' \
    lrm2_injected_twice
  lrm2_expect_early_stop 'two TERMs in the capture loop' 143
  # Two stops at one command, the second while the first's trap may run.
  lrm2_run_at case 'LIB=*' 1 'kill -TERM $$; kill -TERM $$'
  lrm2_expect_early_stop 'two TERMs at once' 143
}

# USR1, USR2 and ALRM before the job exists: the run goes on as normal.
test_lrm2_forwarded_before_main() {
  local sig pat
  echo '# lr-m2: USR1, USR2, ALRM before the job exists'
  for sig in USR1 USR2 ALRM; do
    for pat in '*launchd_run_name+x*' 'set\ -uo\ pipefail' \
      'local\ alert_after*'; do
      lrm2_run_at case "${pat}" 1 "kill -${sig} \$\$"
      check "lr-m2-guard: ${sig} at ${pat}: injected" lrm2_injected
      check "lr-m2: ${sig} at ${pat}: wrapper not killed" lr_stop_not_killed
      check "lr-m2: ${sig} at ${pat}: exits 0" lr_stop_exited_with 0
      check "lr-m2: ${sig} at ${pat}: job ran" lrm2_ran
      check "lr-m2: ${sig} at ${pat}: ok logged" audit_has ' ok ('
      check "lr-m2: ${sig} at ${pat}: no stop logged" \
        audit_lacks 'stopped by signal'
      check "lr-m2: ${sig} at ${pat}: counter cleared" counter_absent svc
    done
  done
}

# HOME unset: the job is exec'd without bookkeeping, but a stop before that
# must not be dropped with the job then run.
test_lrm2_home_unset() {
  local pat
  echo '# lr-m2: a stop before the exec with HOME unset'
  for pat in '*launchd_run_name+x*' 'local\ alert_after*' '*HOME:-*'; do
    lrm2_run_at unset "${pat}" 1 'kill -TERM $$'
    check "lr-m2-guard: no HOME, TERM at ${pat}: injected" lrm2_injected
    check "lr-m2: no HOME, TERM at ${pat}: job not run" \
      path_absent "${CASE_DIR}/ran"
    check "lr-m2: no HOME, TERM at ${pat}: status 143" lrm2_rc_is 143
  done
  echo '# lr-m2: HOME unset, no signal'
  new_case
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr_stop_job 'echo started >>"$1"; exit 3'
  lrm2_start unset :: svc -- "${CASE_DIR}/job.sh" "${CASE_DIR}/ran"
  lr_stop_finish 15
  check 'lr-m2: no HOME: job ran' lrm2_ran
  check 'lr-m2: no HOME: its status passed through' lr_stop_exited_with 3
}

test_lrm2_normal_and_late() {
  echo '# lr-m2: a run with no signal'
  new_case
  seed_counter svc 1
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr_stop_job 'echo started >>"$1"'
  lrm2_start case :: svc -- "${CASE_DIR}/job.sh" "${CASE_DIR}/ran"
  lr_stop_finish 15
  check 'lr-m2: plain: exits 0' lr_stop_exited_with 0
  check 'lr-m2: plain: job ran once' lr_stop_lines_are "${CASE_DIR}/ran" 1
  check 'lr-m2: plain: ok logged' audit_has ' ok ('
  check 'lr-m2: plain: one start line' \
    lrm2_audit_count_is 'started: launchd-run' 1
  check 'lr-m2: plain: counter cleared' counter_absent svc
  check 'lr-m2: plain: stderr empty' err_empty

  echo '# lr-m2: a stop after the job started'
  new_case
  seed_counter svc 1
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr_stop_job 'echo $$ >"$1"; exec /bin/sleep 30'
  lrm2_start case :: svc -- "${CASE_DIR}/job.sh" "${CASE_DIR}/child.pid"
  if lr_stop_wait_for "${CASE_DIR}/child.pid"; then
    sleep 1
    kill -TERM "${LR_WPID}"
  fi
  lr_stop_finish 15
  check 'lr-m2: late stop: exits 143' lr_stop_exited_with 143
  check 'lr-m2: late stop: logged with its status' \
    audit_has 'stopped by signal (exit 143,'
  check 'lr-m2: late stop: not logged as before the job' \
    audit_lacks 'before the job started'
  check 'lr-m2: late stop: streak of 1 untouched' counter_is svc 1
  check 'lr-m2: late stop: job gone' pid_gone "$(cat "${CASE_DIR}/child.pid")"
  lr_stop_reap
}

# The job's environment holds the same names through the wrapper as through
# a plain bash that execs it: nothing the fix adds leaks in.
test_lrm2_env_names() {
  local base=(/usr/bin/env -i "HOME=${TMP_ROOT}/nohome" "PATH=${SYS_PATH}"
    "REPO_VERSION=${TEST_VERSION}")
  # shellcheck disable=SC2016  # $h and $_ belong to perl.
  local dump='open(my $h, ">", shift) or die;
    print $h map { "$_\n" } grep { $_ ne "_" } sort keys %ENV'
  echo '# lr-m2: the job environment has no new names'
  new_case
  base[1]="HOME=${CASE_HOME}"
  "${base[@]}" ${LR_M2_BASH:+"${LR_M2_BASH}"} "${WRAPPER}" svc -- \
    /usr/bin/perl -e "${dump}" "${CASE_DIR}/via-wrapper" \
    >"${CASE_DIR}/out" 2>"${CASE_DIR}/err"
  "${base[@]}" /bin/bash -c 'exec "$@"' x \
    /usr/bin/perl -e "${dump}" "${CASE_DIR}/via-bash"
  check 'lr-m2: env names: same as a plain bash exec' \
    cmp -s "${CASE_DIR}/via-wrapper" "${CASE_DIR}/via-bash"
}

# HOME unset, a signal in the last commands before the exec (the warning
# line, then the exec itself): a stop must not be dropped with the job then
# run, and USR1 must not end the wrapper.
test_lrm2_home_unset_late() {
  local pat
  echo '# lr-m2: HOME unset, a signal just before the exec'
  for pat in '*HOME\ is\ not\ set*' 'exec\ *'; do
    lrm2_run_at unset "${pat}" 1 'kill -TERM $$'
    check "lr-m2-guard: no HOME, TERM at ${pat}: injected" lrm2_injected
    check "lr-m2: no HOME, TERM at ${pat}: job not run" \
      path_absent "${CASE_DIR}/ran"
    check "lr-m2: no HOME, TERM at ${pat}: status 143" lrm2_rc_is 143
    lrm2_run_at unset "${pat}" 1 'kill -USR1 $$'
    check "lr-m2-guard: no HOME, USR1 at ${pat}: injected" lrm2_injected
    check "lr-m2: no HOME, USR1 at ${pat}: not killed" lr_stop_not_killed
    check "lr-m2: no HOME, USR1 at ${pat}: job ran" lrm2_ran
  done
}

#######################################
# Runs a job that dumps the holder names the fixes use, with the given
# variables inherited, HOME as given, and no signal.
# Arguments:
#   HOME mode, then NAME=value pairs.
#######################################
lrm2_env_run() {
  local home="$1"
  shift
  new_case
  seed_counter svc 1
  lr_env_dump_job 0 launchd_run_early launchd_run_early_stop
  lrm2_start "${home}" "$@" :: svc -- "${LR_ENV_JOB[@]}"
  lr_stop_finish 15
}

# An inherited variable named like a fix's stop holder is not a stop and
# reaches the job unchanged; one not inherited does not reach it.
test_lrm2_inherited_holder() {
  local home
  echo '# lr-m2: inherited variables named like the stop holders'
  for home in case unset; do
    lrm2_env_run "${home}" 'launchd_run_early=1:15' \
      'launchd_run_early_stop=15'
    check "lr-m2: inherited (${home} HOME): exits 0" lr_stop_exited_with 0
    check "lr-m2: inherited (${home} HOME): launchd_run_early unchanged" \
      lrm2_job_saw launchd_run_early 'set:1:15'
    check "lr-m2: inherited (${home} HOME): launchd_run_early_stop unchanged" \
      lrm2_job_saw launchd_run_early_stop 'set:15'
    lrm2_env_run "${home}"
    check "lr-m2: not inherited (${home} HOME): launchd_run_early unset" \
      lrm2_job_saw launchd_run_early unset
    check "lr-m2: not inherited (${home} HOME): launchd_run_early_stop unset" \
      lrm2_job_saw launchd_run_early_stop unset
  done
  lrm2_env_run case 'launchd_run_early=1:15' 'launchd_run_early_stop=15'
  check 'lr-m2: inherited: logged ok, not as a stop' audit_has ' ok ('
  check 'lr-m2: inherited: counter cleared' counter_absent svc
}

# An inherited holder and an early stop: still a stop, the job not run.
test_lrm2_inherited_and_stop() {
  local env_file
  echo '# lr-m2: inherited holder names, then a stop in the capture loop'
  new_case
  seed_counter svc 1
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr_stop_job 'echo started >>"$1"'
  env_file="${CASE_DIR}/env.bash"
  lrm2_env "${env_file}" "${CASE_DIR}/injected" '*launchd_run_name+x*' 2 \
    'kill -TERM $$'
  lrm2_start case "BASH_ENV=${env_file}" 'launchd_run_early=1:2' \
    'launchd_run_early_stop=2' :: svc -- "${CASE_DIR}/job.sh" "${CASE_DIR}/ran"
  lr_stop_finish 15
  lrm2_expect_early_stop 'inherited holders, TERM' 143
}

main() {
  make_stubs
  echo "lr-m2 checks (bash ${BASH_VERSION}, wrapper bash" \
    "${LR_M2_BASH:-/bin/bash}) against ${WRAPPER}"
  test_lrm2_stop_points
  test_lrm2_int_hup
  test_lrm2_second_stop
  test_lrm2_forwarded_before_main
  test_lrm2_home_unset
  test_lrm2_normal_and_late
  test_lrm2_env_names
  test_lrm2_home_unset_late
  test_lrm2_inherited_holder
  test_lrm2_inherited_and_stop
  printf '\n%d passed, %d failed\n' "${passes}" "${failures}"
  [ "${failures}" -eq 0 ]
}

main "$@"
