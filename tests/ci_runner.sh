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
# Anything else fails the test instead of being skipped. A runs-on key,
# plain or quoted, counts in a block job and in a flow-style one
# (`b: {runs-on: ..., steps: []}`), but not as text inside another value
# (see runs_on_values). push must run on main alone (`branches: [main]`):
# otherwise CI_RUNNER would serve a push to any branch (dev-toolchain#129).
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
# Prints the length of the quoted scalar a string starts with, quotes
# included. The one place that finds where a quoted scalar ends: in single
# quotes '' is a quote, in double quotes a backslash escapes the next
# character.
# Arguments:
#   A string starting with ' or ".
# Outputs:
#   The length to stdout.
# Returns:
#   1 when the scalar never closes.
#######################################
quoted_len() {
  local s="$1" q="${1:0:1}" i c
  for ((i = 1; i < ${#s}; i++)); do
    c="${s:i:1}"
    if [[ "${q}" == '"' && "${c}" == \\ ]]; then
      i=$((i + 1))
    elif [[ "${c}" != "${q}" ]]; then
      continue
    elif [[ "${q}" == "'" && "${s:i+1:1}" == "'" ]]; then
      i=$((i + 1))
    else
      printf '%d\n' $((i + 1))
      return 0
    fi
  done
  return 1
}

#######################################
# Prints a value without the one pair of quotes around all of it; in single
# quotes '' becomes '. A value that is not one quoted scalar prints as is.
# Arguments:
#   The value.
#######################################
unquote() {
  local raw="$1" q="${1:0:1}" n
  # A quote in a variable: bash 3.2 keeps the backslash of \' in a
  # ${var//pattern/replacement}, so 'it''s' would read as it\'s.
  local sq="'"
  if [[ "${q}" == [\'\"] ]] && n="$(quoted_len "${raw}")" \
    && ((n == ${#raw})); then
    raw="${raw:1:${#raw}-2}"
    [[ "${q}" != "'" ]] || raw="${raw//${sq}${sq}/${sq}}"
  fi
  printf '%s\n' "${raw}"
}

#######################################
# Prints the runner a runs-on value gives for one trigger.
# Arguments:
#   The runs-on value, the event name, and CI_RUNNER ('' for unset). One
#   pair of quotes around it is dropped first (see unquote), so a quoted
#   expression (`"${{ ... }}"`, as a flow mapping needs) is still one.
# Outputs:
#   The runner label to stdout; errors to stderr.
#######################################
runner_for() {
  local raw expr_re='^\$\{\{(.*)\}\}$'
  EVENT="$2"
  RUNNER="$3"
  raw="$(unquote "$1")"
  if [[ ! "${raw}" =~ ${expr_re} ]]; then
    printf '%s\n' "${raw}"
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
# Tracks whether the next character starts a value, where a quote opens a
# quoted scalar: at the start of the line, or after `,`, `[` or `{`, or
# after `:` or a block list's `-` with a blank or the line's end after it,
# and any blanks. After a quoted key (a closing quote, then any blanks),
# `:` starts a value even with no blank after it (`{"a":"b"}`). After a
# plain scalar, a `:` with no blank after it is text, and a `-` with no
# blank after it starts a plain scalar. Elsewhere (as in `don't`,
# `rock 'n roll`, `a:'b` or `-'x`) a quote is text.
# Globals:
#   at_start: 1 at a value's start, '' elsewhere; the caller's local, set
#     from the character.
#   after_quote: 1 after a closing quote and any blanks, '' elsewhere;
#     the caller's local.
# Arguments:
#   A character outside quotes, then the character after it ('' at the
#   line's end), then 1 if the character is a quote that closes a quoted
#   scalar (it counts as text).
#######################################
track_start() {
  local after="${after_quote}"
  [[ "$1" != [[:space:]] ]] || return 0
  after_quote="${3:-}"
  case "$1$2" in
    - | -[[:space:]]) ;;
    : | :[[:space:]] | ,* | '['* | '{'*) at_start=1 ;;
    :*) at_start="${after}" ;;
    *) at_start='' ;;
  esac
}

#######################################
# Prints a workflow line without its comment and trailing blanks.
# Arguments:
#   The line.
# Outputs:
#   The line up to a '#' at its start or after a blank, outside quotes. In
#   single quotes '' is a quote; in double quotes a backslash escapes the
#   next character.
#######################################
strip_comment() {
  local s="$1" i c prev=' ' quote='' at_start=1 after_quote='' closed
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    closed=''
    if [[ "${quote}" == '"' && "${c}" == \\ ]] \
      || [[ "${quote}" == "'" && "${s:i:2}" == "''" ]]; then
      i=$((i + 1))
    elif [[ -n "${quote}" ]]; then
      [[ "${c}" != "${quote}" ]] || { quote='' && closed=1; }
    elif [[ "${c}" == '#' && "${prev}" == [[:space:]] ]]; then
      s="${s:0:i}"
      break
    elif [[ "${c}" == [\'\"] && -n "${at_start}" ]]; then
      quote="${c}"
    fi
    [[ -n "${quote}" ]] || track_start "${c}" "${s:i+1:1}" "${closed}"
    prev="${c}"
  done
  trim_blanks "${s}"
}

#######################################
# Prints the value of each runs-on key on one workflow line.
# Arguments:
#   The line, without its comment.
# Outputs:
#   One value per line, trimmed. runs-on counts only as a mapping key,
#   plain or quoted: first on a block line after its indent, or after the
#   `{` or a `,` of a flow mapping (`b: {name: x, runs-on: y}`), where the
#   value ends at its `,` or `}`, after an expression's `}}` or a quoted
#   value's closing quote. Elsewhere (a step's name, a script line) it is
#   text.
#######################################
runs_on_values() {
  local line="$1" i c value rest stack='' last='' quote='' at_start=1
  local after_quote='' closed
  local key="(runs-on|\"runs-on\"|'runs-on')[[:space:]]*:"
  # shellcheck disable=SC2016  # a literal ${{, not an expansion.
  local open='${{'
  if [[ "${line}" =~ ^[[:space:]]*${key}([[:space:]].*)?$ ]]; then
    trim_blanks "${BASH_REMATCH[2]}"
    return 0
  fi
  for ((i = 0; i < ${#line}; i++)); do
    c="${line:i:1}"
    closed=''
    if [[ "${quote}" == '"' && "${c}" == \\ ]] \
      || [[ "${quote}" == "'" && "${line:i:2}" == "''" ]]; then
      i=$((i + 1))
      continue
    elif [[ -n "${quote}" ]]; then
      [[ "${c}" != "${quote}" ]] || { quote='' && closed=1; }
    elif [[ "${line:i:3}" == "${open}" ]]; then
      # An expression is one value: its braces are not the mapping's.
      rest="${line:i}"
      [[ "${rest}" == *'}}'* ]] || break
      rest="${rest#*\}\}}"
      i=$((${#line} - ${#rest} - 1))
      c='}'
    elif [[ "${stack}" == *'{' && ("${last}" == '{' || "${last}" == ',') ]] \
      && [[ "${line:i}" =~ ^${key}(.*)$ ]]; then
      value="$(trim_blanks "${BASH_REMATCH[2]}")"
      case "${value}" in
        "${open}"*)
          rest="${value#*\}\}}"
          value="${value%"${rest}"}"
          ;;
        \'* | '"'*)
          # Up to the closing quote; an unclosed one keeps the rest.
          ! rest="$(quoted_len "${value}")" || value="${value:0:rest}"
          ;;
        *) value="${value%%[,\}]*}" ;;
      esac
      trim_blanks "${value}"
    elif [[ "${c}" == [\'\"] && -n "${at_start}" ]]; then
      quote="${c}"
    elif [[ "${c}" == [\{\[] ]]; then
      stack+="${c}"
    elif [[ "${c}" == [\}\]] ]]; then
      stack="${stack%?}"
    fi
    [[ -n "${quote}" ]] || track_start "${c}" "${line:i+1:1}" "${closed}"
    [[ "${c}" == [[:space:]] ]] || last="${c}"
  done
}

#######################################
# Prints a string without its leading and trailing blanks.
# Arguments:
#   The string.
#######################################
trim_blanks() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  printf '%s\n' "${s%"${s##*[![:space:]]}"}"
}

#######################################
# Prints the items of a one-line flow mapping or list, one per line.
# Arguments:
#   The text, `{...}` or `[...]`, with nothing after its closing bracket.
# Outputs:
#   Each top-level item, trimmed; a quoted comma or bracket does not split.
# Returns:
#   1 when the brackets or quotes do not balance on the line.
#######################################
flow_items() {
  local s="$1" i c item='' depth=0 quote=''
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    if [[ -n "${quote}" ]]; then
      [[ "${c}" != "${quote}" ]] || quote=''
    elif [[ "${c}" == \' || "${c}" == '"' ]]; then
      quote="${c}"
    elif [[ "${c}" == '{' || "${c}" == '[' ]]; then
      depth=$((depth + 1))
      ((depth == 1)) && continue
    elif [[ "${c}" == '}' || "${c}" == ']' ]]; then
      depth=$((depth - 1))
      if ((depth == 0)); then
        ((i == ${#s} - 1)) || return 1
        break
      fi
    elif [[ "${c}" == ',' ]] && ((depth == 1)); then
      trim "${item}"
      item=''
      continue
    fi
    item+="${c}"
  done
  [[ -z "${quote}" ]] && ((depth == 0)) || return 1
  [[ -z "${item//[[:space:]]/}" ]] || trim "${item}"
}

#######################################
# Prints a string without its leading and trailing blanks or quotes.
# Arguments:
#   The string.
#######################################
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  s="${s#[\'\"]}"
  printf '%s\n' "${s%[\'\"]}"
}

#######################################
# Succeeds when an inline push value is a main-only filter.
# Arguments:
#   The text after `push:`, trimmed: a flow mapping whose keys are
#   branches (which must be [main] or main) and optionally paths or
#   paths-ignore, which only narrow it. Anything else fails: empty,
#   null or {} run on every branch, and tags or branches-ignore widen it.
# Outputs:
#   Why not, to stdout.
#######################################
push_value_main_only() {
  local value="$1" items item key branches='' saw=0
  if [[ "${value}" != '{'* ]] || ! items="$(flow_items "${value}")"; then
    echo "push: ${value:-(empty)} is not a branches: [main] filter"
    return 1
  fi
  while IFS= read -r item; do
    [[ -n "${item}" ]] || continue
    key="$(trim "${item%%:*}")"
    case "${key}" in
      branches)
        saw=1
        branches="${item#*:}"
        ;;
      paths | paths-ignore) ;;
      *)
        echo "push: ${value} is not a branches: [main] filter"
        return 1
        ;;
    esac
  done <<<"${items}"
  branches="${branches//[\[\]\{\}\'\" ]/}"
  if ((saw == 0)) || [[ "${branches}" != main ]]; then
    echo "push runs on ${branches:-every branch}, not only main"
    return 1
  fi
}

#######################################
# Succeeds when a one-line flow-style `on:` value runs push only on main.
# Arguments:
#   The text after `on:`, trimmed.
# Outputs:
#   Why not, to stdout.
#######################################
on_value_main_only() {
  local value="$1" items item key
  case "${value}" in
    '{'*)
      if ! items="$(flow_items "${value}")"; then
        echo "on: ${value} is not one complete flow mapping"
        return 1
      fi
      while IFS= read -r item; do
        key="$(trim "${item%%:*}")"
        [[ "${key}" == push ]] || continue
        push_value_main_only "$(trim "${item#*:}")" || return 1
      done <<<"${items}"
      ;;
    *push*)
      echo "on: ${value} has push with no branch filter"
      return 1
      ;;
  esac
}

#######################################
# Prints a node's text without the anchors and tags before it.
# Arguments:
#   The text, trimmed (`&t !!str push` prints push).
#######################################
drop_props() {
  local s="$1" re='^[&!][^[:space:]]*[[:space:]]*(.*)$'
  while [[ "${s}" =~ ${re} ]]; do
    s="${BASH_REMATCH[1]}"
  done
  printf '%s\n' "${s}"
}

#######################################
# Succeeds when a workflow line starts a node the on: reader cannot follow:
# an alias (`*x`), an anchor or tag with more after it (`&k push:`,
# `!!str on:`), or a complex key (`? on`). Each can make a key mean
# something else than its text. Anchors and tags alone on their line, and
# block list dashes before them, are skipped.
# Arguments:
#   The line.
#######################################
unreadable_node() {
  local s
  s="$(trim_blanks "$1")"
  while [[ "${s}" == -[[:space:]]* ]]; do
    s="$(trim_blanks "${s#-}")"
  done
  case "${s}" in
    '&'* | '!'*) [[ -n "$(drop_props "${s}")" ]] ;;
    '*'* | '?' | '?'[[:space:]]*) true ;;
    *) false ;;
  esac
}

#######################################
# Succeeds when the workflow's push trigger, if any, runs only on main.
# Reads the top-level `on:` (plain or quoted, with or without spaces
# before its colon: `on :`), at the indent of the workflow's first key,
# which need not be column 0; "indented" below means past that indent. As
# a flow mapping on one line, or as a block whose first indented key sets
# the indent of the triggers, push must carry `branches: [main]` (flow or
# block list; a flow list is read on over later lines until it closes),
# with paths or paths-ignore beside it in the flow form. A list of
# triggers, flow or block, that names push runs it on every branch. When
# `on:` has no value on its own line, the value may sit on the next,
# indented: a flow list or mapping, or a plain or quoted scalar (`on:`
# then `  push` is `on: push`, push on every branch). Anchors and tags
# before the value (`on: &t`, `on: !!str`) are skipped, so with nothing
# else on the line the value is on the next. A block scalar (`on: >-` or
# `|-`, on on:'s line or the next) is the indented lines below it, read
# as one plain value. A flow list may go on over several lines
# (`on: [pull_request,` then `  push]`), at any indent, even column 0: it
# is read whole, and one that never closes fails. What the reader cannot
# follow fails as a class (see unreadable_node): on a top-level line or
# one inside on:, an alias, an anchor or tag before a key, and a complex
# key (`? on`); also an alias as on:'s value, and a leading byte order
# mark, which hides the first key from this reader.
# Globals:
#   WORKFLOW
# Outputs:
#   Why not, to stdout.
#######################################
push_on_main_only() {
  local line in_on=0 indent='' in_push=0 saw_push=0 in_branches=0 flow=''
  local branches='' key_re='^([[:space:]]*)([^[:space:]-][^:]*):(.*)$'
  local item_re='^([[:space:]]*)-[[:space:]]*(.*)$'
  local on_empty=0 value root='' have_root='' ind deeper
  local doc_re='^(---|[.][.][.])([[:space:]]|$)|^%'
  local quoted_re="^(\"[^\"]*\"|'[^']*')\$" colon_re=':([[:space:]]|$)'
  local block_re='^[|>][-+0-9]*$' block=0 text='' open_branches=0
  local bom=$'\xef\xbb\xbf' first=1
  while IFS= read -r line; do
    if ((first)) && [[ "${line}" == "${bom}"* ]]; then
      echo 'the workflow starts with a byte order mark'
      return 1
    fi
    first=0
    line="${line%%#*}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -n "${line}" ]] || continue
    # The top-level mapping sits at its first key's indent, whatever it is
    # (not a directive's or a document marker's). deeper: indented more.
    ind="${line%%[![:space:]]*}"
    if [[ -z "${have_root}" && ! "${line}" =~ ${doc_re} ]]; then
      root="${ind}"
      have_root=1
    fi
    deeper=''
    ((${#ind} <= ${#root})) || deeper=1
    # The rest of an open flow list, at any indent (YAML reads on until
    # the list closes): read it whole once it closes.
    if [[ -n "${flow}" ]]; then
      flow+=" $(trim_blanks "${line}")"
      flow_items "${flow}" >/dev/null || continue
      on_value_main_only "${flow}" || return 1
      flow=''
      continue
    fi
    # The rest of push's open flow list of branches, at any indent.
    if ((open_branches)); then
      branches+=" $(trim_blanks "${line}")"
      flow_items "${branches}" >/dev/null || continue
      open_branches=0
      continue
    fi
    # The lines of a block scalar (`on: >-`), up to the next line that is
    # not indented past the top level: one string, read like a plain value.
    if ((block)); then
      if [[ -n "${deeper}" ]]; then
        text+=" $(trim_blanks "${line}")"
        continue
      fi
      block=0
      on_value_main_only "$(trim_blanks "${text}")" || return 1
    fi
    # What this reader cannot follow: on a top-level line, or inside on:.
    if [[ -z "${deeper}" ]] || ((in_on || on_empty)); then
      if unreadable_node "${line}"; then
        echo "on: cannot be read past: $(trim_blanks "${line}")"
        return 1
      fi
    fi
    # on:'s value on the next line, when on: has none on its own line: a
    # flow list or mapping, or a plain or quoted scalar (`on:` then
    # `  push` is `on: push`), or a block scalar. A key or a block list's
    # item is not one. Only an anchor or a tag leaves it to the next line.
    if ((on_empty)); then
      on_empty=0
      value=''
      [[ -z "${deeper}" ]] || value="$(drop_props "$(trim_blanks "${line}")")"
      if [[ -z "${value}" && -n "${deeper}" ]]; then
        on_empty=1
        continue
      elif [[ "${value}" =~ ${block_re} ]]; then
        in_on=0
        block=1
        text=''
        continue
      fi
      case "${value}" in
        - | -[[:space:]]*) value='' ;;
        '['* | '{'*) ;;
        *)
          [[ "${value}" =~ ${quoted_re} || ! "${value}" =~ ${colon_re} ]] \
            || value=''
          ;;
      esac
      if [[ -n "${value}" ]]; then
        in_on=0
        flow="${value}"
        if [[ "${flow}" != '['* ]] || flow_items "${flow}" >/dev/null; then
          on_value_main_only "${flow}" || return 1
          flow=''
        fi
        continue
      fi
    fi
    # An item of a block list: one of push's branches, or a trigger.
    if ((in_on)) && [[ "${line}" =~ ${item_re} ]]; then
      if ((in_branches)) && [[ -n "${deeper}" ]]; then
        branches+="${branches:+,}${BASH_REMATCH[2]}"
        continue
      fi
      # A trigger sits at the indent of on:'s first entry.
      [[ -n "${indent}" ]] || indent="${BASH_REMATCH[1]}"
      if [[ "${BASH_REMATCH[1]}" == "${indent}" ]] \
        && [[ "$(trim "${BASH_REMATCH[2]}")" == push ]]; then
        echo "on: lists push with no branch filter"
        return 1
      fi
      continue
    fi
    if [[ -z "${deeper}" ]]; then
      in_on=0
      if [[ "${line#"${ind}"}" =~ ^(on|\"on\"|\'on\')[[:space:]]*:(.*)$ ]]; then
        in_on=1
        value="$(drop_props "$(trim_blanks "${BASH_REMATCH[2]}")")"
        if [[ "${value}" == '*'* ]]; then
          echo "on: ${value} is an alias"
          return 1
        fi
        if [[ "${value}" =~ ${block_re} ]]; then
          in_on=0
          block=1
          text=''
          continue
        fi
        flow="$(trim "${value}")"
        [[ -n "${flow}" ]] || on_empty=1
        if [[ "${flow}" != '['* ]] || flow_items "${flow}" >/dev/null; then
          on_value_main_only "${flow}" || return 1
          flow=''
        fi
      fi
      continue
    fi
    ((in_on)) || continue
    [[ "${line}" =~ ${key_re} ]] || continue
    [[ -n "${indent}" ]] || indent="${BASH_REMATCH[1]}"
    if [[ "${BASH_REMATCH[1]}" == "${indent}" ]]; then
      in_push=0
      in_branches=0
      [[ "$(trim "${BASH_REMATCH[2]}")" == push ]] || continue
      in_push=1
      saw_push=1
      branches="$(trim "${BASH_REMATCH[3]}")"
      if [[ -n "${branches}" ]]; then
        push_value_main_only "${branches}" || return 1
        branches=main
      fi
      continue
    fi
    ((in_push)) || continue
    in_branches=0
    if [[ "${BASH_REMATCH[2]}" == branches ]]; then
      in_branches=1
      branches="$(trim_blanks "${BASH_REMATCH[3]}")"
      [[ "${branches}" != '['* ]] || flow_items "${branches}" >/dev/null \
        || open_branches=1
    fi
  done <"${WORKFLOW}"
  if ((open_branches)); then
    echo "push: branches: ${branches%% *} ... is a flow list that never closes"
    return 1
  fi
  if [[ -n "${flow}" ]]; then
    echo "on: ${flow%% *} ... is a flow list that never closes"
    return 1
  fi
  if ((block)); then
    on_value_main_only "$(trim_blanks "${text}")" || return 1
  fi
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
  # Block and flow style alike; a comment is not a job's.
  while IFS= read -r line; do
    [[ "${line}" == *runs-on* ]] || continue
    while IFS= read -r value; do
      found=$((found + 1))
      expect "${value}" pull_request self-hosted macos-latest
      expect "${value}" pull_request '' macos-latest
      expect "${value}" push self-hosted self-hosted
      expect "${value}" push '' macos-latest
    done < <(runs_on_values "$(strip_comment "${line}")")
  done <"${WORKFLOW}"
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
