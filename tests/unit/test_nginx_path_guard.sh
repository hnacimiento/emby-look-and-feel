#!/usr/bin/env bash
# Checks that both nginx proxy snippets start with the control-character
# check on $uri. Static: nginx is not needed.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/test_helpers.sh
source "$HERE/../lib/test_helpers.sh"

SNIPPETS="$HERE/../../deploy/nginx/etc/nginx/snippets"
# shellcheck disable=SC2016 # literal nginx variable
GUARD='if ($uri ~ "[\x00-\x1F\x7F]") { return 400; }'

# directives FILE: drops comments and blank lines, joins the rest.
directives() {
    sed -E 's/\r$//; /^[[:space:]]*(#|$)/d; s/^[[:space:]]+//' "$1" | tr '\n' ' '
}

suite "nginx snippets: the path check is the first directive"
API="$(directives "$SNIPPETS/emby-api-common.conf")"
assert_eq "${API:0:${#GUARD}}" "$GUARD" "emby-api-common.conf starts with it"
# shellcheck disable=SC2016 # literal nginx variable
QUERY_GUARD=' if ($uri ~ "[?#]") { return 400; }'
assert_eq "${API:${#GUARD}:${#QUERY_GUARD}}" "$QUERY_GUARD" "and then refuses an encoded ? or #"

CORS="$(directives "$SNIPPETS/emby-cors-proxy.conf")"
assert_contains "$CORS" 'location ~ ^/cors-proxy/' "emby-cors-proxy.conf has its location"
CORS_BODY="${CORS#*\$ \{ }"
assert_eq "${CORS_BODY:0:${#GUARD}}" "$GUARD" "the cors-proxy location starts with it"

suite "credentials and jail settings that are easy to lose in an edit"
assert_eq "$(grep -cE '^[[:space:]]*error_log [^;]* emerg;' "$SNIPPETS/emby-api-common.conf")" "1" "the API proxy keeps upstream URLs (with the key) out of the error log"
JAIL="$HERE/../../deploy/nginx/etc/fail2ban/jail.d/emby-api-proxy.conf"
assert_eq "$(grep -cE '^backend[[:space:]]*=[[:space:]]*auto$' "$JAIL")" "1" "the jail sets a backend that reads files"

print_summary
exit $?
