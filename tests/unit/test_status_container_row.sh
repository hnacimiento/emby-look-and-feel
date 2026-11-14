#!/usr/bin/env bash
# Tests for the --status "container id" row (status_container_id_row): a
# recreated container is reported, but it only counts as drift through the
# file rows, so a successful reapply on a new instance reads as healthy.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/test_helpers.sh
source "$HERE/../lib/test_helpers.sh"
# shellcheck source=../lib/extract_functions.sh
source "$HERE/../lib/extract_functions.sh"
source_functions status_container_id_row

suite "status_container_id_row: the three cases"
assert_contains "$(status_container_id_row 1 0)" "OK (same instance as at install time)" "same instance -> OK"
assert_contains "$(status_container_id_row 1 1)" "OK (same instance as at install time)" "same instance with file drift -> still OK (the file rows carry the drift)"
assert_contains "$(status_container_id_row 0 1)" "CHANGED (container recreated since that install" "recreated and files lost -> CHANGED"
assert_contains "$(status_container_id_row 0 0)" "RECREATED (new instance; the customizations are present on it)" "recreated but restored (reapply/watchdog) -> RECREATED, not a failure"

suite "status_container_id_row: never changes the caller's drift flag"
STATUS_DRIFT=0
status_container_id_row 0 0 >/dev/null
assert_eq "$STATUS_DRIFT" "0" "a recreated container alone does not set STATUS_DRIFT"

suite "the --status block calls the row helper and no longer sets drift for the id"
BLOCK="$(awk '/^if \[ "\$STATUS_ONLY" = "1" \]; then/,/^fi$/' "$INSTALLER_SCRIPT")"
assert_contains "$BLOCK" 'status_container_id_row 0 "$STATUS_DRIFT"' "recreated case goes through the helper"
assert_not_contains "$BLOCK" '"container id"; STATUS_DRIFT=1' "the old drift-setting line is gone"

print_summary
exit $?
