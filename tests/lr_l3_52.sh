#!/bin/bash
#
# Check for #52 (decided on #70, 24 Nov 2026): the wrapper never runs bash's
# wait builtin while a stop trap is live. bash 3.2 can hang or crash when a
# trapped stop interrupts wait as it reports a job killed by a signal; the
# wrapper now polls with kill -0 and reaps the job only once it has gone,
# with the stop traps ignored. Every wait the wrapper's main shell runs is
# recorded with the TERM trap in force at that moment, through a BASH_ENV
# DEBUG trap, so the check does not depend on timing. Loads the harness from
# run.sh without running its suite.
#
#   bash tests/lr_l3_52.sh     # also under /bin/bash 3.2

# The harness globals come from the eval, which shellcheck cannot follow.
# shellcheck disable=SC2034,SC2154
eval "$(/usr/bin/sed '/^main "\$@"$/d' "$(dirname "$0")/run.sh")"

#######################################
# Writes a BASH_ENV file that records, at every wait in the wrapper's main
# shell, the command and the TERM trap then in force, one line each.
# Arguments:
#   The file.
#######################################
lr52_env() {
  # shellcheck disable=SC2016  # Expanded by the wrapper's bash.
  printf '%s\n' 'set -T' \
    'trap '\''if [ "${BASH_SUBSHELL}" = 0 ]; then case "${BASH_COMMAND}" in wait\ *)
  printf "%s | %s\n" "${BASH_COMMAND}" "$(trap -p TERM)" >>"${HOME}/waits" ;;
esac; fi'\'' DEBUG' >"$1"
}

lr52_waited() { [ -s "${CASE_HOME}/waits" ]; }
lr52_no_live_trap() {
  ! /usr/bin/grep -q 'on_stop' "${CASE_HOME}/waits"
}

#######################################
# Runs one case and checks every wait it made.
# Arguments:
#   A name, the expected exit status, the signal to send the wrapper after a
#   second (or ''), then the job script.
#######################################
lr52_case() {
  local name="$1" rc="$2" sig="$3" body="$4" env_file
  echo "# lr-l3-52: ${name}"
  new_case
  lr_stop_job "${body}"
  env_file="${CASE_DIR}/env.bash"
  lr52_env "${env_file}"
  BASH_ENV="${env_file}" lr_stop_start svc -- \
    "${CASE_DIR}/job.sh" "${CASE_DIR}/child.pid"
  if [ -n "${sig}" ] && lr_stop_wait_for "${CASE_DIR}/child.pid"; then
    sleep 1
    kill "-${sig}" "${LR_WPID}"
  fi
  lr_stop_finish "${rc}"
  check "lr-l3-52-guard: ${name}: a wait was recorded" lr52_waited
  check "lr-l3-52: ${name}: no wait with a live stop trap" lr52_no_live_trap
  check "lr-l3-52: ${name}: exits ${rc}" lr_stop_exited_with "${rc}"
  lr_stop_reap
}

# Review round 1, seat (b): a stop that lands after the job has failed on
# its own, while the wrapper sleeps between polls, must not turn the failure
# into a stop. origin/main's wait returned as the job died, so the window was
# microseconds; with a 1 s poll it is up to a second.
test_lr52_stop_after_failure() {
  local child
  echo '# lr-l3-52: a stop just after the job has failed'
  new_case
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr_stop_job 'echo $$ >"$1"; /bin/sleep 0.2; exit 1'
  lr_stop_start svc -- "${CASE_DIR}/job.sh" "${CASE_DIR}/child.pid"
  if lr_stop_wait_for "${CASE_DIR}/child.pid"; then
    child="$(cat "${CASE_DIR}/child.pid")"
    while pid_alive "${child}"; do /bin/sleep 0.02; done
    kill -TERM "${LR_WPID}" 2>/dev/null
  fi
  lr_stop_finish 1
  check 'lr-l3-52: stop after failure: exits 1' lr_stop_exited_with 1
  check 'lr-l3-52: stop after failure: logged as a failure' \
    audit_has 'FAILED exit 1'
  check 'lr-l3-52: stop after failure: counted' counter_is svc 1
  lr_stop_reap
}

main() {
  make_stubs
  echo "lr-l3-52 checks (bash ${BASH_VERSION}) against ${WRAPPER}"
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr52_case 'a job that exits 3' 3 '' 'echo $$ >"$1"; /bin/sleep 1; exit 3'
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr52_case 'a job killed by SIGKILL' 137 '' \
    'echo $$ >"$1"; /bin/sleep 1; kill -KILL $$'
  # shellcheck disable=SC2016  # Expanded by the job script.
  lr52_case 'a stop while the job runs' 143 TERM \
    'echo $$ >"$1"; exec /bin/sleep 30'
  test_lr52_stop_after_failure
  printf '\n%d passed, %d failed\n' "${passes}" "${failures}"
  [ "${failures}" -eq 0 ]
}

main "$@"
