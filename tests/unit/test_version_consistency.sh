#!/usr/bin/env bash
# The release version lives in three places; they must agree. 1.3.4 was
# nearly published with an empty VERSION file.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/test_helpers.sh
source "$HERE/../lib/test_helpers.sh"
ROOT="$HERE/../.."

suite "VERSION, SCRIPT_VERSION and CHANGELOG agree"
SCRIPT_VERSION="$(sed -n 's/^SCRIPT_VERSION="\([^"]*\)".*/\1/p' "$ROOT/install-emby-custom.sh")"
FILE_VERSION="$(tr -d '\r\n' < "$ROOT/VERSION")"
assert_ne "$SCRIPT_VERSION" "" "the installer declares SCRIPT_VERSION"
assert_eq "$FILE_VERSION" "$SCRIPT_VERSION" "VERSION matches SCRIPT_VERSION"
ENTRIES="$(grep -cF "### [$SCRIPT_VERSION]" "$ROOT/CHANGELOG.md" || true)"
assert_eq "$ENTRIES" "2" "CHANGELOG has that version in both languages"

print_summary
