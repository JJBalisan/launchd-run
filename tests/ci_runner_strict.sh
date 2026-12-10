#!/bin/bash
#
# Checks for tests/ci_runner.sh (#91): YAML the reader cannot follow fails,
# anywhere in the workflow, and what it can still passes. Each failing case
# below is read by PyYAML as push on every branch, or as a job whose runner
# is never checked.
#
#   bash tests/ci_runner_strict.sh    # also runs under /bin/bash 3.2

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly RUNNER="${REPO}/tests/ci_runner.sh"
failures=0
SCRATCH=''

readonly GOOD_ON=$'on:\n  push:\n    branches: [main]\n  pull_request:\n'

# Records one assertion: the workflow passes (want 0) or fails (want 1).
# Arguments: description, workflow text, wanted status.
case_is() {
  local rc=0
  printf '%s' "$2" >"${SCRATCH}/ci.yml"
  CI_WORKFLOW="${SCRATCH}/ci.yml" "${BASH}" "${RUNNER}" >/dev/null 2>&1 \
    || rc=$?
  if [[ "${rc}" == "$3" || ("$3" == 1 && "${rc}" != 0) ]]; then
    printf 'ok    %s\n' "$1"
  else
    printf 'FAIL  %s\n' "$1"
    failures=$((failures + 1))
  fi
}

main() {
  SCRATCH="$(mktemp -d)"
  trap '/bin/rm -rf "${SCRATCH}"' EXIT
  local expr job a2 run

  expr=$'${{ github.event_name == \'push\' && vars.CI_RUNNER || '
  expr+=$'\'macos-latest\' }}'
  job=$'jobs:\n  a:\n    runs-on: '"${expr}"$'\n'
  a2="${GOOD_ON}${job}"$'  b:\n'

  # Controls: what the reader follows still passes.
  run=$'    steps:\n      - run: |\n          ! grep -q x y\n'
  run+=$'          * not an alias\n          ? not a key\n'
  run+=$'          && true\n          <<: not a merge\n'
  run+=$'          "a\\x70" is shell\n'
  case_is "a block scalar's lines are not read as YAML nodes" \
    "${GOOD_ON}${job}${run}" 0
  case_is "a quoted '!cancelled()' passes" \
    "${GOOD_ON}${job}"$'    if: \'!cancelled()\'\n' 0
  case_is "a double-quoted value with no escape passes" \
    "${GOOD_ON}${job}"$'    env:\n      A: "x && y"\n' 0
  case_is "two jobs, each with its own runs-on, pass" \
    "${a2}    runs-on: ${expr}"$'\n' 0

  # #75 item 3, the cases the #75 PR left (gaps g1-g7).
  case_is "an alias in a flow list fails" \
    $'name: &x push\non: [*x]\n'"${job}" 1
  case_is "a merge key inside on: fails" \
    $'on:\n  <<: {push: {}}\n  pull_request:\n'"${job}" 1
  case_is "a merge key at the top level fails" \
    $'<<: {on: push}\n'"${job}" 1
  case_is "a complex key in a flow mapping fails" \
    $'on: {? push : {}}\n'"${job}" 1
  case_is "a tag on a flow key fails" $'on: {!!str push: {}}\n'"${job}" 1
  case_is "an anchor on a flow key fails" $'on: {&k push: {}}\n'"${job}" 1
  case_is "an aliased runs-on key fails" \
    $'name: &k runs-on\n'"${a2}"$'    *k : ubuntu-latest\n' 1
  case_is "an alias of an anchor alone on its line fails" \
    $'name: &k\n  runs-on\n'"${a2}"$'    *k : ubuntu-latest\n' 1

  # The fresh-context review of the #75 PR.
  case_is "an escaped trigger key fails" \
    $'on:\n  "\\x70ush":\n'"${job}" 1
  case_is "an escaped on key fails" $'"\\x6fn":\n  push:\n'"${job}" 1
  run=$'jobs:\n  a:\n    runs-on: "${{ (github.event_name == \'push\' || '
  run+=$'github.event_name == \'\\x70ull_request\') && vars.CI_RUNNER || '
  run+=$'\'macos-latest\' }}"\n'
  case_is "an escape inside a runs-on expression fails" "${GOOD_ON}${run}" 1
  case_is "a duplicate branches key fails" \
    $'on:\n  push:\n    branches: [main]\n    \'branches\': [dev]\n'"${job}" 1
  case_is "a tagged runs-on key in a second job fails" \
    "${a2}"$'    !!str runs-on: ubuntu-latest\n' 1
  case_is "an anchored runs-on key in a second job fails" \
    "${a2}"$'    &k runs-on: ubuntu-latest\n' 1
  case_is "a complex runs-on key in a second job fails" \
    "${a2}"$'    ? runs-on\n    : ubuntu-latest\n' 1
  case_is "an escaped runs-on key in a second job fails" \
    "${a2}"$'    "runs\\x2don": ubuntu-latest\n' 1
  if ((failures > 0)); then
    printf '%d failure(s)\n' "${failures}"
    exit 1
  fi
  printf 'all passed\n'
}

main "$@"
