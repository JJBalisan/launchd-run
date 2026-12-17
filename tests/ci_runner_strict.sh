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
  run=$'    strategy:\n      matrix:\n        include:\n          -\n'
  run+=$'            os: x\n          -\n            os: y\n'
  case_is "list items on a bare dash, with the same keys, pass" \
    "${GOOD_ON}${job}${run}" 0
  run=$'    steps:\n      - # checkout\n        uses: a\n      - # build\n'
  run+=$'        uses: b\n'
  case_is "list items after a dash and a comment, same keys, pass" \
    "${GOOD_ON}${job}${run}" 0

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

  # #99: a trigger can start below its list dash, even at the root.
  case_is "push below a bare dash fails" \
    $'on:\n  - pull_request\n  -\n    push\n'"${job}" 1
  case_is "quoted push below an anchor and a comment fails" \
    $'on:\n  - &event # next\n\n    "push"\n'"${job}" 1
  case_is "push below a separate anchor at EOF fails" \
    "${job}"$'on:\n- # event\n  &event\n  push' 1
  case_is "push below an unindented dash fails" \
    $'on:\n-\n  push\n- pull_request\n'"${job}" 1
  case_is "a split push mapping item fails" \
    $'on:\n  -\n    push: {}\n'"${job}" 1
  case_is "a quoted push mapping item fails" \
    $'on:\n  - "push": {}\n'"${job}" 1
  case_is "a literal push item fails" \
    $'on:\n  - |-\n    push\n'"${job}" 1
  case_is "a folded push item below a dash fails" \
    $'on:\n  -\n    >-\n      push\n'"${job}" 1
  case_is "split events without push pass" \
    $'on:\n  -\n    pull_request\n  - &event\n    release\n'"${job}" 0
  case_is "literal event followed by an ordinary job passes" \
    $'on:\n- |-\n  pull_request\n'"${job}"$'    name: push\n' 0
  case_is "a path named push below a bare dash passes" \
    $'on:\n  push:\n    branches: [main]\n    paths:\n      -\n        push\n'"${job}" 0

  case_is "a branch name inside a trigger-list mapping passes" \
    $'on:\n  - pull_request:\n      branches:\n        - push\n'"${job}" 0
  case_is "a split path inside a trigger-list mapping passes" \
    $'on:\n  -\n    pull_request:\n      paths:\n        -\n          push\n'"${job}" 0
  case_is "a sibling push key in a trigger-list mapping fails" \
    $'on:\n  - pull_request: {}\n    push: {}\n'"${job}" 1
  case_is "a split push after nested branches fails" \
    $'on:\n  - pull_request:\n      branches: [dev]\n  -\n    push\n'"${job}" 1

  # A flow value in a trigger-list mapping can continue at any indent.
  run=$'on:\n  - pull_request:\n      branches: [\n'
  case_is "push after a column-zero closer in a trigger list fails" \
    "${run}"$'        dev\n]\n  - push\n'"${job}" 1
  case_is "a branch at the event key column is not a trigger" \
    "${run}"$'    push\n    ]\n'"${job}" 0
  case_is "a split push after a column-zero flow item fails" \
    "${run}"$'        dev,\nmain]\n  -\n    push\n'"${job}" 1
  case_is "an indentless push after a column-zero flow value fails" \
    $'on:\n- pull_request:\n    paths: [\nsrc]\n- push: {}\n'"${job}" 1

  # #96: a branch filter alone cannot limit tag pushes.
  case_is "push with tags after branches fails" \
    $'on:\n  push:\n    branches: [main]\n    tags: [\'*\']\n'"${job}" 1
  case_is "push with tags-ignore before branches fails" \
    $'on:\n  push:\n    tags-ignore: [v*]\n    branches: [main]\n'"${job}" 1
  run=$'on:\n  push:\n    branches:\n      - main\n'
  case_is "quoted tags with a block list fails" \
    "${run}"$'    "tags" :\n      - v*\n'"${job}" 1
  case_is "quoted tags-ignore with an empty list fails" \
    $'on:\n  push:\n    branches: [main]\n    \'tags-ignore\': []\n'"${job}" 1
  case_is "flow push with tags fails" \
    $'on:\n  push: {branches: [main], tags: [\'*\']}\n'"${job}" 1
  case_is "flow on with tags-ignore fails" \
    $'on: {push: {"tags-ignore": [v*], branches: [main]}}\n'"${job}" 1
  run=$'on:\n  push:\n    branches: [main]\n  workflow_dispatch:\n'
  case_is "a tags input in another trigger passes" \
    "${run}"$'    inputs:\n      tags:\n        type: string\n'"${job}" 0
  case_is "tags as a path name passes" \
    $'on:\n  push:\n    branches: [main]\n    paths: [tags]\n'"${job}" 0

  # The last line can end at EOF instead of a newline.
  run=$'on:\n  push:\n    branches: [main]\n'
  case_is "a final tags key without a newline fails" \
    "${job}${run}    tags: [v*]" 1
  case_is "a final unfiltered push without a newline fails" \
    "${job}on: push" 1
  case_is "a final bad runs-on without a newline fails" \
    "${a2}    runs-on: ubuntu-latest" 1
  case_is "a final valid runs-on without a newline passes" \
    "${GOOD_ON}${job%$'\n'}" 0
  case_is "a quoted path containing tags and a colon passes" \
    "${run}"$'    paths: [\n      "tags:x"\n    ]\n'"${job}" 0
  case_is "a plain path containing tags and a colon passes" \
    "${run}"$'    paths: [\n      tags:x\n    ]\n'"${job}" 0

  # Flow items can continue at any indent. A path is not a trigger.
  run=$'on:\n  push:\n    branches: [main]\n    paths: [\n'
  case_is "tags after a column-zero closing bracket fail" \
    "${run}"$'      src\n]\n    tags: [v*]\n'"${job}" 1
  case_is "tags-ignore after a column-zero path fails" \
    "${run}"$'src\n    ]\n    tags-ignore: [v*]\n'"${job}" 1
  case_is "tags after a colon in a path at trigger indent fail" \
    "${run}"$'  "a:b"\n    ]\n    tags: [v*]\n'"${job}" 1
  case_is "a filter after a list starting below its key fails" \
    "${run% \[*}"$'\n      [src,\nx]\n    tags: [v*]\n'"${job}" 1
  case_is "a quoted hash in a path passes" \
    "${run}"$'      "src/#file"\n    ]\n'"${job}" 0
  case_is "a path at column zero without tag filters passes" \
    "${run}"$'src\n]\n'"${job}" 0
  run=$'on:\n  pull_request:\n    paths: [\n      src\n]\n'
  case_is "an unfiltered push after pull_request paths fails" \
    "${run}"$'  push:\n'"${job}" 1
  case_is "a filtered push after pull_request paths passes" \
    "${run}"$'  push:\n    branches: [main]\n'"${job}" 0

  # A comment leaves the key or list item at its original indent.
  run=$'on:\n  push: # releases\n'
  case_is "a commented unfiltered push fails" "${run}${job}" 1
  case_is "a commented push on dev fails" \
    "${run}"$'    branches: [dev]\n'"${job}" 1
  case_is "a commented push with tags fails" \
    "${run}"$'    branches: [main]\n    tags: [v*]\n'"${job}" 1
  case_is "push after a commented pull_request fails" \
    $'on:\n  pull_request: # PRs\n  push:\n'"${job}" 1
  run=$'on:\n  push:\n    branches: [main]'
  case_is "a comment on the branch list passes" \
    "${run}"$' # only main\n'"${job}" 0
  case_is "a comment on a block branch passes" \
    $'on:\n  push:\n    branches:\n      - main # only main\n'"${job}" 0
  case_is "a comment on tags still fails" \
    "${run}"$'\n    tags: [v*] # releases\n'"${job}" 1
  run+=$'\n    paths: [a, # first\n'
  case_is "tags-ignore after a comment in paths fails" \
    "${run}"$'      b]\n    tags-ignore: [v*]\n'"${job}" 1
  case_is "a quoted bracket after a comment in paths passes" \
    "${run}"$'      "[file"]\n'"${job}" 0

  # Brackets in descriptions are text, including on continuation lines.
  run=$'on:\n  workflow_dispatch:\n    inputs:\n      version:\n'
  run+=$'        description: '
  case_is "a literal description with brackets passes" \
    "${run}"$'|\n          [optional] version to deploy\n'"${job}" 0
  case_is "a folded description resembling a mapping passes" \
    "${run}"$'>-\n          format: [major].[minor]\n'"${job}" 0
  case_is "a continued plain description with brackets passes" \
    "${run}"$'Version\n          [optional] version to deploy\n'"${job}" 0
  case_is "a bracket in a plain continuation can stand alone" \
    "${run}"$'Version\n          [from\n'"${job}" 0
  case_is "a plain description starting below its key passes" \
    "${run}"$'\n          Version\n          [from\n'"${job}" 0
  case_is "an opening bracket in a description cannot hide push" \
    "${run}"$'|\n          [from\n  push:\nname: Test]\n'"${job}" 1

  # A flow collection may start below a key or after a list dash.
  run=$'on:\n  pull_request:\n    {branches: [main]}\n'
  case_is "a flow mapping below pull_request passes" "${run}${job}" 0
  case_is "an unfiltered push after a flow mapping fails" \
    "${run}"$'  push:\n'"${job}" 1
  run=$'on:\n  workflow_dispatch:\n    {inputs: {\n'
  run+=$'      tags: {type: string}\n}}\n'
  case_is "a multiline flow mapping below workflow_dispatch passes" \
    "${run}${job}" 0
  case_is "push after a multiline flow mapping fails" \
    "${run}"$'  push:\n'"${job}" 1
  run=$'on:\n  workflow_dispatch: {inputs: {version: {'
  run+=$'"description":"[from"}}}\n'
  case_is "a bracket in a JSON-style description passes" "${run}${job}" 0
  case_is "a bracket in a JSON-style description cannot hide push" \
    "${run}"$'  push:\nname: Test]\n'"${job}" 1
  run=$'on:\n  push:\n    branches:\n      [\nmain]\n'
  case_is "a flow list below branches passes" "${run}${job}" 0
  case_is "tags after a flow list below branches fail" \
    "${run}"$'    tags: [v*]\n'"${job}" 1
  run=$'on:\n  schedule:\n    - {cron: "0 0 * * *",\ntimezone: UTC}\n'
  case_is "push after a multiline schedule entry fails" \
    "${run}"$'  push:\n'"${job}" 1
  case_is "main-only push after a multiline schedule entry passes" \
    "${run}"$'  push:\n    branches: [main]\n'"${job}" 0

  # Quotes in the middle of plain words are literal characters.
  run="{branches: [main], paths: [a'b], tags: [c'd, v*]}"
  case_is "apostrophes do not hide tags in flow push" \
    $'on:\n  push: '"${run}"$'\n'"${job}" 1
  case_is "apostrophes do not hide tags in flow on" \
    "on: {push: ${run}}"$'\n'"${job}" 1
  case_is "an apostrophe in a plain path passes" \
    "on: {push: {branches: [main], paths: [a'b]}}"$'\n'"${job}" 0
  case_is "a doubled quote before a comma inside a path passes" \
    "on: {push: {branches: [main], paths: ['a'',]b']}}"$'\n'"${job}" 0

  # A colon within a plain key must not turn its siblings into scalar text.
  case_is "a colon in a trigger key does not hide push" \
    $'on:\n  a:b:\n    x: y\n  push:\n'"${job}" 1
  case_is "a colon in a root key does not hide on" \
    $'  a:b: c\n  on: push\n  jobs:\n    a:\n      runs-on: '"${expr}"$'\n' 1
  case_is "a colon in a plain key does not hide later tag filters" \
    $'on:\n  a:b: c\n  push:\n    branches: [main]\n    tags: [v*]\n'"${job}" 1
  case_is "a colon in a path and one in a comment pass" \
    $'on:\n  push:\n    branches: [main]\n    paths:\n      - a:b # note: c\n'"${job}" 0

  # A continuation need only stay deeper than its parent key or dash.
  run=$'on:\n  workflow_dispatch:\n    inputs:\n      v:\n        description:'
  case_is "a less indented continuation does not hide push" \
    "${run}"$'\n              Version\n            [from\n  push:\nname: Test]\n'"${job}" 1
  case_is "a separate scalar indicator does not hide push" \
    "${run}"$'\n              |\n            [from\n  push:\nname: Test]\n'"${job}" 1
  case_is "a scalar below an anchor does not hide push" \
    "${run}"$' &a\n              Version\n            [from\n  push:\nname: Test]\n'"${job}" 1
  case_is "an anchor alone below its key does not hide push" \
    "${run}"$'\n          &a\n              Version\n            [from\n  push:\nname: Test]\n'"${job}" 1
  case_is "a continuation after a blank does not hide tags" \
    "${run}"$'\n\n              Version\n            [from\n  push:\n    branches: [main]\n    tags: [v*]\nname: Test]\n'"${job}" 1
  case_is "a continuation under a bare dash does not hide tags" \
    $'on:\n  push:\n    branches: [main]\n    paths:\n      -\n          src\n        [x\n    tags: [v*]\nname: Test]\n'"${job}" 1
  case_is "a bracket in continued description text can stay open" \
    "${run}"$'\n              Version\n            [from\n  push:\n    branches: [main]\n'"${job}" 0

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

  # The fresh-context review of this fix.
  case_is "a node after --- on its line fails" \
    $'--- {on: {push: {}}, jobs: {a: {runs-on: "'"${expr}"$'"}}}\n' 1
  run=$'    steps:\n      - # note: |\n'
  run+=$'          "runs\\x2don": ubuntu-latest\n'
  case_is "an escape below a dash and a comment fails" \
    "${GOOD_ON}${job}${run}" 1
  case_is "a tag alone on its line fails" \
    $'on: !!omap\n  - pull_request: {}\n  - push: {}\n'"${job}" 1
  case_is "On repeating on (both read as true) fails" \
    "${GOOD_ON}"$'On:\n  push:\n'"${job}" 1
  case_is "a list item that is a mapping naming push fails" \
    $'on:\n- pull_request: {}\n- push: {}\n'"${job}" 1

  # The review of #94: a CR, NEL or LS inside a line is a line break to
  # YAML, not to this reader, so it can hide a key behind a comment.
  run=$'on:\n  push:\n    branches: [main]\n  pull_request: # c'
  case_is "a CR in a comment hiding push fails" \
    "${run}"$'\r  push: {}\n'"${job}" 1
  case_is "a NEL in a comment hiding push fails" \
    "${run}"$'\xc2\x85  push: {}\n'"${job}" 1
  case_is "an LS in a comment hiding push fails" \
    "${run}"$'\xe2\x80\xa8  push: {}\n'"${job}" 1
  case_is "a CR in a comment hiding a job's runs-on fails" \
    "${GOOD_ON}${job}"$'  b: # c\r    runs-on: ${{ vars.CI_RUNNER }}\n' 1
  run="${GOOD_ON}${job}"
  case_is "a workflow with CRLF line ends passes" "${run//$'\n'/$'\r\n'}" 0
  if ((failures > 0)); then
    printf '%d failure(s)\n' "${failures}"
    exit 1
  fi
  printf 'all passed\n'
}

main "$@"
