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
# otherwise CI_RUNNER could serve a push to another branch or a tag
# (dev-toolchain#129, #96).
# First, YAML these readers cannot follow fails as a class (#91): an alias,
# a merge or complex key, an anchor or tag before a node, an escape in a
# double-quoted string, a repeated key (see yaml_readable).
# Keep the push filter literal. Even when limited to main, a push: &p
# mapping above branches: [main] and a branches: &b [main] list are
# deliberately rejected (#75). Remove the anchors so the checker can
# verify the branch restriction without resolving YAML references.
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
  # Indentation still places the key or list item in its parent block.
  printf '%s\n' "${s%"${s##*[![:space:]]}"}"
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
  local s="$1" i c item='' depth=0 length at_start=1 after_quote=''
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    if [[ "${c}" == [\'\"] && -n "${at_start}" ]]; then
      length="$(quoted_len "${s:i}")" || return 1
      item+="${s:i:length}"
      i=$((i + length - 1))
      track_start "${c}" "${s:i+1:1}" 1
      continue
    fi
    track_start "${c}" "${s:i+1:1}"
    if [[ "${c}" == '{' || "${c}" == '[' ]]; then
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
  ((depth == 0)) || return 1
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
#   null or {} run on every branch. Reject both tags and tags-ignore (#96).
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
# with no tags or tags-ignore alongside it in either form (#96).
# The flow form also accepts paths or paths-ignore. A list of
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
#   WORKFLOW, YCONT (line numbers marked by yaml_readable)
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
  local tag_filter_re="^[[:space:]]*(tags(-ignore)?|'tags(-ignore)?'|"
  tag_filter_re+="\"tags(-ignore)?\")[[:space:]]*:([[:space:]]|$)"
  local n=0
  local events=0 dash_indent=0 mapping_col=-1
  local push_item_re="^(push|'push'|\"push\")([[:space:]]*:.*)?\$"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    if ((first)) && [[ "${line}" == "${bom}"* ]]; then
      echo 'the workflow starts with a byte order mark'
      return 1
    fi
    first=0
    if [[ "${line}" == *#* ]]; then line="$(strip_comment "${line}")"; fi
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
    # Only a dash directly under on: starts a trigger list (#99).
    # The event name may follow its dash, anchor or block indicator on
    # another line. Check those lines before skipping scalar contents.
    # An indentless list ends at the next root key, not at its next dash.
    if ((on_empty)) && [[ "${line}" =~ ${item_re} ]]; then
      events=1
      dash_indent="${#ind}"
      on_empty=0
      in_on=0
    fi
    if ((events)); then
      # A mapping value can continue at any column. Its contents
      # neither end the list nor name a new event. A scalar event
      # itself can still have its name on a continuation line.
      if ((mapping_col >= 0)) && [[ -n "${YCONT[n]:-}" ]]; then
        continue
      fi
      if [[ "${line}" =~ ${item_re} ]] && ((${#ind} == dash_indent)); then
        value="${BASH_REMATCH[2]}"
        mapping_col=-1
      elif [[ -n "${deeper}" ]]; then
        # A mapping item may have sibling event keys. Names farther
        # in belong to that event, for example branches or paths.
        ((mapping_col < 0 || ${#ind} <= mapping_col)) || continue
        value="${line#"${ind}"}"
      else
        events=0
      fi
      if ((events)); then
        if [[ "${value}" =~ ${colon_re} ]]; then
          mapping_col=$((${#line} - ${#value}))
        fi
        if [[ "${value}" =~ ${push_item_re} ]]; then
          echo "on: lists push with no branch filter"
          return 1
        fi
        continue
      fi
    fi
    # Elsewhere the contents of a scalar or a flow collection cannot
    # change trigger context, even at column zero. Use the YAML scanner's
    # node boundaries instead of guessing from brackets in the text.
    [[ -z "${YCONT[n]:-}" ]] || continue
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
    # A flow list or mapping can start on the line below its key.
    if ((in_on)) && [[ "${line#"${ind}"}" == [\[\{]* ]]; then
      value="${line#"${ind}"}"
      if ((in_branches)) && [[ "${value}" == '['* ]]; then
        branches="${value}"
        flow_items "${branches}" >/dev/null || open_branches=1
      fi
      continue
    fi
    # A list inside a trigger mapping, such as push's branches.
    if ((in_on)) && [[ "${line}" =~ ${item_re} ]]; then
      if ((in_branches)) && [[ -n "${deeper}" ]]; then
        branches+="${branches:+,}${BASH_REMATCH[2]}"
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
    # As in flow mappings, reject tag filters. A colon inside a path
    # such as tags:x is not the separator after a block key.
    elif [[ "${line}" =~ ${tag_filter_re} ]]; then
      echo "push must not have a tag filter"
      return 1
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

# Scanner state for yaml_readable (#91): the line, the position in it, why
# the workflow cannot be read, the open flow depth, and the flow position
# (YNODE is 1 before a node, 2 after a quoted scalar, 0 elsewhere).
YL=''
YP=0
YWHY=''
YDEPTH=0
YNODE=0
# Physical continuation lines of a scalar or flow collection.
YCONT=()

# Moves YP past blanks.
y_blanks() {
  while [[ "${YL:YP:1}" == [[:blank:]] ]]; do
    YP=$((YP + 1))
  done
}

# Succeeds when nothing but blanks or a comment is left at YP.
y_rest_empty() {
  local rest="${YL:YP}"
  rest="${rest#"${rest%%[![:blank:]]*}"}"
  [[ -z "${rest}" || "${rest}" == '#'* ]]
}

#######################################
# Moves YP past the quoted string that starts there. A backslash in double
# quotes (an escape, which makes the text mean something else) and a
# string that goes on past its line fail.
# Globals:
#   YL, YP, YWHY
#######################################
y_quoted() {
  local q="${YL:YP:1}" c
  YP=$((YP + 1))
  while ((YP < ${#YL})); do
    c="${YL:YP:1}"
    YP=$((YP + 1))
    if [[ "${q}" == '"' && "${c}" == "\\" ]]; then
      YWHY='an escape in a double-quoted string'
      return 1
    fi
    if [[ "${c}" == "${q}" ]]; then
      [[ "${q}${YL:YP:1}" == "''" ]] || return 0
      YP=$((YP + 1))
    fi
  done
  YWHY='a quoted string that goes on past its line'
  return 1
}

#######################################
# Checks the start of a node at YP (after blanks). An alias, a complex key
# (`? k`) and a merge key (`<<:`) fail; so does an anchor or tag with more
# after it on the line, or any anchor or tag in a flow collection. An
# anchor or tag alone on its line is left to the reader (the node is on
# the lines below), and YP moves to the end of the line.
# Globals:
#   YL, YP, YWHY
# Arguments:
#   1 inside a flow collection, else 0.
#######################################
y_node_start() {
  local rest="${YL:YP}" merge_re='^<<[[:blank:]]*:'
  case "${rest}" in
    '*'*) YWHY='an alias' ;;
    '?' | '?'[[:blank:]]*) YWHY='a complex key (? key)' ;;
    '!'*) YWHY='a tag' ;;
    '&'*)
      if (($1)); then
        YWHY='an anchor in a flow collection'
      else
        while [[ -n "${YL:YP:1}" && "${YL:YP:1}" != [[:blank:]] ]]; do
          YP=$((YP + 1))
        done
        y_rest_empty && YP=${#YL} && return 0
        YWHY='an anchor before a node'
      fi
      ;;
    *)
      [[ "${rest}" =~ ${merge_re} ]] || return 0
      YWHY='a merge key (<<:)'
      ;;
  esac
  return 1
}

#######################################
# Reads a flow collection from YP to the end of the line; YDEPTH and YNODE
# carry it over to the next line while it is open. Each node in it is
# checked by y_node_start.
# Globals:
#   YL, YP, YWHY, YDEPTH, YNODE
#######################################
y_flow() {
  local c
  while :; do
    y_blanks
    ((YP < ${#YL})) || return 0
    c="${YL:YP:1}"
    # A comment after a comma leaves the next node on the next line.
    [[ "${c}" != '#' || "${YL:YP-1:1}" != [[:blank:]] ]] || return 0
    if ((YNODE == 2)); then
      # After a quoted key a colon starts a value even without a space.
      YNODE=0
      if [[ "${c}" == : ]]; then
        YNODE=1
        YP=$((YP + 1))
        continue
      fi
    elif ((YNODE)); then
      y_node_start 1 || return 1
      YNODE=0
      if [[ "${c}" == [\"\'] ]]; then
        y_quoted || return 1
        YNODE=2
        continue
      fi
    fi
    case "${c}" in
      '[' | '{')
        YDEPTH=$((YDEPTH + 1))
        YNODE=1
        ;;
      ']' | '}')
        YDEPTH=$((YDEPTH - 1))
        if ((YDEPTH == 0)); then
          YP=$((YP + 1))
          return 0
        fi
        ;;
      ',') YNODE=1 ;;
      ':') [[ "${YL:YP+1:1}" != [![:blank:]] ]] && YNODE=1 ;;
    esac
    YP=$((YP + 1))
  done
}

#######################################
# Succeeds when every line of the workflow is YAML this reader can follow:
# by its rule, anything else fails. Outside comments and continuation
# lines of scalars, each node is checked where it starts: on a line,
# after a list dash, after a key's colon and inside a flow collection (see
# y_node_start); a double-quoted string may hold no escape (y_quoted); and
# no block mapping may repeat a key, plain or quoted, since the last one
# would win.
# Globals:
#   WORKFLOW, YL, YP, YWHY, YDEPTH, YNODE, YCONT
#   Records continuation lines in YCONT and any error in YWHY.
#######################################
yaml_readable() {
  local n=0 body=-1 ind col dash_col dashed key rest i qend
  local parent=-1 above
  local key_re='^([^:]*[^[:blank:]:])[[:blank:]]*:([[:blank:]]|$)'
  local separator_re=':([[:blank:]]|$)'
  local doc_re='^(---|[.][.][.])([[:blank:]]|$)|^%'
  local key_ind=() key_set=()
  YCONT=()
  YWHY=''
  YDEPTH=0
  YNODE=0
  while IFS= read -r YL || [[ -n "${YL}" ]]; do
    n=$((n + 1))
    YWHY=''
    # YAML breaks a line at a CR, NEL, LS or PS too, so one inside a line
    # (a comment's included) could hide a key from this reader. A CR that
    # ends the line (CRLF) is a plain line end.
    YL="${YL%$'\r'}"
    case "${YL}" in
      *$'\r'* | *$'\xc2\x85'* | *$'\xe2\x80\xa8'* | *$'\xe2\x80\xa9'*)
        YWHY='a line break (CR, NEL, LS or PS) inside a line'
        break
        ;;
    esac
    YP=0
    y_blanks
    ind="${YP}"
    y_rest_empty && continue
    if ((body >= 0 && ind > body)); then
      YCONT[n]=1
      continue
    fi
    body=-1
    if ((YDEPTH > 0)); then
      YCONT[n]=1
      y_flow || break
      continue
    fi
    if [[ "${YL}" =~ ${doc_re} ]]; then
      YP=3
      y_rest_empty || [[ "${YL}" == %* ]] && continue
      YWHY='a node on a document marker line'
      break
    fi
    # A key or bare dash can introduce a value on a later line. Keep
    # its column across blank and comment lines until that value starts.
    above="${parent}"
    parent=-1
    dashed=0
    while [[ "${YL:YP:1}" == - && "${YL:YP+1:1}" != [![:blank:]] ]]; do
      dash_col="${YP}"
      dashed=1
      YP=$((YP + 1))
      y_blanks
    done
    # A list item starts a new mapping: forget the keys below its dash.
    if ((dashed)); then
      i=$((${#key_ind[@]} - 1))
      while ((i >= 0)) && ((key_ind[i] > dash_col)); do
        unset "key_ind[i]" "key_set[i]"
        i=$((i - 1))
      done
      parent="${dash_col}"
      y_rest_empty && continue
    fi
    y_node_start 0 || break
    if ((YP >= ${#YL})); then
      # An anchor on a separate line still belongs to the same parent.
      ((dashed)) || parent="${above}"
      continue
    fi
    col="${YP}"
    key=''
    case "${YL:YP:1}" in
      '[' | '{')
        YNODE=0
        y_flow || break
        continue
        ;;
      [\"\'])
        y_quoted || break
        qend="${YP}"
        y_blanks
        if [[ "${YL:YP:1}" == : && "${YL:YP+1:1}" != [![:blank:]] ]]; then
          key="${YL:col+1:qend-col-2}"
          YP=$((YP + 1))
        fi
        ;;
      *)
        rest="${YL:YP}"
        # A plain key, not text in a comment that holds a colon.
        if [[ "${rest}" =~ ${key_re} ]] \
          && [[ "${BASH_REMATCH[1]}" != *' #'* ]]; then
          key="${BASH_REMATCH[1]}"
          YP=$((YP + ${#BASH_REMATCH[0]}))
        elif [[ "${rest}" =~ ${separator_re} ]] \
          && [[ "$(strip_comment "${rest}")" =~ ${separator_re} ]]; then
          # A mapping we cannot parse (for instance a:b: c) is not a
          # continued scalar. Its siblings still have to be checked.
          YWHY='a plain mapping key this reader cannot follow'
          break
        elif ((dashed)); then
          body="${dash_col}"
        elif ((above >= 0 && ind > above)); then
          # The first line can be farther in than later lines. Only
          # a return to the parent column ends the scalar.
          body="${above}"
        elif ((ind > 0)); then
          body=$((ind - 1))
        fi
        ;;
    esac
    [[ -n "${key}" ]] || continue
    case "${key}" in
      yes | Yes | YES | true | True | TRUE | on | On | ON) key='(true)' ;;
      no | No | NO | false | False | FALSE | off | Off | OFF) key='(false)' ;;
    esac
    # A repeated key: the keys of the mapping at each open indent.
    i=$((${#key_ind[@]} - 1))
    while ((i >= 0)) && ((key_ind[i] > col)); do
      unset "key_ind[i]" "key_set[i]"
      i=$((i - 1))
    done
    if ((i >= 0)) && ((key_ind[i] == col)); then
      if [[ "${key_set[i]}" == *"|${key}|"* ]]; then
        YWHY="the key ${key} repeated"
        break
      fi
      key_set[i]+="${key}|"
    else
      i=$((i + 1))
      key_ind[i]="${col}"
      key_set[i]="|${key}|"
    fi
    parent="${col}"
    y_blanks
    y_rest_empty && continue
    y_node_start 0 || break
    ((YP < ${#YL})) || continue
    case "${YL:YP:1}" in
      '[' | '{')
        YNODE=0
        y_flow || break
        ;;
      [\"\']) y_quoted || break ;;
      # Plain scalars, like literal and folded ones, can continue below
      # the key. A bracket in that text does not open a flow collection.
      *) body="${col}" ;;
    esac
  done <"${WORKFLOW}"
  if [[ -n "${YWHY}" ]]; then
    YWHY="line ${n}: ${YWHY}"
    return 1
  fi
  if ((YDEPTH > 0)); then
    YWHY='a flow collection that never closes'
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
  # YAML the readers below cannot follow fails as a class (#91).
  if yaml_readable; then
    printf 'ok    the workflow is YAML this test can read\n'
  else
    printf 'FAIL  %s\n' "${YWHY}"
    failures=$((failures + 1))
  fi
  # CI_RUNNER may serve a push only if push runs on main alone.
  if why="$(push_on_main_only)"; then
    printf 'ok    push runs only on main\n'
  else
    printf 'FAIL  %s\n' "${why}"
    failures=$((failures + 1))
  fi
  # Block and flow style alike; a comment is not a job's.
  while IFS= read -r line || [[ -n "${line}" ]]; do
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
