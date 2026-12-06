#!/bin/bash
#
# Tests which runner each CI trigger gets.
#
#   bash tests/ci_runner.sh    # also runs under /bin/bash 3.2
#
# A pull_request runs on hosted macos-latest; only a push to main may use the
# runner that vars.CI_RUNNER names. Every runs-on in the workflow is evaluated
# for each trigger, with CI_RUNNER set and unset, by a small evaluator of the
# expression syntax a runs-on uses here: string literals, the contexts
# github.event_name and vars.CI_RUNNER, ==, !=, !, &&, || and parentheses.
# Anything else fails the test instead of being skipped. A runs-on in a
# flow-style job (`b: {runs-on: ..., steps: []}`) counts as a block one
# does, and push must run on main alone (`branches: [main]`): otherwise
# CI_RUNNER would serve a push to any branch (dev-toolchain#129).
# tests/ci_runner_test.sh checks this file on scratch workflows.
#
# CI_WORKFLOW points the suite at another workflow file (used to check that
# the tests catch deliberately wrong ones). The default is the repo's ci.yml.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly WORKFLOW="${CI_WORKFLOW:-${REPO}/.github/workflows/ci.yml}"
failures=0

# Evaluator state. A value is typed by its prefix: "s:<text>" a string,
# "b:true" or "b:false" a boolean.
TOKENS=()
NTOK=0
POS=0
VALUE=''
EVENT=''
RUNNER=''

#######################################
# Prints an evaluator error to stderr and fails.
# Arguments:
#   The message.
#######################################
bad() {
  printf 'ci_runner: %s\n' "$1" >&2
  return 1
}

#######################################
# Splits an expression into TOKENS and NTOK.
# Arguments:
#   The expression, without ${{ }}.
#######################################
tokenize() {
  local s="$1" str_re="^'(([^']|'')*)'(.*)$"
  local id_re='^([A-Za-z_][A-Za-z0-9_.-]*)(.*)$'
  TOKENS=()
  NTOK=0
  while [[ -n "${s}" ]]; do
    case "${s}" in
      ' '*) s="${s:1}" ;;
      '=='* | '!='* | '&&'* | '||'*)
        TOKENS[NTOK]="${s:0:2}"
        s="${s:2}"
        NTOK=$((NTOK + 1))
        ;;
      '!'* | '('* | ')'*)
        TOKENS[NTOK]="${s:0:1}"
        s="${s:1}"
        NTOK=$((NTOK + 1))
        ;;
      *)
        if [[ "${s}" =~ ${str_re} ]]; then
          TOKENS[NTOK]="'${BASH_REMATCH[1]}'"
          s="${BASH_REMATCH[3]}"
        elif [[ "${s}" =~ ${id_re} ]]; then
          TOKENS[NTOK]="${BASH_REMATCH[1]}"
          s="${BASH_REMATCH[2]}"
        else
          bad "cannot read expression at: ${s}" || return 1
        fi
        NTOK=$((NTOK + 1))
        ;;
    esac
  done
}

#######################################
# Succeeds when a value is truthy: GitHub treats '' and false as falsy.
# Arguments:
#   A typed value.
#######################################
truthy() { [[ "$1" != 's:' && "$1" != 'b:false' ]]; }

#######################################
# Parses a primary: a literal, a context, or a parenthesised expression.
# Globals:
#   TOKENS, POS, VALUE, EVENT, RUNNER
#######################################
parse_primary() {
  # A quote in a variable: bash 3.2 keeps the backslash of \' in a
  # ${var//pattern/replacement}, so 'it''s' would read as it\'s.
  local tok="${TOKENS[POS]:-}" text q="'"
  POS=$((POS + 1))
  case "${tok}" in
    '(')
      parse_or || return 1
      [[ "${TOKENS[POS]:-}" == ')' ]] || bad 'missing )' || return 1
      POS=$((POS + 1))
      ;;
    "'"*)
      text="${tok:1:${#tok}-2}"
      VALUE="s:${text//${q}${q}/${q}}"
      ;;
    github.event_name) VALUE="s:${EVENT}" ;;
    # An unset variable reads as the empty string.
    vars.CI_RUNNER) VALUE="s:${RUNNER}" ;;
    *) bad "unsupported token: ${tok:-end of expression}" ;;
  esac
}

#######################################
# Parses ! (logical not).
#######################################
parse_not() {
  if [[ "${TOKENS[POS]:-}" == '!' ]]; then
    POS=$((POS + 1))
    parse_not || return 1
    if truthy "${VALUE}"; then VALUE='b:false'; else VALUE='b:true'; fi
  else
    parse_primary
  fi
}

#######################################
# Parses == and !=, which compare strings ignoring case.
#######################################
parse_eq() {
  parse_not || return 1
  local left="${VALUE}" op="${TOKENS[POS]:-}" same
  [[ "${op}" == '==' || "${op}" == '!=' ]] || return 0
  POS=$((POS + 1))
  parse_not || return 1
  [[ "${left}" == s:* && "${VALUE}" == s:* ]] \
    || bad "${op} on a non-string" || return 1
  left="$(printf '%s' "${left}" | tr '[:upper:]' '[:lower:]')"
  same="$(printf '%s' "${VALUE}" | tr '[:upper:]' '[:lower:]')"
  if [[ "${left}" == "${same}" && "${op}" == '==' ]] \
    || [[ "${left}" != "${same}" && "${op}" == '!=' ]]; then
    VALUE='b:true'
  else
    VALUE='b:false'
  fi
}

#######################################
# Parses &&: the left value if falsy, else the right one.
#######################################
parse_and() {
  parse_eq || return 1
  local left="${VALUE}"
  while [[ "${TOKENS[POS]:-}" == '&&' ]]; do
    POS=$((POS + 1))
    parse_eq || return 1
    truthy "${left}" && left="${VALUE}"
  done
  VALUE="${left}"
}

#######################################
# Parses ||: the left value if truthy, else the right one.
#######################################
parse_or() {
  parse_and || return 1
  local left="${VALUE}"
  while [[ "${TOKENS[POS]:-}" == '||' ]]; do
    POS=$((POS + 1))
    parse_and || return 1
    truthy "${left}" || left="${VALUE}"
  done
  VALUE="${left}"
}

#######################################
# Prints the runner a runs-on value gives for one trigger.
# Arguments:
#   The runs-on value, the event name, and CI_RUNNER ('' for unset).
# Outputs:
#   The runner label to stdout; errors to stderr.
#######################################
runner_for() {
  local raw="$1" expr_re='^\$\{\{(.*)\}\}$'
  EVENT="$2"
  RUNNER="$3"
  if [[ ! "${raw}" =~ ${expr_re} ]]; then
    raw="${raw#[\'\"]}"
    printf '%s\n' "${raw%[\'\"]}"
    return 0
  fi
  tokenize "${BASH_REMATCH[1]}" || return 1
  POS=0
  parse_or || return 1
  ((POS == NTOK)) || bad "unexpected token: ${TOKENS[POS]}" || return 1
  [[ "${VALUE}" == s:* ]] || bad "runs-on gives ${VALUE}" || return 1
  printf '%s\n' "${VALUE#s:}"
}

#######################################
# Prints the runs-on value on one workflow line, block or flow style.
# Arguments:
#   The line.
# Outputs:
#   The value, trimmed: in a flow mapping (`b: {runs-on: x, steps: []}`) it
#   ends at its `,` or `}`, after the `}}` of an expression.
#######################################
runs_on_value() {
  local line="$1" value rest
  value="${line#*runs-on:}"
  value="${value#"${value%%[![:space:]]*}"}"
  case "${line%%runs-on:*}" in
    *'{'* | *','*)
      # shellcheck disable=SC2016  # a literal ${{, not an expansion.
      if [[ "${value}" == '${{'* ]]; then
        rest="${value#*\}\}}"
        value="${value%"${rest}"}"
      else
        value="${value%%[,\}]*}"
      fi
      ;;
  esac
  printf '%s\n' "${value%"${value##*[![:space:]]}"}"
}

#######################################
# Succeeds when the workflow's push trigger, if any, runs only on main.
# Reads the top-level `on:` block: its first indented key sets the indent
# of the triggers; push must carry `branches: [main]` (flow or block list).
# Globals:
#   WORKFLOW
# Outputs:
#   Why not, to stdout.
#######################################
push_on_main_only() {
  local line in_on=0 indent='' in_push=0 saw_push=0 in_branches=0
  local branches='' key_re='^([[:space:]]*)([^[:space:]-][^:]*):(.*)$'
  local item_re='^[[:space:]]+-[[:space:]]*(.*)$'
  while IFS= read -r line; do
    line="${line%%#*}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -n "${line}" ]] || continue
    if [[ "${line}" == [![:space:]]* ]]; then
      in_on=0
      if [[ "${line}" =~ ^(on|\"on\"|\'on\'):(.*)$ ]]; then
        in_on=1
        case "${BASH_REMATCH[2]}" in
          *push*)
            echo "on:${BASH_REMATCH[2]} has push with no branch filter"
            return 1
            ;;
        esac
      fi
      continue
    fi
    ((in_on)) || continue
    [[ "${line}" =~ ${key_re} ]] || {
      # A list item: one of push's branches, or not ours.
      if ((in_branches)) && [[ "${line}" =~ ${item_re} ]]; then
        branches+="${branches:+,}${BASH_REMATCH[1]}"
      fi
      continue
    }
    [[ -n "${indent}" ]] || indent="${BASH_REMATCH[1]}"
    if [[ "${BASH_REMATCH[1]}" == "${indent}" ]]; then
      in_push=0
      in_branches=0
      [[ "${BASH_REMATCH[2]}" == push ]] || continue
      in_push=1
      saw_push=1
      branches="${BASH_REMATCH[3]}"
      branches="${branches// /}"
      case "${branches}" in
        '') ;;
        '{branches:['*']}') branches="${branches#\{branches:\[}" ;;
        *)
          echo "push:${BASH_REMATCH[3]} is not a branches: [main] filter"
          return 1
          ;;
      esac
      continue
    fi
    ((in_push)) || continue
    in_branches=0
    if [[ "${BASH_REMATCH[2]}" == branches ]]; then
      in_branches=1
      branches="${BASH_REMATCH[3]}"
    fi
  done <"${WORKFLOW}"
  ((saw_push)) || return 0
  branches="${branches//[\[\]\{\}\'\" ]/}"
  if [[ "${branches}" != main ]]; then
    echo "push runs on ${branches:-every branch}, not only main"
    return 1
  fi
}

#######################################
# Records one assertion: the runner for a trigger.
# Arguments:
#   The runs-on value, event name, CI_RUNNER, and the runner it must give.
#######################################
expect() {
  local got
  got="$(runner_for "$1" "$2" "$3")"
  if [[ "${got}" == "$4" ]]; then
    printf 'ok    %s, CI_RUNNER=%s: %s\n' "$2" "${3:-unset}" "$4"
  else
    printf 'FAIL  %s, CI_RUNNER=%s: want %s, got %s (runs-on: %s)\n' \
      "$2" "${3:-unset}" "$4" "${got:-nothing}" "$1"
    failures=$((failures + 1))
  fi
}

main() {
  local line value found=0 why
  [[ -f "${WORKFLOW}" ]] || {
    printf 'FAIL  no workflow at %s\n' "${WORKFLOW}"
    exit 1
  }
  # CI_RUNNER may serve a push only if push runs on main alone.
  if why="$(push_on_main_only)"; then
    printf 'ok    push runs only on main\n'
  else
    printf 'FAIL  %s\n' "${why}"
    failures=$((failures + 1))
  fi
  # Block and flow style alike; a commented-out line is not a job's.
  while IFS= read -r line; do
    value="$(runs_on_value "${line}")"
    found=$((found + 1))
    expect "${value}" pull_request self-hosted macos-latest
    expect "${value}" pull_request '' macos-latest
    expect "${value}" push self-hosted self-hosted
    expect "${value}" push '' macos-latest
  done < <(grep -E '^[^#]*[[:space:]{,]runs-on:' "${WORKFLOW}")
  if ((found == 0)); then
    printf 'FAIL  no runs-on in %s\n' "${WORKFLOW}"
    failures=$((failures + 1))
  fi
  if ((failures > 0)); then
    printf '%d failure(s)\n' "${failures}"
    exit 1
  fi
  printf 'all passed\n'
}

# Sourced (tests/ci_runner_test.sh reads the evaluator), it only defines.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
