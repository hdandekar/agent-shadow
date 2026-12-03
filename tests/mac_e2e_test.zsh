#!/usr/bin/env zsh
# mac_e2e_test.zsh — macOS wrapper for tests/e2e_test.zsh (kept for existing callers and mutants).
set -uo pipefail
[[ "$(uname -s)" == Darwin ]] || { print "This suite needs macOS with Apple 'container'. Use 'make e2e-linux' on Linux or 'make test' elsewhere."; exit 2; }
exec zsh "${${(%):-%x}:A:h}/e2e_test.zsh" "$@"
