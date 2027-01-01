#!/bin/bash
#
# The whole CI for launchd-run, run locally and as the workflow's one step
# (`bash tests/ci.sh` in .github/workflows/ci.yml). Edit this file, not the
# workflow. First drafted from ci.yml by dev-toolchain's ci/gen_ci_sh.py.
#
# The wrapper's suites run once, under /bin/bash 3.2: the shell the wrapper
# always runs under (its #!/bin/bash shebang), whatever bash is on PATH.
# The workflow checker is not the wrapper and is run under both, since its
# tests check that bash 5 reads a quoted '' as bash 3.2 does.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# job: test (ci.yml)
# runs-on: macos-latest

# step: actions/checkout@v7
# uses: actions/checkout@v7 (nothing needed: the repo is already checked out)

# step: Install shellcheck and shfmt
command -v shellcheck || brew install shellcheck
command -v shfmt || brew install shfmt

# step: Format (shfmt, Google shell guide flags)
# Every tracked .sh, so a new file cannot be forgotten here: stage it first.
git ls-files '*.sh' | xargs shfmt -d -i 2 -ci -bn

# step: Shellcheck
git ls-files '*.sh' | xargs shellcheck

# step: Workflow checker (bash on PATH)
bash tests/ci_runner.sh
bash tests/ci_runner_test.sh
bash tests/ci_runner_select.sh
bash tests/ci_runner_c2.sh
bash tests/ci_runner_strict.sh

# step: Tests (/bin/bash 3.2, as launchd runs it)
/bin/bash tests/version.sh
/bin/bash tests/install.sh
/bin/bash tests/lr_entry_version.sh
/bin/bash tests/run.sh
/bin/bash tests/lr_stop_select_signals.sh
/bin/bash tests/lr_env_s3_boundary.sh
/bin/bash tests/lr_env_select_env.sh
/bin/bash tests/lr_count_select_edges.sh
/bin/bash tests/lr_docs_verify_rotation.sh
/bin/bash tests/lr_docs_select_boundary.sh
/bin/bash tests/lr_56_fix.sh
/bin/bash tests/lr_m2_select.sh
/bin/bash tests/lr_52_58.sh
/bin/bash tests/lr_restack_env.sh
/bin/bash tests/ci_runner.sh
/bin/bash tests/ci_runner_test.sh
/bin/bash tests/ci_runner_select.sh
/bin/bash tests/ci_runner_c2.sh
/bin/bash tests/ci_runner_strict.sh
/bin/bash tests/lr_l3_sweep.sh
/bin/bash tests/lr_l3_52.sh
/bin/bash tests/lr_own_banner.sh
