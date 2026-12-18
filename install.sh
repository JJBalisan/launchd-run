#!/bin/bash
#
# Symlinks launchd-run.sh into ~/.local/bin. Wrapping a job is a separate step:
# put the wrapper in front of the job's existing ProgramArguments, e.g.
#   [launchd-run.sh, <label>, --after, 2, --, /bin/bash, /path/to/job.sh]
# then bootout + bootstrap that agent.
#
# The link points into this checkout, so after this a `git pull` here is the
# deployment; the version printed is what the next run will log.
#
#   install.sh          install, or repair the link
#   install.sh --check  write nothing; exit 0 when installed and an install
#                       would change nothing, else say what differs and exit 1
#
# Any other argument is refused with exit 2 before anything is written.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO
readonly WRAPPER="${REPO}/launchd-run.sh"
readonly VERSION_LIB="${REPO}/lib/version.sh"

#######################################
# Compares the install with this checkout and writes nothing.
# Globals:
#   HOME, WRAPPER, VERSION_LIB
# Outputs:
#   One line per difference, or one line saying it is installed.
# Returns:
#   0 when an install would change nothing and the files it needs are here,
#   1 otherwise.
#######################################
check_install() {
  local link="${HOME}/.local/bin/launchd-run.sh"
  local target differs=0
  if [[ -L "${link}" ]]; then
    # The text of the link, since that is what an install would rewrite.
    # Keep any trailing newlines in the link through command substitution.
    target="$(readlink -n "${link}" && printf .)"
    target="${target%.}"
    if [[ "${target}" != "${WRAPPER}" ]]; then
      echo "wrong link: ${link} -> ${target}, expected ${WRAPPER}"
      differs=1
    fi
  elif [[ -e "${link}" ]]; then
    echo "not a symlink: ${link}, expected a link to ${WRAPPER}"
    differs=1
  else
    echo "missing: ${link}, expected a link to ${WRAPPER}"
    differs=1
  fi
  if [[ ! -f "${WRAPPER}" ]]; then
    echo "missing from the checkout: ${WRAPPER}"
    differs=1
  elif [[ ! -r "${WRAPPER}" || ! -x "${WRAPPER}" ]]; then
    echo "not readable and executable: ${WRAPPER}"
    differs=1
  fi
  if [[ ! -f "${VERSION_LIB}" || ! -r "${VERSION_LIB}" ]]; then
    echo "missing from the checkout or not readable: ${VERSION_LIB}"
    differs=1
  fi
  if [[ "${differs}" -eq 0 ]]; then
    echo "already installed: ${link} -> ${WRAPPER}"
  fi
  return "${differs}"
}

#######################################
# Links the wrapper into ~/.local/bin and prints the version.
# Globals:
#   HOME, WRAPPER, VERSION_LIB
#######################################
install_wrapper() {
  local bin_dir="${HOME}/.local/bin"
  # Tested first: under set -e, bash 3.2 exits on a `.` it cannot read, even
  # after `||`, so the fallback would never run.
  if [[ -r "${VERSION_LIB}" ]]; then
    # shellcheck source=lib/version.sh
    . "${VERSION_LIB}"
  else
    repo_version() { printf '%s\n' "${REPO_VERSION:-unknown}"; }
  fi
  mkdir -p "${bin_dir}"
  ln -sfn "${WRAPPER}" "${bin_dir}/launchd-run.sh"
  ls -la "${bin_dir}/launchd-run.sh"
  echo "installed launchd-run $(repo_version)"
}

usage() {
  echo "usage: install.sh [--check]" >&2
}

main() {
  if [[ "$#" -eq 0 ]]; then
    install_wrapper
  # Keep the comparison separate so mac-setup recognises --check.
  elif [[ "$#" -eq 1 ]] && [[ "$1" == "--check" ]]; then
    check_install
  else
    usage
    exit 2
  fi
}

main "$@"
