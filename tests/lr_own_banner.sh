#!/bin/bash
#
# Checks that a job whose environment sets LAUNCHD_RUN_OWN_BANNER can take over
# the banner for its own failure, by making the file the wrapper then names
# there, and that nothing else changes for it or for any other job. Loads the harness from run.sh without running its
# suite.
#
#   bash tests/lr_own_banner.sh     # also under /bin/bash 3.2

# The harness globals come from the eval, which shellcheck cannot follow.
# shellcheck disable=SC2034,SC2154
eval "$(/usr/bin/sed '/^main "\$@"$/d' "$(dirname "$0")/run.sh")"

# What the README tells a job to do: only a path is a file to make, as an older
# wrapper leaves the plist's 1. The variable belongs to the job's shell.
# shellcheck disable=SC2016
readonly SAY='case "${LAUNCHD_RUN_OWN_BANNER}" in
  /*) : >"${LAUNCHD_RUN_OWN_BANNER}" ;;
esac'
readonly LEFT='alert left to the job'

# Runs a job that is a line of sh, with --after N.
run_sh() {
  run_wrap job --after "$1" -- /bin/sh -c "$2"
}

# No marker file is left in the state directory.
no_marker_left() {
  [ -z "$(find "${CASE_STATE}" -name 'own-banner*' 2>/dev/null)" ]
}

# Starts the wrapper on a line of sh with a path already there where its
# marker would be: exec keeps the pid that names it.
run_over_stale() {
  local make="$1"
  mkdir -p "${CASE_STATE}/job"
  wrap_env
  # shellcheck disable=SC2016  # $$ and the rest belong to the inner bash.
  "${WRAP_ENV[@]}" /bin/bash -c '"$1" "$2/own-banner.$$" || exit 99
    shift 2
    exec "$@"' sh "${make}" "${CASE_STATE}/job" \
    "${WRAPPER}" job --after 1 -- /bin/sh -c "$2" \
    >"${CASE_DIR}/out" 2>"${CASE_DIR}/err"
  RC=$?
}

test_said() {
  echo '# a failed job that said so gets no banner; all else is as before'
  new_case
  run_sh 1 "${SAY}; exit 3"
  check 'said: exit status passed on' rc_is 3
  check 'said: no banner' calls_are 0
  check 'said: FAILED line as ever' \
    grep -E -q '  FAILED exit 3 \([0-9]+s, consecutive: 1\)$' "${CASE_LOG}"
  check 'said: a line says why there is no alert' audit_has "${LEFT}"
  check 'said: counted' counter_is job 1
  check 'said: nothing left behind' no_marker_left
  run_sh 1 "${SAY}; exit 3"
  check 'said twice: counter 2' counter_is job 2
  check 'said twice: no banner' calls_are 0
  run_sh 1 'exit 3'
  check 'then silent: banner' calls_are 1
  check 'then silent: it counts all three' call_has 1 'on 3 consecutive runs'
  run_sh 1 'exit 0'
  check 'then good: "Back to normal"' call_has 2 'Back to normal'
  check 'then good: streak over' counter_absent job

  new_case
  run_sh 1 "${SAY}; exit 3"
  run_sh 1 'exit 0'
  check 'said, then good: "Back to normal" still comes' \
    call_has 1 'succeeded after 1 failed runs'
}

test_not_said() {
  echo '# a job that does not say so, or dies first, gets the banner'
  new_case
  run_sh 1 'exit 3'
  check 'silent: banner' calls_are 1
  check 'silent: no line about the job' audit_lacks "${LEFT}"
  new_case
  # shellcheck disable=SC2016  # $$ is the job's.
  run_sh 1 'kill -KILL $$; '"${SAY}"
  check 'killed first: exit 137' rc_is 137
  check 'killed first: banner' calls_are 1
  new_case
  run_sh 2 "${SAY}; exit 3"
  check 'below --after: no banner' calls_are 0
  check 'below --after: no line about one' audit_lacks "${LEFT}"
  check 'below --after: counted' counter_is job 1
}

test_other_outcomes() {
  local code
  echo '# said by a job that did not fail: no effect, nothing left behind'
  for code in 0 75; do
    new_case
    seed_counter job 2
    run_sh 1 "${SAY}; exit ${code}"
    check "exit ${code}: passed on" rc_is "${code}"
    check "exit ${code}: no line about it" audit_lacks "${LEFT}"
    check "exit ${code}: nothing left behind" no_marker_left
    if [ "${code}" -eq 0 ]; then
      check 'exit 0: "Back to normal"' call_has 1 'Back to normal'
    else
      check 'exit 75: no banner' calls_are 0
      check 'exit 75: streak kept' counter_is job 2
    fi
  done

  echo '# a counter that cannot be saved is the wrapper'"'"'s own news'
  new_case
  mkdir -p "$(counter_file job)/x"
  run_sh 1 "${SAY}; exit 3"
  check 'no counter: banner all the same' \
    call_has 1 'failure count cannot be saved'
}

test_stale() {
  echo '# a marker left by a dead run of the same pid does not count'
  new_case
  run_over_stale /usr/bin/touch 'exit 3'
  check 'stale file: exit 3' rc_is 3
  check 'stale file: banner' calls_are 1
  check 'stale file: gone' no_marker_left
  new_case
  # shellcheck disable=SC2016  # the variable is the job's.
  run_over_stale /bin/mkdir \
    'echo "${LAUNCHD_RUN_OWN_BANNER-none}"; exit 3'
  check 'a folder in its place: the job is given no path' out_is none
  check 'a folder in its place: banner' calls_are 1
}

test_two_at_once() {
  local first
  echo '# two runs of one label at once: each speaks for itself'
  new_case
  wrap_env
  # shellcheck disable=SC2016  # $1 belongs to the job's sh.
  "${WRAP_ENV[@]}" "${WRAPPER}" job --after 1 -- /bin/sh -c \
    "${SAY}"'; : >"$1/said"; while [ ! -e "$1/go" ]; do sleep 0.1; done
    exit 3' sh "${CASE_DIR}" >/dev/null 2>&1 &
  first=$!
  for _ in $(seq 100); do
    [ -e "${CASE_DIR}/said" ] && break
    sleep 0.1
  done
  run_sh 1 'exit 4'
  check 'the other run is silent: banner' calls_are 1
  check '... and it is the other run'"'"'s' call_has 1 'exit 4'
  : >"${CASE_DIR}/go"
  wait "${first}"
  check 'the run that said so: no banner of its own' calls_are 1
  check '... nothing left behind' no_marker_left
}

test_not_asked() {
  echo '# a job that did not ask for it: no variable, and its banner'
  unset LAUNCHD_RUN_OWN_BANNER
  new_case
  lr_env_dump_job 3 LAUNCHD_RUN_OWN_BANNER
  run_wrap job --after 1 -- "${LR_ENV_JOB[@]}"
  check 'not asked: the variable stays unset' \
    lr_env_job_saw LAUNCHD_RUN_OWN_BANNER unset
  check 'not asked: banner' calls_are 1
  new_case
  # shellcheck disable=SC2016  # $PPID is the job's: the wrapper.
  run_sh 1 ': >"${HOME}/.local/state/launchd-run/job/own-banner.${PPID}"
    exit 3'
  check 'not asked: a file of that name says nothing' calls_are 1
  export LAUNCHD_RUN_OWN_BANNER=1
}

test_environment() {
  echo '# the variable is the wrapper'"'"'s, whatever the caller had in it'
  new_case
  lr_env_dump_job 3 LAUNCHD_RUN_OWN_BANNER
  : >"${CASE_DIR}/callers"
  lr_env_wrap case "LAUNCHD_RUN_OWN_BANNER=${CASE_DIR}/callers" :: \
    job --after 1 -- "${LR_ENV_JOB[@]}"
  check 'the job sees this run'"'"'s path' grep -q -F \
    "set:${CASE_STATE}/job/own-banner." \
    "${CASE_DIR}/env/LAUNCHD_RUN_OWN_BANNER"
  check 'the caller'"'"'s file says nothing for this run' calls_are 1
  check '... and is left alone' [ -e "${CASE_DIR}/callers" ]
  new_case
  lr_env_dump_job 0 LAUNCHD_RUN_OWN_BANNER
  lr_env_wrap unset :: job -- "${LR_ENV_JOB[@]}"
  check 'HOME unset: no path, as there is no banner' \
    lr_env_job_saw LAUNCHD_RUN_OWN_BANNER 1
}

main() {
  make_stubs
  export LAUNCHD_RUN_OWN_BANNER=1 # As the job's plist would.
  echo "own banner checks (bash ${BASH_VERSION}) against ${WRAPPER}"
  test_said
  test_not_said
  test_other_outcomes
  test_stale
  test_two_at_once
  test_not_asked
  test_environment
  printf '\n%d passed, %d failed\n' "${passes}" "${failures}"
  [ "${failures}" -eq 0 ]
}

main "$@"
