# shellcheck shell=bash
# Names the checkout a program runs from. Copy it into a repo and source it.
#
# The house deploys by `git pull` (installed scripts are symlinks into the
# checkout), so the only honest version is what git says about the working
# tree at run time. Every entry point logs it as its first line, so a log
# can always be matched to the code that wrote it, including an unmerged
# branch left checked out or local edits (`-dirty`).
#
# Releases are annotated tags vX.Y.Z (README, "Releasing"), so the output
# is `v1.2.0-0-gabc1234` on a release, `v1.2.0-3-gdef5678` three commits
# past it, `abc1234` before the first tag, with `-dirty` appended when the
# tree has local changes to tracked files, or `unknown` when git cannot
# answer (including when `git status` fails, so a tree that cannot be
# checked never reads as clean). git runs without the caller's GIT_* variables and never writes
# the index (#124).
#
# git is called by absolute path: launchd and cron give jobs a minimal
# PATH. /usr/bin/git on this Mac resolves through a full Xcode, so there is
# no command-line-tools install dialog for a background job to hang on.
#
# Copying it: this file lives one directory below the repo root (lib/,
# templates/, tests/). Edit the `/..` on the second REPO_ROOT line below when
# the copy lives at the root or deeper (drift.py skips lines that start
# `REPO_ROOT=`, so that edit is not drift; keep each on one line). Source it
# before any `cd`, with the script's own path resolved through symlinks, and
# log the line first. The `else` defines repo_version when the library is
# missing or unreadable, so the line logs `unknown` rather than failing
# with "command not found" (#125). Test the file before sourcing it: macOS's
# bash 3.2 exits on a `.` of a missing file even after `||`. `readlink -f`
# needs macOS 12.3 or later.
#
#   lib="$(dirname "$(/usr/bin/readlink -f "${BASH_SOURCE[0]}")")/../lib"
#   if [[ -r "${lib}/version.sh" ]]; then . "${lib}/version.sh"
#   else repo_version() { printf '%s\n' "${REPO_VERSION:-unknown}"; }; fi
#   ...
#   log "<repo> $(repo_version)"    # the first line of every run
#
# REPO_VERSION, when set in the environment, is printed as is; tests pin it
# so their transcripts stay stable.

# REPO_ROOT is found without `readlink -f`, which BSD readlink has only from
# macOS 12.3: the file's own path is followed link by link with plain
# `readlink`. Each step first makes the directory physical (`cd -P`), because
# a relative link target is read from the link's real directory, not the
# directory the caller named. A chain stops after 40 links, so a loop cannot
# hang it. A chain longer than that, or a path that cannot be resolved, leaves
# REPO_ROOT empty, which repo_version reports as "unknown" rather than
# describing the caller's directory. The work runs in a subshell, so no names
# and no cwd leak. (No `case` in there: bash 3.2 misparses its `)` inside
# `$(...)`.) The first assignment finds this file's own folder, which is
# absolute, so the second needs no `--`; it goes up from there to the root.
REPO_ROOT="$(
  unset CDPATH
  p="${BASH_SOURCE[0]:-}"
  [[ -n "${p}" ]] || exit 1
  n=0
  while d="$(cd -P -- "$(dirname -- "${p}")" >/dev/null 2>&1 && pwd -P)"; do
    p="${d}/$(basename -- "${p}")"
    [[ -L "${p}" && "${n}" -lt 40 ]] || break
    t="$(/usr/bin/readlink "${p}")" || break
    if [[ "${t}" == /* ]]; then p="${t}"; else p="${d}/${t}"; fi
    n=$((n + 1))
  done
  [[ ! -L "${p}" ]] || exit 1
  cd -P -- "$(dirname -- "${p}")" >/dev/null 2>&1 && pwd -P
)" || REPO_ROOT=""
REPO_ROOT="${REPO_ROOT:+$(cd -P "${REPO_ROOT}/.." 2>/dev/null && pwd -P)}" || :
readonly REPO_ROOT

#######################################
# Prints the version of the checkout this file lives in.
# Globals:
#   REPO_ROOT
#   REPO_VERSION - when set, printed as is.
# Outputs:
#   One line: the git describe string, or "unknown".
# Returns:
#   0 always.
#######################################
repo_version() {
  local v
  if [[ -n "${REPO_VERSION:-}" ]]; then
    printf '%s\n' "${REPO_VERSION}"
    return 0
  fi
  v=""
  # In a subshell with none of the caller's GIT_* variables (a GIT_DIR
  # there names another repository, a GIT_WORK_TREE another tree) and no
  # optional locks. -dirty comes from status, not `describe --dirty`,
  # which rewrites the index on every run (#124). A failing status (a
  # corrupt index, say) gives "unknown": its empty output would read as a
  # clean tree.
  if [[ -n "${REPO_ROOT}" ]]; then
    v="$(
      unset "${!GIT_@}"
      git=(/usr/bin/git --no-optional-locks -C "${REPO_ROOT}")
      d="$("${git[@]}" describe --tags --long --always 2>/dev/null)" \
        || exit 1
      s="$("${git[@]}" status --porcelain --untracked-files=no 2>/dev/null)" \
        || exit 1
      printf '%s%s' "${d}" "${s:+-dirty}"
    )" || v=""
  fi
  [[ -n "${v}" ]] || v="unknown"
  printf '%s\n' "${v}"
  return 0
}
