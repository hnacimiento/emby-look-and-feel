#!/usr/bin/env bash
# The pre-commit hook must refuse the commit when it cannot scan.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/test_helpers.sh
source "$HERE/../lib/test_helpers.sh"
HOOK="$HERE/../../.githooks/pre-commit"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# stub NAME CODE: a fake gitleaks that exits with CODE.
stub() {
    printf '#!/bin/sh\nexit %s\n' "$2" > "$WORK/$1"
    chmod +x "$WORK/$1"
}
stub clean 0
stub leak 1

suite "pre-commit: fails closed"
assert_exit_code 1 "gitleaks missing: commit refused" env GITLEAKS="$WORK/absent" sh "$HOOK"
assert_exit_code 1 "gitleaks reports a finding: commit refused" env GITLEAKS="$WORK/leak" sh "$HOOK"
assert_exit_code 0 "clean scan: commit allowed" env GITLEAKS="$WORK/clean" sh "$HOOK"

print_summary
