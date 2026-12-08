#!/bin/bash
#
# Checks for launchd-jobs#339 (JJ's decision, 8 Dec 2026, "Exit 75 =
# deferred"): a job that exits 75 (EX_TEMPFAIL) is logged as deferred,
# neither ok nor FAILED, raises no banner, and leaves the failure streak
# as it was. Loads the harness from run.sh without running its suite.
#
#   bash tests/lr_l3_deferred.sh     # also under /bin/bash 3.2

# The harness globals come from the eval, which shellcheck cannot follow.
# shellcheck disable=SC2034,SC2154
eval "$(/usr/bin/sed '/^main "\$@"$/d' "$(dirname "$0")/run.sh")"

test_l3_deferred() {
  echo '# exit 75: deferred, not ok and not FAILED'
  new_case
  run_wrap job -- /bin/sh -c 'exit 75'
  check 'exit 75: passed through' rc_is 75
  check 'exit 75: audit deferred line' audit_has 'deferred ('
  check 'exit 75: no FAILED line' audit_lacks 'FAILED'
  check 'exit 75: no ok line' audit_lacks 'ok ('
  check 'exit 75: no banner' calls_are 0
  check 'exit 75: no counter written' counter_absent job

  echo '# exit 75 at and past the threshold: still no banner, streak kept'
  new_case
  seed_counter job 2
  run_wrap job -- /bin/sh -c 'exit 75'
  check 'streak 2, exit 75: no banner' calls_are 0
  check 'streak 2, exit 75: streak kept at 2' counter_is job 2
  check 'streak 2, exit 75: no "Back to normal"' audit_lacks 'Back to normal'
  run_wrap job -- /bin/sh -c 'exit 3'
  check 'streak 2, deferred, then exit 3: counter 3' counter_is job 3
  check 'streak 2, deferred, then exit 3: banner' calls_are 1

  echo '# exit 74 and 76 are still failures'
  for code in 74 76; do
    new_case
    run_wrap job -- /bin/sh -c "exit ${code}"
    check "exit ${code}: FAILED line" audit_has "FAILED exit ${code} ("
    check "exit ${code}: counted" counter_is job 1
  done
}

main() {
  make_stubs
  echo "L3 deferred checks (bash ${BASH_VERSION}) against ${WRAPPER}"
  test_l3_deferred
  printf '\n%d passed, %d failed\n' "${passes}" "${failures}"
  [ "${failures}" -eq 0 ]
}

main "$@"
