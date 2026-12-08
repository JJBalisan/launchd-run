#!/bin/bash
#
# Checks for the 8 Dec 2026 sweep (lane L3): #63 (a caller's exported
# SHELLOPTS), #38's code part (BASH_REMATCH) and #66. Loads the harness from
# run.sh without running its suite.
#
#   bash tests/lr_l3_sweep.sh     # also under /bin/bash 3.2

# The harness globals come from the eval, which shellcheck cannot follow.
# shellcheck disable=SC2034,SC2154
eval "$(/usr/bin/sed '/^main "\$@"$/d' "$(dirname "$0")/run.sh")"

readonly L3_OPTS='braceexpand:hashall:interactive-comments'

# #63: the job gets the caller's SHELLOPTS, not the wrapper's set -u.
test_l3_shellopts() {
  echo '# #63: a caller'"'"'s exported SHELLOPTS reaches the job unchanged'
  new_case
  lr_env_dump_job 0 SHELLOPTS
  lr_env_wrap case "SHELLOPTS=${L3_OPTS}" :: job -- "${LR_ENV_JOB[@]}"
  check '#63: the job sees the caller'"'"'s SHELLOPTS' \
    lr_env_job_saw SHELLOPTS "${L3_OPTS}"

  new_case
  # shellcheck disable=SC2016  # Expanded by the job's bash.
  lr_env_wrap case "SHELLOPTS=${L3_OPTS}" :: job -- /bin/bash -c \
    'echo "[${NOT_SET_ANYWHERE}]"; false | true; echo "survived $?"'
  check '#63: a bash job reading an unset name exits 0' rc_is 0
  check '#63: ... and is not under pipefail' \
    out_is "$(printf '[]\nsurvived 0')"
  check '#63: ... logged as ok' audit_has 'ok ('

  new_case
  lr_env_dump_job 0 SHELLOPTS
  lr_env_wrap case :: job -- "${LR_ENV_JOB[@]}"
  check '#63: a caller that does not export SHELLOPTS: the job has none' \
    lr_env_job_saw SHELLOPTS unset
}

# #38 (from #64): the wrapper's =~ tests must not cost the job a caller's
# BASH_REMATCH.
test_l3_bash_rematch() {
  echo '# #38: a caller'"'"'s BASH_REMATCH reaches the job'
  new_case
  lr_env_dump_job 0 BASH_REMATCH
  lr_env_wrap case BASH_REMATCH=caller :: job --after 3 --kill-after 5 \
    -- "${LR_ENV_JOB[@]}"
  check '#38: BASH_REMATCH with --after and --kill-after' \
    lr_env_job_saw BASH_REMATCH caller
}

# #66: a second stop that lands inside on_stop's set +u ... set -u, before
# the job is forked, must not leave the outer call reading $! under set -u.
# The nested call is injected by wrapping the set builtin.
test_l3_nested_stop() {
  local out rc
  echo '# #66: a stop inside on_stop does not kill the wrapper'
  new_case
  # shellcheck disable=SC2016  # Expanded by the inner bash.
  out="$(/bin/bash -c '
    set -uo pipefail
    eval "$(/usr/bin/sed -n "$2" "$1")"
    declare -F on_stop >/dev/null || exit 9
    stopped="" pid="" told="" next_wait="" stop_pid="" nested=""
    set() {
      builtin set "$@"
      if [[ "$1" == +u && -z "${nested}" ]]; then
        nested=1
        on_stop 1
      fi
    }
    on_stop 15
    unset -f set
    echo "survived stopped=${stopped}"
  ' l3 "${WRAPPER}" '/^on_stop() {$/,/^}$/p' 2>&1)"
  rc=$?
  check '#66: the outer on_stop returns' [ "${rc}" -eq 0 ]
  check '#66: ... with no unbound-variable error' \
    [ "${out}" = 'survived stopped=15' ]
}

main() {
  make_stubs
  echo "L3 sweep checks (bash ${BASH_VERSION}) against ${WRAPPER}"
  test_l3_shellopts
  test_l3_bash_rematch
  test_l3_nested_stop
  printf '\n%d passed, %d failed\n' "${passes}" "${failures}"
  [ "${failures}" -eq 0 ]
}

main "$@"
