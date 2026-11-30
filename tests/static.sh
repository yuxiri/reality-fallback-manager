#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
mapfile -d '' -t scripts < <(find . -type f -name '*.sh' -not -path './build/*' -not -path './.git/*' -print0)
for script in "${scripts[@]}"; do bash -n "$script"; done
shellcheck -x --check-sourced -P . rfm.sh install.sh uninstall.sh scripts/package.sh tests/*.sh
python3 -B -m unittest discover -s tests -p 'test_*.py' -v
