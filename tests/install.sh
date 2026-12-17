#!/bin/bash
#
# Tests for install.sh: the install, --check and the refusal of arguments.
#
#   bash tests/install.sh
#
# Hermetic: every case gets a copy of the installer, the wrapper and the
# version lib as its checkout, and its own HOME, all in one temporary
# directory. The real HOME and the real ~/.local/bin are never touched.
#
# "Writes nothing" is checked by back-dating everything in the case to 2020
# and comparing a listing (type, mode, size, date, link target) and checksums
# before and after, so a link replaced by an identical one is caught too.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/launchd-run-install.XXXXXX")" || exit 2
TMP_ROOT="$(cd -P "${TMP_ROOT}" && pwd)" || exit 2
readonly TMP_ROOT
trap 'command rm -rf "${TMP_ROOT}"' EXIT

failures=0
case_n=0

# Set by new_case.
CASE=''
SRC=''
LINK=''
# Set by run_install.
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
absent() { [[ ! -e "$1" && ! -L "$1" ]]; }

#######################################
# Makes a fresh checkout and an empty HOME. Both paths hold a space.
#######################################
new_case() {
  case_n=$((case_n + 1))
  CASE="${TMP_ROOT}/case ${case_n}"
  SRC="${CASE}/checkout"
  LINK="${CASE}/home/.local/bin/launchd-run.sh"
  mkdir -p "${SRC}/lib" "${CASE}/home" || exit 2
  cp "${REPO}/install.sh" "${REPO}/launchd-run.sh" "${SRC}/" || exit 2
  cp "${REPO}/lib/version.sh" "${SRC}/lib/" || exit 2
  chmod 755 "${SRC}/install.sh" "${SRC}/launchd-run.sh" || exit 2
}

#######################################
# Runs the case's installer with the case's HOME and nothing else inherited.
# Arguments:
#   Passed to install.sh.
#######################################
run_install() {
  OUT="$(env -i HOME="${CASE}/home" PATH=/usr/bin:/bin REPO_VERSION=vTEST \
    /bin/bash "${SRC}/install.sh" "$@" 2>"${TMP_ROOT}/stderr")"
  STATUS=$?
  ERR="$(cat "${TMP_ROOT}/stderr")"
}

#######################################
# Prints the state of everything in the case.
#######################################
snapshot() {
  find "${CASE}" -exec ls -ldn {} \; | sort
  find "${CASE}" -type f -exec cksum {} \; | sort
}

#######################################
# Runs the installer and checks its exit status and that it wrote nothing.
# Arguments:
#   Description, expected exit status, then the installer's arguments.
#######################################
run_readonly() {
  local desc="$1" want="$2" before
  shift 2
  find "${CASE}" -exec touch -h -t 202001010000 {} \;
  before="$(snapshot)"
  run_install "$@"
  check "${desc}: exit ${want}" equal "${STATUS}" "${want}"
  check "${desc}: writes nothing" equal "$(snapshot)" "${before}"
}

#######################################
# Runs --check on a case that differs from an install.
# Arguments:
#   Description, then text the explanation must hold.
#######################################
check_differs() {
  run_readonly "$1" 1 --check
  check "$1: says what differs" contains "${OUT}" "$2"
}

#######################################
# Runs the installer on a command line it must refuse.
# Arguments:
#   Description, then the installer's arguments.
#######################################
check_refused() {
  local desc="$1"
  shift
  run_readonly "${desc}" 2 "$@"
  check "${desc}: usage on stderr" contains "${ERR}" 'usage: '
  check "${desc}: nothing on stdout" equal "${OUT}" ''
}

test_install() {
  new_case
  run_install
  check "install: exit 0" equal "${STATUS}" 0
  check "install: links to the checkout" equal \
    "$(readlink "${LINK}")" "${SRC}/launchd-run.sh"
  check "install: prints the version" contains \
    "${OUT}" 'installed launchd-run vTEST'
  run_readonly "check after an install" 0 --check
  run_install
  check "second install: exit 0" equal "${STATUS}" 0
  run_readonly "check after a second install" 0 --check
}

test_not_installed() {
  new_case
  check_differs "check, never installed" "missing: ${LINK}"
  check "check, never installed: no ~/.local" absent "${CASE}/home/.local"

  new_case
  mkdir -p "${LINK%/*}"
  check_differs "check, empty bin directory" "missing: ${LINK}"
}

test_changed_link() {
  new_case
  run_install
  rm "${LINK}"
  check_differs "check, link removed" "missing: ${LINK}"
  run_install
  run_readonly "check, removed link reinstalled" 0 --check

  new_case
  run_install
  cp "${SRC}/launchd-run.sh" "${SRC}/other.sh"
  ln -sfn "${SRC}/other.sh" "${LINK}"
  check_differs "check, link to another file" "${SRC}/other.sh"
  run_install
  run_readonly "check, changed link reinstalled" 0 --check

  new_case
  run_install
  ln -sfn "${CASE}/gone/launchd-run.sh" "${LINK}"
  check_differs "check, dangling link" "${CASE}/gone/launchd-run.sh"

  new_case
  run_install
  ln -sfn "${SRC}/launchd-run.sh"$'\n' "${LINK}"
  check_differs "check, link with a trailing newline" "wrong link: ${LINK}"

  # It reaches the same file, but an install would rewrite the link.
  new_case
  run_install
  ln -sfn ../../../checkout/launchd-run.sh "${LINK}"
  check_differs "check, relative link" ../../../checkout/launchd-run.sh

  new_case
  run_install
  rm "${LINK}"
  cp "${SRC}/launchd-run.sh" "${LINK}"
  check_differs "check, a copy in place of the link" "not a symlink: ${LINK}"

  new_case
  mkdir -p "${LINK}"
  check_differs "check, a directory in place of the link" \
    "not a symlink: ${LINK}"
}

test_bad_source() {
  new_case
  run_install
  rm "${SRC}/launchd-run.sh"
  check_differs "check, wrapper gone from the checkout" \
    "${SRC}/launchd-run.sh"

  new_case
  run_install
  chmod 644 "${SRC}/launchd-run.sh"
  check_differs "check, wrapper not executable" "${SRC}/launchd-run.sh"

  new_case
  run_install
  rm "${SRC}/lib/version.sh"
  check_differs "check, version lib gone from the checkout" \
    "${SRC}/lib/version.sh"

  new_case
  rm "${SRC}/lib/version.sh"
  check_differs "check, two differences: the first" "missing: ${LINK}"
  check "check, two differences: the second" contains \
    "${OUT}" "${SRC}/lib/version.sh"
}

test_arguments() {
  new_case
  check_refused "unknown flag" --chekc
  check_refused "unknown word" check
  check_refused "--help" --help
  check_refused "empty argument" ''
  check_refused "argument after --check" --check now
  check_refused "--check twice" --check --check
  check_refused "argument before --check" --force --check
  check "refused arguments: nothing installed" absent "${CASE}/home/.local"

  # The refusal does not depend on the version lib.
  rm "${SRC}/lib/version.sh"
  check_refused "unknown flag without the version lib" --force

  # Nor does it touch an install that differs.
  new_case
  run_install
  ln -sfn "${CASE}/elsewhere" "${LINK}"
  check_refused "unknown flag over a changed link" --force
}

main() {
  # mac-setup checks for a comparison starting with $1 before probing.
  check "mac-setup can detect the check argument" \
    grep -Fq "[[ \"\$1\" == \"--check\" ]]" "${REPO}/install.sh"
  test_install
  test_not_installed
  test_changed_link
  test_bad_source
  test_arguments

  if [[ "${failures}" -gt 0 ]]; then
    printf '%d check(s) failed\n' "${failures}" >&2
    exit 1
  fi
  echo "all checks passed"
}

main "$@"
