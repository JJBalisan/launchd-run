#!/bin/bash
#
# Tests tests/ci_runner.sh itself, on scratch workflows (dev-toolchain#129).
#
#   bash tests/ci_runner_test.sh    # also runs under /bin/bash 3.2
#
# The repo's own workflow must pass. A workflow whose job is written in flow
# style with a runner that ignores the trigger, and one whose push runs on
# every branch, must fail. runs-on is read only as a key: text holding it
# (a step's name, a script line) is not a runner, while a quoted key, or a
# flow job after a quoted '#' on its line, is still read; a quote inside a
# plain scalar (`rock 'n roll`, `a:'b`, `-'x`) is text, but after a quoted
# key's ':' (`{"name":"a,"}`) it opens a value. A runs-on expression may be
# quoted, as a flow mapping needs. A flow on: value that names push fails
# also over several lines, its later lines at any indent, or on the line
# after on:, as does a plain or quoted push on the line after on: (or after
# an anchor or tag), push as a block scalar (`on: >-`), a branches list
# that names another branch on a later line, and a whole workflow indented
# past column 0; spaces may come before on's colon.
# A '' inside a quoted literal reads as one quote, under bash 3.2 as under
# bash 5 (and under bash 5 with BASH_COMPAT=3.2, which brings back bash
# 3.2's quoting of the replacement in ${v//p/r}).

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

#######################################
# Records that a workflow with this on: block and a good job passes.
# Arguments:
#   Description, then the on: block's text.
#######################################
on_passes() {
  check "$1" runs_on "$2"$'jobs:\n  a:\n    runs-on: '"${GOOD_RUNNER}"$'\n'
}

#######################################
# Records that a workflow with this on: block and a good job fails.
# Arguments:
#   Description, then the on: block's text.
#######################################
on_fails() {
  check "$1" fails runs_on \
    "$2"$'jobs:\n  a:\n    runs-on: '"${GOOD_RUNNER}"$'\n'
}

repo_passes() { "${BASH}" "${RUNNER_TEST}" >/dev/null 2>&1; }

readonly GOOD_ON=$'on:\n  push:\n    branches: [main]\n  pull_request:\n'
GOOD_RUNNER="\${{ github.event_name == 'push' && vars.CI_RUNNER"
GOOD_RUNNER+=" || 'macos-latest' }}"
readonly GOOD_RUNNER
# In a flow mapping an expression must be quoted: its `{` and `,` would
# otherwise be the mapping's.
readonly QUOTED_RUNNER="\"${GOOD_RUNNER}\""
# The same runner single-quoted, its inner quotes doubled (#75).
DOUBLED_RUNNER="'\${{ github.event_name == ''push'' && vars.CI_RUNNER"
DOUBLED_RUNNER+=" || ''macos-latest'' }}'"
readonly DOUBLED_RUNNER

main() {
  SCRATCH="$(mktemp -d)"
  trap '/bin/rm -rf "${SCRATCH}"' EXIT
  local good flow allpush listpush quoted indented

  check "the repo's workflow passes" repo_passes

  good="${GOOD_ON}"$'jobs:\n  a:\n    runs-on: '"${GOOD_RUNNER}"$'\n'
  check 'a scratch copy of a good workflow passes' runs_on "${good}"

  # 2: a flow-style job was skipped, so the test passed.
  flow="${good}"$'  b: {runs-on: ubuntu-latest, steps: []}\n'
  check 'a flow-style job on the wrong runner fails' fails runs_on "${flow}"
  flow="${good}"$'  b: {runs-on: '"${QUOTED_RUNNER}"$', steps: []}\n'
  check 'a flow-style job on the right runner passes' runs_on "${flow}"
  check 'a block job with a quoted expression on the right runner passes' \
    runs_on "${good}"$'  b:\n    runs-on: '"${QUOTED_RUNNER}"$'\n'
  check "a block job with a single-quoted runner on the wrong runner fails" \
    fails runs_on "${good}"$'  b:\n    runs-on: \'ubuntu-latest\'\n'
  # #75: in single quotes '' is one quote, so this is the good runner.
  check "a block job with a ''-quoted expression on the right runner passes" \
    runs_on "${good}"$'  b:\n    runs-on: '"${DOUBLED_RUNNER}"$'\n'
  flow="${good}"$'  b: {runs-on: '"${DOUBLED_RUNNER}"$', steps: []}\n'
  check "a flow job with a ''-quoted expression on the right runner passes" \
    runs_on "${flow}"
  flow="${good}"$'  b:\n    runs-on: '"'\${{ ''ubuntu-latest'' }}'"$'\n'
  check "a block job with a ''-quoted expression on the wrong runner fails" \
    fails runs_on "${flow}"

  # runs-on counts only as a mapping key: a block key after its indent,
  # or a key in a flow mapping. Elsewhere it is text, not a runner.
  check "a step name holding ' runs-on:' is not a runner" runs_on \
    "${good}"$'    steps:\n      - name: \'check runs-on: value\'\n'
  check "a bare step name holding ' runs-on:' is not a runner" runs_on \
    "${good}"$'    steps:\n      - name: check runs-on:value\n'
  check "a script line holding ' runs-on:' is not a runner" runs_on \
    "${good}"$'    steps:\n      - run: |\n          echo runs-on: x\n'
  check 'a runs-on with a comment after it passes' runs_on \
    "${good%$'\n'} # the runner"$'\n'
  # A '#' inside quotes earlier on a flow line is not a comment.
  flow="${good}"$'  b: {name: "C#", runs-on: ubuntu-latest}\n'
  check "a flow job after a quoted '#' on the wrong runner fails" \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: \'C#\', runs-on: ubuntu-latest}\n'
  check "a flow job after a single-quoted '#' on the wrong runner fails" \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: "C#", runs-on: '"${QUOTED_RUNNER}"$'}\n'
  check "a flow job after a quoted '#' on the right runner passes" \
    runs_on "${flow}"
  # A quoted runs-on key is still the key.
  check 'a block job with "runs-on": on the wrong runner fails' fails \
    runs_on "${good}"$'  b:\n    "runs-on": ubuntu-latest\n'
  check "a block job with 'runs-on': on the wrong runner fails" fails \
    runs_on "${good}"$'  b:\n    \'runs-on\': ubuntu-latest\n'
  check 'a flow job with "runs-on": on the wrong runner fails' fails \
    runs_on "${good}"$'  b: {"runs-on": ubuntu-latest, steps: []}\n'
  check "a block job with 'runs-on': on the right runner passes" runs_on \
    "${good}"$'  b:\n    \'runs-on\': '"${GOOD_RUNNER}"$'\n'
  # A quote inside a plain scalar is text; only one at a value's start
  # opens a quoted scalar.
  flow="${good}"$'  b: {name: rock \'n roll, runs-on: ubuntu-latest, steps: []}\n'
  check "a flow job after a plain name holding ' on the wrong runner fails" \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: say "hi, runs-on: ubuntu-latest, steps: []}\n'
  check 'a flow job after a plain name holding " on the wrong runner fails' \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: rock \'n roll, runs-on: ubuntu-latest} # it\'s\n'
  check "a flow job between a plain ' and a comment's ' fails" \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: rock \'n roll, runs-on: '"${QUOTED_RUNNER}"$'}\n'
  check "a flow job after a plain name holding ' on the right runner passes" \
    runs_on "${flow}"
  # A ':' or '-' with no blank after it is text in a plain scalar, so a
  # quote after it is text too.
  flow="${good}"$'  b: {name: a:\'b, runs-on: ubuntu-latest, steps: []}\n'
  check "a flow job after a plain name a:'b on the wrong runner fails" \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: a:"b, runs-on: ubuntu-latest, steps: []}\n'
  check 'a flow job after a plain name a:"b on the wrong runner fails' \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: -\'x, runs-on: ubuntu-latest, steps: []}\n'
  check "a flow job after a plain name -'x on the wrong runner fails" \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: a:\'b, runs-on: ubuntu-latest} # it\'s\n'
  check "a flow job between a:'b and a comment's ' fails" \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: a:\'b, runs-on: '"${QUOTED_RUNNER}"$'}\n'
  check "a flow job after a plain name a:'b on the right runner passes" \
    runs_on "${flow}"
  flow="${good}"$'  b: {name: -\'x, runs-on: '"${QUOTED_RUNNER}"$'}\n'
  check "a flow job after a plain name -'x on the right runner passes" \
    runs_on "${flow}"
  flow="${good}"$'  b: {name: \'a, runs-on: x\', runs-on: ubuntu-latest}\n'
  check 'a flow job after a quoted name holding runs-on: fails' \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {name: \'a, runs-on: x\', runs-on: '"${QUOTED_RUNNER}"$'}\n'
  check 'a flow job after a quoted name holding runs-on: passes' \
    runs_on "${flow}"
  # After a quoted key, ':' starts a value even with no blank after it
  # (JSON style), so a quote right after it opens a quoted scalar.
  flow="${good}"$'  b: {"name":"a,", runs-on: ubuntu-latest, steps: []}\n'
  check 'a flow job after "name":"a," on the wrong runner fails' \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {\'n\':\'a,\', runs-on: ubuntu-latest, steps: []}\n'
  check "a flow job after 'n':'a,' on the wrong runner fails" \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {"n" :\'a, runs-on: x\', runs-on: ubuntu-latest}\n'
  check "a flow job after \"n\" :'a, runs-on: x' on the wrong runner fails" \
    fails runs_on "${flow}"
  flow="${good}"$'  b: {"n":\'a, runs-on: x\', runs-on: '"${QUOTED_RUNNER}"$'}\n'
  check "a flow job after \"n\":'a, runs-on: x' on the right runner passes" \
    runs_on "${flow}"
  # #75: the blank between a quoted key and its ':' keeps the key quoted.
  flow="${good}"$'  b: {"n" :\'a, runs-on: x\', runs-on: '
  flow+="${QUOTED_RUNNER}"$'}\n'
  check "a flow job after \"n\" :'a, runs-on: x' on the right runner passes" \
    runs_on "${flow}"

  # 3: push on every branch lets CI_RUNNER serve any branch's push.
  allpush=$'on:\n  push:\n  pull_request:\njobs:\n  a:\n    runs-on: '
  allpush+="${GOOD_RUNNER}"$'\n'
  check 'push on every branch fails' fails runs_on "${allpush}"
  listpush=$'on: [push, pull_request]\njobs:\n  a:\n    runs-on: '
  listpush+="${GOOD_RUNNER}"$'\n'
  check 'on: [push, pull_request] fails' fails runs_on "${listpush}"
  allpush=$'on:\n  push:\n    branches: [main, dev]\n  pull_request:\n'
  allpush+=$'jobs:\n  a:\n    runs-on: '"${GOOD_RUNNER}"$'\n'
  check 'push on main and another branch fails' fails runs_on "${allpush}"
  allpush=$'on:\n  push:\n    branches:\n      - main\n  pull_request:\n'
  allpush+=$'jobs:\n  a:\n    runs-on: '"${GOOD_RUNNER}"$'\n'
  check 'a block-list branches: [main] passes' runs_on "${allpush}"
  # A flow list of branches goes on until it closes.
  on_fails 'branches: [main then , dev] on the next line, fails' \
    $'on:\n  push:\n    branches: [main\n      , dev]\n  pull_request:\n'
  on_fails 'branches: [main #x then , dev] on the next line, fails' \
    $'on:\n  push:\n    branches: [main #x\n      , dev]\n  pull_request:\n'
  on_fails 'branches: [main, never closed, fails' \
    $'on:\n  push:\n    branches: [main,\n'
  on_passes 'branches: [ then main] on the next line, passes' \
    $'on:\n  push:\n    branches: [\n      main]\n  pull_request:\n'
  allpush=$'on:\n    push:\n    pull_request:\njobs:\n  a:\n    runs-on: '
  allpush+="${GOOD_RUNNER}"$'\n'
  check 'push on every branch, four-space indent, fails' \
    fails runs_on "${allpush}"
  allpush=$'on:\n  push: {branches: [main]}\n  pull_request:\njobs:\n'
  allpush+=$'  a:\n    runs-on: '"${GOOD_RUNNER}"$'\n'
  check 'push: {branches: [main]} passes' runs_on "${allpush}"
  allpush=$'on:\n  pull_request:\njobs:\n  a:\n    runs-on: '
  allpush+="${GOOD_RUNNER}"$'\n'
  check 'no push trigger at all passes' runs_on "${allpush}"

  # The block-list on: is the flow list's twin: push on every branch.
  on_fails 'on: as a block list with push fails' \
    $'on:\n  - push\n  - pull_request\n'
  on_fails 'on: as an unindented block list with push fails' \
    $'on:\n- pull_request\n- push\n'
  on_fails "on: as a block list with 'push' quoted fails" \
    $'on:\n  - pull_request\n  - \'push\'\n'
  on_passes 'on: as a block list without push passes' \
    $'on:\n  - pull_request\n'
  on_passes 'a pull_request branch named push is not the push trigger' \
    $'on:\n  pull_request:\n    branches:\n      - push\n'
  # Valid main-only filters, flow style.
  on_passes 'push: {branches: [main], paths: [src]} passes' \
    $'on:\n  push: {branches: [main], paths: [src]}\n  pull_request:\n'
  on_passes 'on: {push: {branches: [main]}, pull_request: {}} passes' \
    $'on: {push: {branches: [main]}, pull_request: {}}\n'
  on_passes "on: {pull_request: {}, 'push': {branches: ['main']}} passes" \
    $'on: {pull_request: {}, \'push\': {branches: [\'main\']}}\n'
  on_passes 'on: {pull_request: {branches: [main]}} passes' \
    $'on: {pull_request: {branches: [main]}}\n'
  # And what must still fail in those forms.
  on_fails 'push: {paths: [src]} fails' \
    $'on:\n  push: {paths: [src]}\n  pull_request:\n'
  on_fails 'push: {branches: [main, dev], paths: [src]} fails' \
    $'on:\n  push: {branches: [main, dev], paths: [src]}\n  pull_request:\n'
  on_fails 'push: {branches: [main], tags: [v*]} fails' \
    $'on:\n  push: {branches: [main], tags: [v*]}\n  pull_request:\n'
  on_fails 'on: {push: {}, pull_request: {}} fails' \
    $'on: {push: {}, pull_request: {}}\n'
  on_fails 'on: {push: , pull_request: {}} fails' \
    $'on: {push: , pull_request: {}}\n'
  on_fails 'on: {push: null} fails' $'on: {push: null}\n'
  on_fails 'on: {pull_request: {}, push: {branches: [dev]}} fails' \
    $'on: {pull_request: {}, push: {branches: [dev]}}\n'
  on_fails 'on: {push: {branches: [main]}, with no closing brace, fails' \
    $'on: {push: {branches: [main]},\n  pull_request: {}}\n'
  on_fails 'on: push fails' $'on: push\n'
  # A flow on: value over several lines, or on the line after on:.
  on_fails 'on: [pull_request, then push] on the next line, fails' \
    $'on: [pull_request,\n  push]\n'
  on_fails 'on: then [pull_request, push] on the next line, fails' \
    $'on:\n  [pull_request, push]\n'
  on_fails 'on: then [pull_request, over two lines with push, fails' \
    $'on:\n  [pull_request,\n   push]\n'
  on_fails 'on: then push on the next line, fails' $'on:\n  push\n'
  on_fails 'on: then "push" on the next line, fails' $'on:\n  "push"\n'
  on_fails "on: then 'push' on the next line, fails" $'on:\n  \'push\'\n'
  on_passes 'on: then pull_request on the next line, passes' \
    $'on:\n  pull_request\n'
  # An anchor or a tag on on:'s line leaves its value to the next line; a
  # block scalar (> or |) holds the lines indented under it.
  on_fails 'on: &t then push on the next line, fails' $'on: &t\n  push\n'
  on_fails 'on: !!str then push on the next line, fails' \
    $'on: !!str\n  push\n'
  on_fails 'on: >- then push on the next line, fails' $'on: >-\n  push\n'
  on_fails 'on: |- then push on the next line, fails' $'on: |-\n  push\n'
  on_fails 'on: then >- then push, fails' $'on:\n  >-\n    push\n'
  on_fails 'on: then &t then push, fails' $'on:\n  &t\n  push\n'
  on_passes 'on: >- then pull_request on the next line, passes' \
    $'on: >-\n  pull_request\n'
  on_passes 'on: &t with push on main below it passes' \
    $'on: &t\n  push:\n    branches: [main]\n  pull_request:\n'
  on_fails 'on: &t with push on every branch below it fails' \
    $'on: &t\n  push:\n  pull_request:\n'
  # #75: these filters have the right meaning but use unsupported anchors.
  on_passes 'the literal main-only push filter passes' "${GOOD_ON}"
  on_passes 'the same branches list on the next line passes' \
    $'on:\n  push:\n    branches:\n      [main]\n  pull_request:\n'
  on_fails 'an anchor on the main-only push mapping fails' \
    $'on:\n  push: &p\n    branches: [main]\n  pull_request:\n'
  on_fails 'an anchor on the main-only branches list fails' \
    $'on:\n  push:\n    branches: &b [main]\n  pull_request:\n'

  # #75: anchors, aliases, tags and complex keys the checker cannot
  # read must fail it; PyYAML reads each as push on dev or every branch.
  on_fails 'name: &t push then on: *t fails' $'name: &t push\non: *t\n'
  on_fails 'on: then &k push: on dev fails' \
    $'on:\n  &k push:\n    branches: [dev]\n  pull_request:\n'
  on_fails 'on: then !!str push: on dev fails' \
    $'on:\n  !!str push:\n    branches: [dev]\n  pull_request:\n'
  on_fails '&k on: push fails' $'&k on: push\n'
  on_fails '? on then : push fails' $'? on\n: push\n'
  on_fails 'a BOM then on: push fails' $'\xef\xbb\xbfon: push\n'
  on_fails 'on: then {push: {}} on the next line, fails' \
    $'on:\n  {push: {}, pull_request: {}}\n'
  on_passes 'on: [pull_request, then workflow_dispatch] passes' \
    $'on: [pull_request,\n  workflow_dispatch]\n'
  on_passes 'on: then [pull_request] on the next line, passes' \
    $'on:\n  [pull_request]\n'
  # A flow list goes on until it closes, whatever the indent of the rest.
  on_fails 'on: [pull_request, then push] at column 0, fails' \
    $'on: [pull_request,\npush]\n'
  on_fails 'on: then [pull_request, then push] at column 0, fails' \
    $'on:\n  [pull_request,\npush]\n'
  on_passes 'on: [pull_request, then workflow_dispatch] at column 0, passes' \
    $'on: [pull_request,\nworkflow_dispatch]\n'
  on_fails 'on: [pull_request, never closed, fails' \
    $'on: [pull_request,\n'

  # Spaces before the colon of the on key, plain or quoted.
  on_fails 'on : [push, pull_request] fails' $'on : [push, pull_request]\n'
  on_fails 'on : with push on every branch fails' \
    $'on :\n  push:\n  pull_request:\n'
  on_fails '"on" : with push on every branch fails' \
    $'"on" :\n  push:\n  pull_request:\n'
  on_passes 'on : with push on main passes' \
    $'on :\n  push:\n    branches: [main]\n  pull_request:\n'

  # The top-level mapping may sit at any indent: its first key's.
  indented=$'  jobs:\n    a:\n      runs-on: '"${GOOD_RUNNER}"$'\n'
  check 'a workflow indented two spaces with on: push fails' fails runs_on \
    $'  on: push\n'"${indented}"
  check 'a workflow indented two spaces, push on every branch, fails' \
    fails runs_on $'  on:\n    push:\n    pull_request:\n'"${indented}"
  check 'a workflow indented two spaces, on: then push below, fails' \
    fails runs_on $'  on:\n    push\n'"${indented}"
  check 'a workflow indented two spaces after a comment and ---, fails' \
    fails runs_on $'# ci\n---\n  on: [push]\n'"${indented}"
  check 'a workflow indented two spaces, push on main, passes' runs_on \
    $'  on:\n    push:\n      branches: [main]\n    pull_request:\n'"${indented}"
  check 'a workflow indented two spaces, on: then pull_request, passes' \
    runs_on $'  on:\n    pull_request\n'"${indented}"

  # 1: '' in a quoted literal is one quote (bash 3.2 kept a backslash).
  # BASH_COMPAT=3.2 gives bash 5 the old quoting of a pattern
  # substitution's replacement, so this fails on the old parse_primary
  # here too; bash 3.2 ignores it and is itself.
  quoted="${GOOD_ON}"$'jobs:\n  a:\n    runs-on: '
  quoted+="\${{ github.event_name == 'push' && vars.CI_RUNNER"
  quoted+=" || 'macos-''latest' }}"$'\n'
  check "a '' in a runs-on literal is reported as one quote, bash 3.2 rules" \
    reports_one_quote "${quoted}"
  check "a '' in a literal reads as one quote" equal_quote

  if ((failures > 0)); then
    printf '%d failure(s)\n' "${failures}"
    exit 1
  fi
  printf 'all passed\n'
}

#######################################
# Succeeds when ci_runner.sh, under bash 3.2's quoting rules, fails a
# workflow whose fallback runner is 'macos-''latest' and reports that
# runner as macos-'latest: one quote, no backslash.
# Arguments:
#   The workflow's text.
#######################################
reports_one_quote() {
  local file="${SCRATCH}/ci.yml" out
  printf '%s' "$1" >"${file}"
  if out="$(CI_WORKFLOW="${file}" BASH_COMPAT=3.2 "${BASH}" \
    "${RUNNER_TEST}" 2>&1)"; then
    return 1
  fi
  [[ "${out}" == *"got macos-'latest "* && "${out}" != *\\* ]]
}

#######################################
# Succeeds when ci_runner.sh's evaluator reads 'it''s' as it's.
#######################################
equal_quote() {
  local got
  # shellcheck disable=SC2016  # the script expands $1 itself.
  got="$("${BASH}" -c '
    . "$1"
    runner_for "\${{ '"'"'it'"''"'s'"'"' }}" push ""' _ "${RUNNER_TEST}")"
  [[ "${got}" == "it's" ]]
}

main "$@"
