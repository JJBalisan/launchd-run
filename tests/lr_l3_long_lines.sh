#!/bin/bash
#
# Checks for #68: an audit log whose lines are long enough that its last
# 100000 lines still pass 16 MB is cut by bytes as well, at a line break,
# so the next run does not trim it again. Loads the harness from run.sh
# without running its suite.
#
#   bash tests/lr_l3_long_lines.sh     # also under /bin/bash 3.2

# The harness globals come from the eval, which shellcheck cannot follow.
# shellcheck disable=SC2034,SC2154
eval "$(/usr/bin/sed '/^main "\$@"$/d' "$(dirname "$0")/run.sh")"

# Writes N audit-shaped lines of 189 bytes each as the case's log.
lr68_seed_long() {
  awk -v n="$1" 'BEGIN {
    for (i = 1; i <= n; i++) {
      printf "2026-01-01 00:00:00  seed%-34s line %06d %116s\n", "", i, "x"
    }
  }' >"${CASE_LOG}"
}

lr68_bytes() { wc -c <"${CASE_LOG}" | tr -d ' '; }

# The log is at most N bytes.
lr68_at_most() { [ "$(lr68_bytes)" -le "$1" ]; }

# The log is at least N bytes.
lr68_at_least() { [ "$(lr68_bytes)" -ge "$1" ]; }

# Exactly N lines of the log mention a trim.
lr68_trims_are() {
  [ "$(grep -c 'audit log trimmed' "${CASE_LOG}")" -eq "$1" ]
}

# Every line of the log is whole: a seed line or a wrapper line, each
# starting with its timestamp.
lr68_lines_whole() {
  local n
  n="$(grep -c -v -E '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} ' \
    "${CASE_LOG}")" || true
  [ "${n}" -eq 0 ]
}

test_lr68_long_lines() {
  echo '# #68: 100000 lines of 189 bytes, 18.9 MB'
  new_case
  lr68_seed_long 100000
  check '#68: seed is 18900000 bytes' [ "$(lr68_bytes)" -eq 18900000 ]
  run_wrap job -- /usr/bin/true
  check '#68: first run: exit 0' rc_is 0
  check '#68: first run: under 16 MB after the trim' \
    lr68_at_most 16777216
  check '#68: first run: at most half of 16 MB of old lines kept' \
    lr68_at_most $((8388608 + 1000))
  check '#68: first run: one trim recorded' lr68_trims_are 1
  check '#68: first run: newest seed line kept' audit_has 'line 100000 '
  check '#68: first run: oldest seed line gone' audit_lacks 'line 000001 '
  check '#68: first run: no line cut in two' lr68_lines_whole
  check '#68: first run: no temp file left' logs_dir_has_only_audit

  run_wrap job -- /usr/bin/true
  check '#68: second run: exit 0' rc_is 0
  check '#68: second run: not trimmed again' lr68_trims_are 1
  check '#68: second run: newest seed line still kept' \
    audit_has 'line 100000 '
}

test_lr68_one_huge_line() {
  echo '# #68: a last line over 16 MB still leaves its tail'
  new_case
  seed_audit_lines 3
  {
    printf '2026-01-01 00:00:00  huge '
    head -c 17000000 /dev/zero | tr '\0' y
    echo
  } >>"${CASE_LOG}"
  check '#68 huge: seed over 16 MB' lr68_at_least 16777217
  run_wrap job -- /usr/bin/true
  check '#68 huge: exit 0' rc_is 0
  check '#68 huge: under 16 MB' lr68_at_most 16777216
  check '#68 huge: the tail of the long line is kept' \
    lr68_at_least 8388608
  check '#68 huge: the note says the first line was cut' \
    audit_has 'first line cut'
  check '#68 huge: this run logged' audit_has 'ok ('
}

main() {
  make_stubs
  echo "#68 checks (bash ${BASH_VERSION}) against ${WRAPPER}"
  test_lr68_long_lines
  test_lr68_one_huge_line
  printf '\n%d passed, %d failed\n' "${passes}" "${failures}"
  [ "${failures}" -eq 0 ]
}

main "$@"
