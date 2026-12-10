#!/bin/bash
#
# Extra checks for tests/ci_runner.sh (#75), on scratch workflows.
#
#   bash tests/ci_runner_c2.sh    # also runs under /bin/bash 3.2

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly RUNNER="${REPO}/tests/ci_runner.sh"
failures=0
SCRATCH=''

readonly GOOD_ON=$'on:\n  push:\n    branches: [main]\n  pull_request:\n'
readonly GOOD_JOB=$'jobs:\n  a:\n    runs-on: ubuntu-latest\n'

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
  local ok bad jobs bom=$'\xef\xbb\xbf'

  # A job that reads the same before and after the #75 fix.
  jobs=$'jobs:\n  a:\n    runs-on: ${{ github.event_name == \'push\' && '
  jobs+=$'vars.CI_RUNNER || \'macos-latest\' }}\n'
  ok="${GOOD_ON}"$'jobs:\n  a:\n    runs-on: '
  ok+="'\${{ github.event_name == ''push'' && vars.CI_RUNNER"
  ok+=" || ''macos-latest'' }}'"$'\n'
  bad="${GOOD_ON}"$'jobs:\n  a:\n    runs-on: '
  bad+="'\${{ ''ubuntu-latest'' }}'"$'\n'
  case_is "a plain good workflow passes" "${GOOD_ON}${jobs}" 0
  case_is "a doubled-quote runner passes" "${ok}" 0
  case_is "a plain wrong runner fails" "${GOOD_ON}${GOOD_JOB}" 1
  case_is "''ubuntu-latest'' in an expression, on push, fails" "${bad}" 1
  case_is "an alias value inside the on: block fails" \
    $'on:\n  push:\n    branches: *b\n'"${jobs}" 1
  case_is "an alias list item under on: fails" $'on:\n  - *x\n'"${jobs}" 1
  case_is "an anchored list item under on: fails" \
    $'on:\n  - &k push\n'"${jobs}" 1
  case_is "a complex key under on: fails" \
    $'on:\n  ? push\n  : {}\n'"${jobs}" 1
  case_is "a tag on a top-level key fails" $'!!str on: push\n'"${jobs}" 1
  case_is "a BOM before a good workflow fails" "${bom}${GOOD_ON}${jobs}" 1
  case_is "an anchor alone above the keys still passes" \
    $'&doc\n'"${GOOD_ON}${jobs}" 0
  if ((failures > 0)); then
    printf '%d failure(s)\n' "${failures}"
    exit 1
  fi
  printf 'all passed\n'
}

main "$@"
