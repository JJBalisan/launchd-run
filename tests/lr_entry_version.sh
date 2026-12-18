#!/bin/bash
#
# The entry points without their version lib, under /bin/bash 3.2.
#
#   /bin/bash tests/lr_entry_version.sh
#
# launchd-run.sh and install.sh source lib/version.sh for repo_version and
# fall back to "unknown" when it is missing or unreadable (dev-toolchain#125
# and dev-toolchain#159). macOS's bash 3.2 exits on a `.` of a file it
# cannot read even after `||` once errexit or POSIX mode is on: install.sh
# runs under set -e, and the wrapper is in POSIX mode when POSIXLY_CORRECT
# is in its environment. So the lib is tested for first, and these cases
# check that each entry point still does its work and names the version
# "unknown".
#
# A lib that is readable but fails to source (a syntax error) is a separate
# case, decided by JJ on 18 Dec 2026 (PR #103): the wrapper still runs the
# job, passes its exit status through, leaves bash's error on stderr and
# logs the version as "broken". The installer exits non-zero and links
# nothing, so a checkout whose wrapper would log "broken" is not installed.
#
# Hermetic: each case copies the entry points into a temporary checkout with
# its own HOME; the real HOME, ~/.local/bin and the audit log are untouched.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/launchd-run-entry.XXXXXX")" || exit 2
TMP_ROOT="$(cd -P "${TMP_ROOT}" && pwd)" || exit 2
readonly TMP_ROOT
trap 'chmod -R u+rwx "${TMP_ROOT}"; command rm -rf "${TMP_ROOT}"' EXIT

failures=0
case_n=0

# Set by new_case.
CASE=''
SRC=''
# Set by run_in_case: stdout, stderr and the exit status.
OUT=''
ERR=''
STATUS=0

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
    printf '      exit %s\n      stdout: %s\n      stderr: %s\n' \
      "${STATUS}" "${OUT}" "${ERR}"
    failures=$((failures + 1))
  fi
}

equal() { [[ "$1" == "$2" ]]; }
contains() { [[ "$1" == *"$2"* ]]; }
present() { [[ -e "$1" ]]; }

#######################################
# Makes a checkout and an empty HOME, then takes the version lib away.
# Arguments:
#   "missing" to delete lib/version.sh, "unreadable" to chmod it 000,
#   "broken" to leave it readable with a syntax error in it.
# Returns:
#   1 when the lib stays readable (as root), so the case cannot run.
#######################################
new_case() {
  case_n=$((case_n + 1))
  CASE="${TMP_ROOT}/case ${case_n}"
  SRC="${CASE}/checkout"
  mkdir -p "${SRC}/lib" "${CASE}/home" || exit 2
  /bin/cp -f "${REPO}/install.sh" "${REPO}/launchd-run.sh" "${SRC}/" \
    || exit 2
  /bin/cp -f "${REPO}/lib/version.sh" "${SRC}/lib/" || exit 2
  chmod 755 "${SRC}/install.sh" "${SRC}/launchd-run.sh" || exit 2
  if [[ "$1" == missing ]]; then
    command rm -f "${SRC}/lib/version.sh" || exit 2
  elif [[ "$1" == broken ]]; then
    printf 'repo_version() { if ; then echo BAD; fi; }\n' \
      >"${SRC}/lib/version.sh" || exit 2
  else
    chmod 000 "${SRC}/lib/version.sh" || exit 2
    if [[ -r "${SRC}/lib/version.sh" ]]; then
      printf 'skip  %s: the lib stays readable for this user\n' "${CASE}"
      return 1
    fi
  fi
}

#######################################
# Runs one of the case's entry points under /bin/bash with the case's HOME,
# keeping stdout and stderr apart.
# Arguments:
#   NAME=value pairs for the environment, then "--", then the entry point
#   and its arguments.
#######################################
run_in_case() {
  local -a env_vars=()
  while [[ "$1" != "--" ]]; do
    env_vars+=("$1")
    shift
  done
  local entry="$2"
  shift 2
  OUT="$(env -i HOME="${CASE}/home" PATH=/usr/bin:/bin \
    ${env_vars[@]+"${env_vars[@]}"} /bin/bash "${SRC}/${entry}" "$@" \
    2>"${CASE}/stderr")"
  STATUS=$?
  ERR="$(cat "${CASE}/stderr")"
}

#######################################
# Checks an install from a checkout without a usable version lib.
# Arguments:
#   "missing" or "unreadable", as new_case.
#######################################
check_install() {
  local how="$1" link
  new_case "${how}" || return 0
  link="${CASE}/home/.local/bin/launchd-run.sh"
  run_in_case -- install.sh
  check "install, lib ${how}: exit 0" equal "${STATUS}" 0
  check "install, lib ${how}: version unknown" contains "${OUT}" \
    'installed launchd-run unknown'
  check "install, lib ${how}: link made" equal \
    "$(readlink "${link}" 2>/dev/null)" "${SRC}/launchd-run.sh"

  new_case "${how}" || return 0
  run_in_case REPO_VERSION=vPIN -- install.sh
  check "install, lib ${how}: REPO_VERSION still printed" contains \
    "${OUT}" 'installed launchd-run vPIN'
}

#######################################
# Checks the wrapper from a checkout without a usable version lib.
# Arguments:
#   "missing" or "unreadable", as new_case, then NAME=value pairs.
#######################################
check_wrapper() {
  local how="$1" desc marker log
  shift
  desc="wrapper, lib ${how}${1:+, $*}"
  new_case "${how}" || return 0
  marker="${CASE}/ran"
  log="${CASE}/home/Library/Logs/launchd-run.log"
  run_in_case "$@" -- launchd-run.sh t.entry -- /usr/bin/touch "${marker}"
  check "${desc}: exit 0" equal "${STATUS}" 0
  check "${desc}: job ran" present "${marker}"
  check "${desc}: start line names version unknown" contains \
    "$(cat "${log}" 2>/dev/null)" 'started: launchd-run unknown'
}

#######################################
# Checks the wrapper from a checkout whose lib is readable but broken.
# Arguments:
#   NAME=value pairs for the environment.
#######################################
check_wrapper_broken() {
  local desc="wrapper, lib broken${1:+, $*}" marker log
  new_case broken
  marker="${CASE}/ran"
  log="${CASE}/home/Library/Logs/launchd-run.log"
  run_in_case "$@" -- launchd-run.sh t.entry --after 99 -- \
    /bin/sh -c '/usr/bin/touch "$1"; exit 3' _ "${marker}"
  check "${desc}: job ran" present "${marker}"
  check "${desc}: exit is the job's" equal "${STATUS}" 3
  check "${desc}: start line names version broken" contains \
    "$(cat "${log}" 2>/dev/null)" 'started: launchd-run broken'
  check "${desc}: the parse error is on stderr" contains "${ERR}" \
    'syntax error'
}

#######################################
# Checks that the installer refuses a checkout whose lib is broken.
#######################################
check_install_broken() {
  new_case broken
  run_in_case -- install.sh
  check "install, lib broken: exit non-zero" test "${STATUS}" -ne 0
  check "install, lib broken: no link" equal \
    "$(readlink "${CASE}/home/.local/bin/launchd-run.sh" 2>/dev/null)" ''
}

main() {
  check_install missing
  check_install unreadable
  check_wrapper missing
  check_wrapper unreadable
  check_wrapper missing POSIXLY_CORRECT=1
  check_wrapper unreadable POSIXLY_CORRECT=1
  check_install_broken
  check_wrapper_broken
  check_wrapper_broken POSIXLY_CORRECT=1

  if [[ "${failures}" -gt 0 ]]; then
    printf '%d check(s) failed\n' "${failures}" >&2
    exit 1
  fi
  echo "all checks passed"
}

main "$@"
