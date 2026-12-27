#!/usr/bin/env bash
# Runs the real deploy/nginx/activate.sh against a fake host tree (ROOT),
# with nginx/systemctl/fail2ban-client replaced by stubs, and checks that an
# update is applied whole or not at all.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/test_helpers.sh
source "$HERE/../lib/test_helpers.sh"
SRC="$HERE/../../deploy/nginx"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT

mkdir "$WORK/bin"
cat > "$WORK/bin/nginx" <<'STUB'
#!/usr/bin/env bash
n="$(cat "$STUB_DIR/nginx_calls" 2>/dev/null || echo 0)"; echo $((n + 1)) > "$STUB_DIR/nginx_calls"
if [ "${STUB_NGINX_FAIL_FIRST:-0}" = "1" ] && [ "$n" = "0" ]; then echo "nginx: test failed" >&2; exit 1; fi
STUB
cat > "$WORK/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/systemctl_calls"
if [ "$1" = "reload" ] && [ "${STUB_RELOAD_FAIL:-0}" = "1" ] && [ "$(grep -c reload "$STUB_DIR/systemctl_calls")" = "1" ]; then exit 1; fi
STUB
cat > "$WORK/bin/fail2ban-client" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "get" ]; then [ "${STUB_JAIL_BLIND:-0}" = "1" ] && echo "No file is currently monitored" || printf '%s\n' /var/log/nginx/emby_api_access.log; [ -n "${STUB_JAIL_BLIND:-}${STUB_JAIL_PARTIAL:-}" ] || echo /var/log/nginx/emby_cors_access.log; fi
STUB
printf '#!/usr/bin/env bash\n' > "$WORK/bin/chown"
printf '#!/usr/bin/env bash\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/"*

# new_host NAME: a host with an old version installed, and a staged update.
new_host() {
    ROOT="$WORK/$1"; STAGE="$WORK/$1-stage"; STUB_DIR="$WORK/$1-stub"; VHOST="$ROOT/etc/nginx/conf.d/emby.conf"
    mkdir -p "$ROOT/etc/nginx/conf.d" "$ROOT/etc/nginx/snippets" "$ROOT/var/log/nginx" "$STUB_DIR" "$STAGE" \
             "$ROOT/etc/fail2ban/filter.d" "$ROOT/etc/fail2ban/jail.d"
    local f
    for f in nginx/conf.d/emby-api-cache.conf nginx/snippets/emby-cors-proxy.conf nginx/snippets/emby-api-common.conf \
             fail2ban/filter.d/emby-api-proxy.conf fail2ban/jail.d/emby-api-proxy.conf; do echo "old $f" > "$ROOT/etc/$f"; done
    echo keys > "$ROOT/etc/nginx/snippets/emby-api-keys.conf"
    echo resolver > "$ROOT/etc/nginx/snippets/emby-resolver.conf"
    printf '%s\n' 'server {' '    listen 80;' '    location /old { return 301 /; }' '}' \
                  'server {' '    listen 443 ssl;' '    location / { return 204; }' '}' > "$VHOST"
    for f in nginx/conf.d/emby-api-cache.conf nginx/snippets/emby-cors-proxy.conf nginx/snippets/emby-api-proxy.conf \
             nginx/snippets/emby-api-common.conf fail2ban/filter.d/emby-api-proxy.conf fail2ban/jail.d/emby-api-proxy.conf; do
        mkdir -p "$STAGE/$(dirname "$f")"; cp "$SRC/etc/$f" "$STAGE/$f"
    done
    sums; BEFORE="$(tree)"
}
sums() { (cd "$STAGE" && rm -f SHA256SUMS && find . -type f -exec sha256sum {} + > "$WORK/sums" && mv "$WORK/sums" SHA256SUMS); }
tree() { (cd "$ROOT/etc" && find . -type f ! -path '*/emby-backup-*' -exec sha256sum {} + | sort -k2); }
# activate [VAR=value...]: exit code in RC, output in OUT.
activate() {
    RC=0
    OUT="$(env PATH="$WORK/bin:$PATH" ROOT="$ROOT" STUB_DIR="$STUB_DIR" "$@" \
        bash "$SRC/activate.sh" "$STAGE" "$VHOST" /etc/nginx/nginx.conf "$F2B" 2>&1)" || RC=$?
}
F2B=1

suite "update: everything installed, includes in the 443 server"
new_host ok; activate
assert_eq "$RC" "0" "exit 0"
for f in nginx/snippets/emby-cors-proxy.conf nginx/snippets/emby-api-common.conf nginx/snippets/emby-api-proxy.conf fail2ban/jail.d/emby-api-proxy.conf; do
    assert_eq "$(sha256sum < "$ROOT/etc/$f")" "$(sha256sum < "$SRC/etc/$f")" "$f is the new one"
done
assert_eq "$(awk '/listen 443/{t=1} /include snippets/{print t+0}' "$VHOST" | tr -d '\n')" "11" "both includes are after 'listen 443'"
assert_eq "$(find "$ROOT/etc" -name '*.new' -o -name '*.tmp' | wc -l | tr -d ' ')" "0" "no leftovers"
FIRST="$(tree)"; activate
assert_eq "$(tree)" "$FIRST" "a second run changes nothing"

suite "an include the owner commented out stays commented"
new_host off; echo '    #include snippets/emby-cors-proxy.conf;' >> "$VHOST"; activate
assert_eq "$RC" "0" "exit 0"
assert_eq "$(grep -cE '^[[:space:]]*include snippets/emby-cors-proxy' "$VHOST" || true)" "0" "the CORS proxy is not enabled again"
assert_eq "$(grep -cE '^[[:space:]]*include snippets/emby-api-proxy' "$VHOST" || true)" "1" "the API proxy is added"

suite "failures leave the previous files"
new_host badconf; activate STUB_NGINX_FAIL_FIRST=1
assert_eq "$RC" "1" "nginx -t fails: exit code"
assert_contains "$OUT" "ERROR: nginx -t failed" "nginx -t fails: reason"
assert_contains "$OUT" "previous files active again" "nginx -t fails: reverted"
assert_eq "$(tree)" "$BEFORE" "nginx -t fails: files as before"
new_host badreload; activate STUB_RELOAD_FAIL=1
assert_ne "$RC" "0" "reload fails: exit code"
assert_contains "$OUT" "previous files active again" "reload fails: reverted"
assert_eq "$(tree)" "$BEFORE" "reload fails: files as before"
new_host damaged; echo x >> "$STAGE/nginx/snippets/emby-api-common.conf"; activate
assert_contains "$OUT" "incomplete or damaged" "damaged upload: reason"
assert_eq "$(tree)" "$BEFORE" "damaged upload: files as before"
new_host missing; rm -f "${STAGE:?}/nginx/snippets/emby-cors-proxy.conf"; activate
assert_contains "$OUT" "incomplete or damaged" "incomplete upload: reason"
assert_eq "$(tree)" "$BEFORE" "incomplete upload: files as before"
new_host noguard; echo "# old" > "$STAGE/nginx/snippets/emby-cors-proxy.conf"; sums; activate
assert_contains "$OUT" "lacks the control-character check" "snippet without the path check: refused"
assert_eq "$(tree)" "$BEFORE" "snippet without the path check: files as before"

suite "fail2ban: a jail that reads no file is an error"
new_host blind; activate STUB_JAIL_BLIND=1
assert_contains "$OUT" "does not read emby_api_access.log" "reason"
assert_eq "$(cat "$ROOT/etc/fail2ban/jail.d/emby-api-proxy.conf")" "old fail2ban/jail.d/emby-api-proxy.conf" "previous jail restored"
assert_eq "$(sha256sum < "$ROOT/etc/nginx/snippets/emby-api-common.conf")" "$(sha256sum < "$SRC/etc/nginx/snippets/emby-api-common.conf")" "the nginx update stays"

new_host partial; activate STUB_JAIL_PARTIAL=1
assert_contains "$OUT" "does not read emby_cors_access.log" "a jail that reads only one log is an error too"

suite "a vhost that is a symlink (sites-enabled)"
new_host link; REAL="$ROOT/etc/nginx/emby-real.conf"; mv "$VHOST" "$REAL"
if ln -s "$REAL" "$VHOST" 2>/dev/null && [ -L "$VHOST" ]; then
    CONTENT="$(cat "$REAL")"; activate STUB_NGINX_FAIL_FIRST=1
    assert_contains "$OUT" "ERROR: nginx -t failed" "failure forced"
    assert_eq "$(cat "$REAL")" "$CONTENT" "the real file is restored"
    assert_eq "$([ -L "$VHOST" ] && echo link)" "link" "the link is still a link"
    activate
    assert_eq "$RC" "0" "update: exit 0"
    assert_eq "$(grep -c 'include snippets' "$REAL")" "2" "update: the real file gets the includes"
    assert_eq "$([ -L "$VHOST" ] && echo link)" "link" "update: the link is still a link"
else
    echo "  [skip] this system does not create symlinks"
fi

suite "a location pasted into the vhost is reported"
new_host inline; echo 'location ~ ^/cors-proxy/ { }' >> "$VHOST"; activate
assert_contains "$OUT" "has its own copy of a proxy location" "warning shown"

print_summary
exit $?
