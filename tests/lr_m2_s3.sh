#!/bin/bash
#
# Edge cases for #80 (a stop before main installs its traps): the stop is
# recorded as one before the fork, not lost, whatever the environment. Each
# signal is injected at an exact point with a BASH_ENV DEBUG trap, so no
# check depends on timing. Loads the harness from run.sh without running its
# suite.
#
#   bash tests/lr_m2_s3.sh     # also under /bin/bash 3.2

# The harness globals come from the eval, which shellcheck cannot follow.
# shellcheck disable=SC2034,SC2154
eval "$(/usr/bin/sed '/^main "\$@"$/d' "$(dirname "$0")/run.sh")"

M2_PID=''

#######################################
# Writes a BASH_ENV file that holds the wrapper's main shell at its first
# command, other than a trap, that matches the glob in $M2_HOLD: it writes
# $M2_DIR/ready, then waits for $M2_DIR/go (~20 s at most).
# Arguments:
#   The file.
#######################################
m2_hold_env() {
  # shellcheck disable=SC2016  # Expanded by the wrapper's bash.
  printf '%s\n' '_m2_held=' \
    'trap '\''if [ "${BASH_SUBSHELL}" = 0 ] && [ -z "${_m2_held}" ]; then
  case "${BASH_COMMAND}" in
    trap\ *) ;;
    ${M2_HOLD})
      _m2_held=1
      echo held >"${M2_DIR}/ready"
      _m2_i=0
      while [ ! -e "${M2_DIR}/go" ] && [ "${_m2_i}" -lt 200 ]; do
        /bin/sleep 0.1
        _m2_i=$((_m2_i + 1))
      done ;;
  esac
fi'\'' DEBUG' >"$1"
}

#######################################
# Runs the wrapper under a shell, held at a command; sends it a signal there,
# lets it go and waits for it.
# Globals:
#   RC (set to the wrapper's exit status)
# Arguments:
#   The bash to run it with, the home ("case" or "unset"), the glob of the
#   command to hold at, the signal (or "none"), then any "NAME=value"
#   for the environment up to "::", then the job.
#######################################
m2_run() {
  local shell="$1" home="$2" hold="$3" sig="$4"
  local cmd=(/usr/bin/env)
  shift 4
  m2_hold_env "${CASE_DIR}/bash_env"
  [ "${home}" = unset ] && cmd+=(-u HOME) || cmd+=("HOME=${CASE_HOME}")
  cmd+=("PATH=${STUB_BIN}:${SYS_PATH}" "OSASCRIPT_CALLS=${CASE_CALLS}"
    "REPO_VERSION=${TEST_VERSION}" "BASH_ENV=${CASE_DIR}/bash_env"
    "M2_HOLD=${hold}" "M2_DIR=${CASE_DIR}")
  while [ "$#" -gt 0 ] && [ "$1" != '::' ]; do
    cmd+=("$1")
    shift
  done
  shift
  "${cmd[@]}" "${shell}" "${WRAPPER}" svc -- "$@" \
    >"${CASE_DIR}/out" 2>"${CASE_DIR}/err" &
  M2_PID=$!
  if poll_for 200 file_not_empty "${CASE_DIR}/ready"; then
    [ "${sig}" = none ] || kill "-${sig}" "${M2_PID}"
  fi
  : >"${CASE_DIR}/go"
  wait "${M2_PID}"
  RC=$?
}

# The job ran: its marker exists.
m2_ran() { [ -e "${CASE_DIR}/ran" ]; }

# One signal at one point, with the home set: a stop is recorded, the job
# never runs, the counter is left alone.
m2_stop_case() {
  local shell="$1" hold="$2" sig="$3" code="$4" what="$5"
  shift 5
  new_case
  seed_counter svc 1
  m2_run "${shell}" case "${hold}" "${sig}" "$@" :: /usr/bin/touch \
    "${CASE_DIR}/ran"
  check "m2: ${what}: held there" file_not_empty "${CASE_DIR}/ready"
  check "m2: ${what}: exits ${code}" rc_is "${code}"
  check "m2: ${what}: start line written" audit_has 'started: launchd-run'
  check "m2: ${what}: logged as a stop before the job started" \
    audit_has 'stopped by signal before the job started - not counted'
  check "m2: ${what}: job not run" path_absent "${CASE_DIR}/ran"
  check "m2: ${what}: streak of 1 untouched" counter_is svc 1
}

test_m2_stops() {
  local shell
  for shell in /bin/bash /opt/homebrew/bin/bash; do
    [ -x "${shell}" ] || continue
    echo "# m2: stops before main, under ${shell}"
    m2_stop_case "${shell}" '*' TERM 143 "${shell}: first statement TERM"
    m2_stop_case "${shell}" '*' HUP 129 "${shell}: first statement HUP"
    m2_stop_case "${shell}" 'LIB=*' TERM 143 "${shell}: TERM before main"
    # In the environment-capture loop, which the early handler must not
    # disturb: the caller's REPO_ROOT still has to be put back.
    m2_stop_case "${shell}" '\[\[ -n *launchd_run_name*' TERM 143 \
      "${shell}: TERM in the capture loop" REPO_ROOT=mine
    # Inherited with a value that would read as a stop: only a signal is one.
    m2_stop_case "${shell}" '*' TERM 143 \
      "${shell}: TERM with the name inherited" launchd_run_early_stop=2
  done
}

test_m2_no_stop() {
  local shell
  for shell in /bin/bash /opt/homebrew/bin/bash; do
    [ -x "${shell}" ] || continue
    echo "# m2: no stop, under ${shell}"
    new_case
    lr_env_dump_job 0 launchd_run_early_stop
    m2_run "${shell}" case '*' none launchd_run_early_stop=15 :: \
      "${LR_ENV_JOB[@]}"
    check "m2: ${shell}: inherited name is no stop: job ran" \
      lr_env_job_saw launchd_run_early_stop 15
    check "m2: ${shell}: inherited name is no stop: ok logged" \
      audit_has ' ok ('
    check "m2: ${shell}: inherited name is no stop: no stop logged" \
      audit_lacks 'stopped by signal'
    new_case
    lr_env_dump_job 0 launchd_run_early_stop
    m2_run "${shell}" case '*' none :: "${LR_ENV_JOB[@]}"
    check "m2: ${shell}: the early name does not reach the job" \
      lr_env_job_saw launchd_run_early_stop unset
  done
}

test_m2_usr1() {
  local shell sig
  for shell in /bin/bash /opt/homebrew/bin/bash; do
    [ -x "${shell}" ] || continue
    echo "# m2: USR1, USR2 and ALRM before main, under ${shell}"
    for sig in USR1 USR2 ALRM; do
      new_case
      m2_run "${shell}" case 'LIB=*' "${sig}" :: /usr/bin/touch \
        "${CASE_DIR}/ran"
      check "m2: ${shell}: ${sig} before main: job ran" m2_ran
      check "m2: ${shell}: ${sig} before main: exits 0" rc_is 0
      check "m2: ${shell}: ${sig} before main: ok logged" audit_has ' ok ('
    done
  done
}

# With no HOME there is no audit log, but a stop must still prevent the job.
test_m2_home_unset() {
  local shell
  for shell in /bin/bash /opt/homebrew/bin/bash; do
    [ -x "${shell}" ] || continue
    echo "# m2: HOME unset, under ${shell}"
    new_case
    m2_run "${shell}" unset '*' TERM :: /usr/bin/touch "${CASE_DIR}/ran"
    check "m2: ${shell}: no HOME: held" file_not_empty "${CASE_DIR}/ready"
    check "m2: ${shell}: no HOME: TERM exits 143" rc_is 143
    check "m2: ${shell}: no HOME: job not run" path_absent "${CASE_DIR}/ran"
    new_case
    m2_run "${shell}" unset '*' USR1 :: /usr/bin/touch "${CASE_DIR}/ran"
    check "m2: ${shell}: no HOME: USR1 does not stop it: job ran" m2_ran
    check "m2: ${shell}: no HOME: USR1: exits 0" rc_is 0
    new_case
    m2_run "${shell}" unset '*' none :: /usr/bin/touch "${CASE_DIR}/ran"
    check "m2: ${shell}: no HOME, no stop: job ran" m2_ran
  done
}

main() {
  make_stubs
  echo "lr-m2-s3 checks (bash ${BASH_VERSION}) against ${WRAPPER}"
  test_m2_stops
  test_m2_no_stop
  test_m2_usr1
  test_m2_home_unset
  printf '\n%d passed, %d failed\n' "${passes}" "${failures}"
  [ "${failures}" -eq 0 ]
}

main "$@"
