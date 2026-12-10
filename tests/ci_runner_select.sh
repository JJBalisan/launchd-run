#!/bin/bash
#
# More checks of tests/ci_runner.sh for #75, on scratch workflows.
#
#   bash tests/ci_runner_select.sh    # also runs under /bin/bash 3.2
#
# Written before the fix was chosen, to catch one that reads too much or
# too little. A runs-on in single quotes reads '' as one quote, and only
# there: a '' that opens a scalar is the empty string, and '' inside double
# quotes is two quotes. The anchors, aliases, tags and complex keys (?)
# checked here, at the start of a line in or above on:, fail the test, as
# does a leading BOM; each must-fail case here is one that PyYAML reads as
# push on another branch, push on every branch, or a job on the wrong
# runner. Text that merely holds &, *, !, ? or << (a step name, a script
# line, a comment) still passes.
# Not covered yet (#91), and accepted by the checker although PyYAML reads
# push on every branch or a job on ubuntu-latest: an alias in a flow list
# (`on: [*x]`), a merge key (`<<:`) in on: or at the top level, a ?, tag
# or anchor on a key inside a flow mapping (`on: {&k push: {}}`), a tag,
# anchor, alias, ? or escape on a job's runs-on key (`!!str runs-on: x`),
# and a double-quoted key or value written with escapes (`"\x70ush":`).

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly RUNNER_TEST="${REPO}/tests/ci_runner.sh"
failures=0

# Global, not local to main: under bash 3.2 the EXIT trap runs after main's
# locals are gone, and set -u would then abort the cleanup.
SCRATCH=''

#######################################
# Records one assertion.
# Arguments:
#   Description, then the command that must succeed.
#######################################
check() {
  local desc="$1"
  shift
  if "$@"; then
    printf 'ok    %s\n' "${desc}"
  else
    printf 'FAIL  %s\n' "${desc}"
    failures=$((failures + 1))
  fi
}

#######################################
# Runs ci_runner.sh on a scratch workflow.
# Arguments:
#   The workflow's text.
# Returns:
#   ci_runner.sh's exit status.
#######################################
runs_on() {
  local file="${SCRATCH}/ci.yml"
  printf '%s' "$1" >"${file}"
  CI_WORKFLOW="${file}" "${BASH}" "${RUNNER_TEST}" >/dev/null 2>&1
}

fails() { ! "$@"; }

GOOD_RUNNER="\${{ github.event_name == 'push' && vars.CI_RUNNER"
GOOD_RUNNER+=" || 'macos-latest' }}"
readonly GOOD_RUNNER
readonly QUOTED_RUNNER="\"${GOOD_RUNNER}\""
DOUBLED_RUNNER="'\${{ github.event_name == ''push'' && vars.CI_RUNNER"
DOUBLED_RUNNER+=" || ''macos-latest'' }}'"
readonly DOUBLED_RUNNER
readonly GOOD_ON=$'on:\n  push:\n    branches: [main]\n  pull_request:\n'
readonly GOOD_JOBS=$'jobs:\n  a:\n    runs-on: '"${GOOD_RUNNER}"$'\n'
readonly GOOD="${GOOD_ON}${GOOD_JOBS}"

#######################################
# Records that a workflow with this on: block and a good job passes.
# Arguments:
#   Description, then the on: block's text.
#######################################
on_passes() { check "$1" runs_on "$2${GOOD_JOBS}"; }

#######################################
# Records that a workflow with this on: block and a good job fails.
# Arguments:
#   Description, then the on: block's text.
#######################################
on_fails() { check "$1" fails runs_on "$2${GOOD_JOBS}"; }

#######################################
# Records that a good workflow plus this job b passes.
# Arguments:
#   Description, then job b's text (with its "  b:" line).
#######################################
job_passes() { check "$1" runs_on "${GOOD}$2"; }

#######################################
# Records that a good workflow plus this job b fails.
# Arguments:
#   Description, then job b's text (with its "  b:" line).
#######################################
job_fails() { check "$1" fails runs_on "${GOOD}$2"; }

main() {
  SCRATCH="$(mktemp -d)"
  trap '/bin/rm -rf "${SCRATCH}"' EXIT
  local wrong right

  # 1: after a quoted key, ':' opens a value across any blanks.
  job_passes "{'n'  :'a, runs-on: x', runs-on: right} passes" \
    $'  b: {\'n\'  :\'a, runs-on: x\', runs-on: '"${QUOTED_RUNNER}"$'}\n'
  job_fails "{'n'  :'a, runs-on: x', runs-on: ubuntu-latest} fails" \
    $'  b: {\'n\'  :\'a, runs-on: x\', runs-on: ubuntu-latest}\n'

  # 2: '' in single quotes is one quote, and only there.
  job_passes "a ''-quoted runner with a comment after it passes" \
    $'  b:\n    runs-on: '"${DOUBLED_RUNNER}"$' # it\'s\n'
  right="'\${{ (github.event_name == ''push'' && vars.CI_RUNNER)"
  right+=" || ''macos-latest'' }}'"
  job_passes "a ''-quoted runner in parentheses passes" \
    $'  b:\n    runs-on: '"${right}"$'\n'
  job_fails "a flow job with a ''-quoted ubuntu-latest fails" \
    $'  b: {runs-on: \'${{ \'\'ubuntu-latest\'\' }}\', steps: []}\n'
  wrong="'\${{ github.event_name == ''push'' && vars.CI_RUNNER"
  wrong+=" || ''ubuntu-latest'' }}'"
  job_fails "a ''-quoted runner falling back to ubuntu-latest fails" \
    $'  b:\n    runs-on: '"${wrong}"$'\n'
  job_fails "a flow ''-quoted runner falling back to ubuntu-latest fails" \
    $'  b: {runs-on: '"${wrong}"$', steps: []}\n'
  job_fails "runs-on: 'macos-latest''' (macos-latest') fails" \
    $'  b:\n    runs-on: \'macos-latest\'\'\'\n'
  job_fails "runs-on: 'macos-''latest' (macos-'latest) fails" \
    $'  b:\n    runs-on: \'macos-\'\'latest\'\n'
  job_fails "a flow runs-on: 'macos-latest'', steps: []' fails" \
    $'  b: {runs-on: \'macos-latest\'\', steps: []\'}\n'
  job_fails "runs-on: '' (empty) fails" $'  b:\n    runs-on: \'\'\n'
  job_fails "{name: '', runs-on: ubuntu-latest} fails" \
    $'  b: {name: \'\', runs-on: ubuntu-latest}\n'
  job_passes "{name: '', runs-on: right} passes" \
    $'  b: {name: \'\', runs-on: '"${QUOTED_RUNNER}"$'}\n'
  job_fails "{name: '''', runs-on: ubuntu-latest} fails" \
    $'  b: {name: \'\'\'\', runs-on: ubuntu-latest}\n'
  job_fails "{name: 'it''s', runs-on: ubuntu-latest} fails" \
    $'  b: {name: \'it\'\'s\', runs-on: ubuntu-latest}\n'
  job_passes "{name: 'it''s, runs-on: x', runs-on: right} passes" \
    $'  b: {name: \'it\'\'s, runs-on: x\', runs-on: '"${QUOTED_RUNNER}"$'}\n'
  job_fails "{runs-on: ''-quoted right, runs-on: ubuntu-latest} fails" \
    $'  b: {runs-on: '"${DOUBLED_RUNNER}"$', runs-on: ubuntu-latest}\n'
  wrong="\"\${{ github.event_name == ''push'' && vars.CI_RUNNER"
  wrong+=" || ''macos-latest'' }}\""
  job_fails "'' inside double quotes is two quotes, block, fails" \
    $'  b:\n    runs-on: '"${wrong}"$'\n'
  job_fails "'' inside double quotes is two quotes, flow, fails" \
    $'  b: {runs-on: '"${wrong}"$'}\n'

  # 3: anchors, aliases, tags, merge keys and ? keys on what counts.
  on_fails 'on: {push: *x} with x: &x {} fails' \
    $'env: &x {}\non: {push: *x, pull_request: {}}\n'
  on_fails 'on: then - *x with name: &x push fails' \
    $'name: &x push\non:\n  - *x\n'
  on_fails 'on: *x with env: &x {push: {}} fails' \
    $'env: &x {push: {}}\non: *x\n'
  on_fails 'a tagged branches: key after branches: [main] fails' \
    $'on:\n  push:\n    branches: [main]\n    !!str branches: [dev]\n'
  on_fails 'a branches: [*m] alias to dev fails' \
    $'name: &m dev\non:\n  push:\n    branches: [*m]\n'
  on_fails 'a branches: - *m alias to dev fails' \
    $'name: &m dev\non:\n  push:\n    branches:\n      - *m\n'
  on_fails 'push: <<: *p with branches dev fails' \
    $'env: &p {branches: [dev]}\non:\n  push:\n    <<: *p\n'
  on_fails 'push: {<<: *p} with branches dev fails' \
    $'env: &p {branches: [dev]}\non:\n  push: {<<: *p}\n'
  on_fails 'on: then &a then push: on dev fails' \
    $'on:\n  &a\n  push:\n    branches: [dev]\n'
  on_fails 'on: then !!map then push: on dev fails' \
    $'on:\n  !!map\n  push:\n    branches: [dev]\n'
  on_fails 'on: pull_request: then &k push: fails' \
    $'on:\n  pull_request:\n  &k push:\n'
  on_fails 'an alias key *t : for push fails' \
    $'name: &t push\non:\n  pull_request:\n  *t :\n'
  on_fails 'on: then ? push fails' $'on:\n  ? push\n  pull_request:\n'
  on_fails 'on: then ? push : {branches: [dev]} fails' \
    $'on:\n  ? push\n  : {branches: [dev]}\n'
  on_fails '!!str on: push fails' $'!!str on: push\n'
  on_fails 'on: !!str push fails' $'on: !!str push\n'
  on_fails '&k "on": push fails' $'&k "on": push\n'
  on_fails 'a BOM then on: with push on every branch fails' \
    $'\xef\xbb\xbfon:\n  push:\n  pull_request:\n'
  on_fails 'name: &t on then *t : push fails' $'name: &t on\n*t : push\n'
  on_fails 'on: then - !!str push fails' $'on:\n  - !!str push\n'
  on_fails 'on: then - &a push fails' $'on:\n  - &a push\n'
  on_fails 'on: [!!str push] fails' $'on: [!!str push]\n'
  on_fails 'on: [&a push] fails' $'on: [&a push]\n'
  on_fails 'push: {!!str branches: [dev]} fails' \
    $'on:\n  push: {!!str branches: [dev]}\n'
  on_fails 'branches: [!!str dev] fails' \
    $'on:\n  push:\n    branches: [!!str dev]\n'
  on_fails 'branches: then - !!str dev fails' \
    $'on:\n  push:\n    branches:\n      - !!str dev\n'

  # Aliases and tags around runs-on itself.
  check 'runs-on: *r with an anchor on ubuntu-latest fails' fails runs_on \
    $'name: &r ubuntu-latest\n'"${GOOD}"$'  b:\n    runs-on: *r\n'
  job_fails 'runs-on: !!str ubuntu-latest fails' \
    $'  b:\n    runs-on: !!str ubuntu-latest\n'
  check 'a job <<: *j merging runs-on: ubuntu-latest fails' fails runs_on \
    $'env: &j {runs-on: ubuntu-latest}\n'"${GOOD}"$'  b:\n    <<: *j\n'

  # Text that only holds these characters is not YAML syntax.
  job_passes 'a step running a && b; ls *.sh passes' \
    $'    steps:\n      - run: echo a && ls *.sh\n'
  job_passes 'a step named R&D *x* !y passes' \
    $'    steps:\n      - name: R&D *x* !y ?z\n'
  job_passes "a comment holding &a *b !!str ? <<: passes" \
    $'    # &a *b !!str ? <<: x\n'
  job_passes 'a single-quoted step name holding &a and *b passes' \
    $'    steps:\n      - name: \'&a *b\'\n'

  if ((failures > 0)); then
    printf '%d failure(s)\n' "${failures}"
    exit 1
  fi
  printf 'all passed\n'
}

main "$@"
