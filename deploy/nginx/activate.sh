#!/usr/bin/env bash
# Second half of install.sh: runs ON the nginx host (install.sh sends it over
# SSH; it is not meant to be started by hand). Takes the files uploaded to a
# private staging directory and activates them as one unit: either everything
# is in place, tested and reloaded, or the previous files are back.
#
# Usage: activate.sh STAGE_DIR VHOST NGINX_CONF FAIL2BAN(0|1)
#
# STAGE_DIR holds nginx/... and fail2ban/... (same layout as deploy/nginx/etc/)
# plus SHA256SUMS. ROOT (default empty) prefixes every absolute path; the
# tests use it.
set -Eeuo pipefail
STAGE="$1"; VHOST="$2"; NGINX_CONF="$3"; FAIL2BAN="$4"
ROOT="${ROOT:-}"
ETC="$ROOT/etc"; LOGS="$ROOT/var/log/nginx"
COMMON="nginx/snippets/emby-api-common.conf"; CORS="nginx/snippets/emby-cors-proxy.conf"
KEYS="nginx/snippets/emby-api-keys.conf"
FILES=(nginx/conf.d/emby-api-cache.conf "$CORS" nginx/snippets/emby-api-proxy.conf "$COMMON")
F2B_FILES=(fail2ban/filter.d/emby-api-proxy.conf fail2ban/jail.d/emby-api-proxy.conf)

die() { echo "ERROR: $*" >&2; exit 1; }

# --- Checks: nothing on the host changes until all of them pass ------------
(cd "$STAGE" && sha256sum --quiet -c SHA256SUMS) || die "the upload is incomplete or damaged; nothing was changed"
[ -f "$VHOST" ] || die "vhost file $VHOST not found; nothing was changed"
# sites-enabled/ holds symlinks: back up and edit the file itself.
VHOST="$(readlink -f -- "$VHOST")"
if [ -f "$STAGE/$KEYS" ]; then FILES+=("$KEYS"); fi
[ -f "$STAGE/$KEYS" ] || [ -f "$ETC/$KEYS" ] || die "no keys file on the host and none given with --keys; nothing was changed"
[ -f "$ETC/nginx/snippets/emby-resolver.conf" ] || die "snippets/emby-resolver.conf is missing: copy emby-resolver.conf.example and set your DNS servers; nothing was changed"
for f in "$COMMON" "$CORS"; do
    # shellcheck disable=SC2016 # literal nginx variable
    grep -qF 'if ($uri ~ "[\x00-\x1F\x7F]")' "$STAGE/$f" || die "$f lacks the control-character check; nothing was changed"
done

# shellcheck disable=SC2016 # literal nginx variable
grep -qF 'if ($uri ~ "[?#]")' "$STAGE/$COMMON" || die "$COMMON lacks the encoded ? and # check; nothing was changed"

# --- Backup, and revert unless the end is reached ---------------------------
BACKUP="$ETC/nginx/emby-backup-$(date +%Y%m%d-%H%M%S)-$$"
(umask 077; mkdir "$BACKUP")
cp -a "$VHOST" "$BACKUP/vhost"
for f in "${FILES[@]}" "${F2B_FILES[@]}"; do
    if [ -f "$ETC/$f" ]; then mkdir -p "$BACKUP/$(dirname "$f")"; cp -a "$ETC/$f" "$BACKUP/$f"; fi
done
restore() { # restore FILES...: previous version back, or remove what was new
    local f
    for f in "$@"; do
        rm -f "${ETC:?}/${f:?}.new"
        if [ -f "$BACKUP/$f" ]; then cp -a "$BACKUP/$f" "$ETC/$f"; else rm -f "${ETC:?}/${f:?}"; fi
    done
}
PHASE="nginx"
on_exit() {
    local rc=$?
    trap - EXIT
    set +e
    case "$PHASE" in
        nginx)
            echo "FAILED: reverting the nginx files" >&2
            cp -a "$BACKUP/vhost" "$VHOST"; rm -f "${VHOST:?}.tmp"
            restore "${FILES[@]}"
            if nginx -t -c "$NGINX_CONF" >/dev/null 2>&1; then
                systemctl reload nginx; echo "nginx: previous files active again" >&2
            else
                echo "nginx: previous files restored, but 'nginx -t' still fails: the configuration was already broken" >&2
            fi
            [ "$rc" -ne 0 ] || rc=1 ;;
        fail2ban)
            echo "FAILED: reverting the fail2ban files (the nginx files stay active)" >&2
            restore "${F2B_FILES[@]}"
            fail2ban-client reload >/dev/null 2>&1
            [ "$rc" -ne 0 ] || rc=1 ;;
    esac
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 1' HUP INT TERM

place() { # place FILE MODE
    mkdir -p "$(dirname "$ETC/$1")"
    if [ -f "$ETC/$1" ] && cmp -s "$STAGE/$1" "$ETC/$1"; then echo "  unchanged  $1"; else echo "  installed  $1"; fi
    cp "$STAGE/$1" "$ETC/$1.new"; chmod "$2" "$ETC/$1.new"; mv -f "$ETC/$1.new" "$ETC/$1"
}

# --- nginx -------------------------------------------------------------------
CACHE="$ROOT/var/cache/nginx/emby_api"
mkdir -p "$CACHE"
chown nginx:nginx "$CACHE" 2>/dev/null || chown www-data:www-data "$CACHE" 2>/dev/null || true
for f in "${FILES[@]}"; do
    if [ "$f" = "$KEYS" ]; then place "$f" 600; else place "$f" 644; fi
done
chmod 600 "$ETC/$KEYS"

# Vhost edits write through the existing file, so owner and mode stay.
edit_vhost() { cat > "$VHOST.tmp"; cat "$VHOST.tmp" > "$VHOST"; rm -f "${VHOST:?}.tmp"; }
included() { grep -qE "^[[:space:]]*include[[:space:]]+[^#;]*snippets/$1\.conf;" "$VHOST"; }
for inc in emby-cors-proxy emby-api-proxy; do
    if included "$inc"; then
        continue
    elif grep -qE "#.*snippets/$inc\.conf;" "$VHOST"; then
        echo "  disabled   include snippets/$inc.conf is commented out in $VHOST: left that way"
    else
        # Before the first location of the server{} that listens on 443: a
        # port 80 server{} usually only redirects.
        awk -v inc="$inc" '
            /^[[:space:]]*server[[:space:]]*(\{|$)/ { tls = 0 }
            /^[[:space:]]*listen[[:space:]][^;#]*443/ { tls = 1 }
            /^[[:space:]]*location[[:space:]]/ && tls && !done { print "    include snippets/" inc ".conf;"; done = 1 }
            { print }' "$VHOST" | edit_vhost
        included "$inc" || die "no server{} with 'listen 443' and a location in $VHOST: add 'include snippets/$inc.conf;' by hand"
        echo "  added      include snippets/$inc.conf to $VHOST"
    fi
done
# Server-level add_header that reflects the Emby session token into the
# /api-proxy/ cookie (empty value = header not sent). Server level on
# purpose: the locations that proxy /emby/ inherit it, the ones with their
# own add_header (assets, images, proxies) do not need it.
if included emby-api-proxy && ! grep -q 'add_header Set-Cookie \$emby_session_cookie;' "$VHOST"; then
    awk '/include[[:space:]]+[^#;]*snippets\/emby-api-proxy\.conf;/ && !done {
            print
            print "    # Emby session token -> cookie for /api-proxy/ (conf.d/emby-api-cache.conf); empty = not sent."
            print "    add_header Set-Cookie $emby_session_cookie;"
            done = 1; next }
        { print }' "$VHOST" | edit_vhost
    echo "  added      add_header Set-Cookie \$emby_session_cookie to $VHOST"
fi
# A location pasted into the vhost is a copy this script does not update.
if grep -nE '^[[:space:]]*location[^#]*/(cors|api)-proxy/' "$VHOST"; then
    echo "WARNING: $VHOST has its own copy of a proxy location (lines above)." >&2
    echo "         It does not get these fixes: replace it with the include." >&2
fi

if ! T="$(nginx -t -c "$NGINX_CONF" 2>&1)"; then printf '%s\n' "$T" | tail -5 >&2; die "nginx -t failed"; fi
systemctl reload nginx
systemctl is-active --quiet nginx || die "nginx is not active after the reload"
PHASE="done"
echo "nginx: files active, config test OK, reloaded (backup: $BACKUP)"

# --- fail2ban ----------------------------------------------------------------
[ "$FAIL2BAN" = "1" ] || exit 0
command -v fail2ban-client >/dev/null 2>&1 || { echo "fail2ban not installed: jail skipped"; exit 0; }
PHASE="fail2ban"
for f in "${F2B_FILES[@]}"; do place "$f" 644; done
for l in emby_api_access.log emby_cors_access.log; do [ -e "$LOGS/$l" ] || touch "$LOGS/$l"; done
fail2ban-client -t >/dev/null || die "fail2ban rejects the configuration"
fail2ban-client reload >/dev/null
# A jail that runs without reading the logs looks healthy: check it.
WATCHED=""
for _ in 1 2 3 4 5; do
    WATCHED="$(fail2ban-client get emby-api-proxy logpath 2>/dev/null || true)"
    case "$WATCHED" in *emby_api_access.log*emby_cors_access.log*|*emby_cors_access.log*emby_api_access.log*) break ;; esac
    sleep 1
done
for l in emby_api_access.log emby_cors_access.log; do
    case "$WATCHED" in *"$l"*) ;; *) die "the emby-api-proxy jail does not read $l" ;; esac
done
PHASE="done"
echo "fail2ban: jail emby-api-proxy active and reading the proxy logs"
