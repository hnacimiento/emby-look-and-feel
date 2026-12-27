#!/usr/bin/env bash
# Installs (or updates) the Emby addons proxy files on the nginx host, the
# safe way: upload to a private staging directory, verify the checksums, back
# up what is there, swap, `nginx -t` with the real config path, reload, and
# put the previous files back if any step fails (activate.sh, sent over SSH).
# Uses deploy/nginx-ssh.sh (NGINX_HOST_REMOTE_* in deploy/truenas.env).
#
# Usage:
#   ./deploy/nginx/install.sh --vhost /etc/nginx/conf.d/emby.conf [--keys FILE] [--fail2ban] [--nginx-conf /etc/nginx/nginx.conf]
#
#   --vhost PATH      the Emby server{} file to add the two include lines to
#                     (only if they are not there yet; inserted before the
#                     first 'location' of the server{} that listens on 443)
#   --keys FILE       a keys file produced by render-keys.sh; uploaded to
#                     snippets/emby-api-keys.conf (chmod 600)
#   --fail2ban        also install the [emby-api-proxy] jail + filter and
#                     reload fail2ban (skipped if fail2ban is not installed)
#   --nginx-conf PATH path passed to 'nginx -t -c' (default /etc/nginx/nginx.conf)
#
# Files (from deploy/nginx/etc/, mirrored 1:1):
#   nginx/conf.d/emby-api-cache.conf, nginx/snippets/emby-cors-proxy.conf,
#   nginx/snippets/emby-api-proxy.conf, nginx/snippets/emby-api-common.conf
# They are replaced: local edits to them on the host only survive in the
# backup directory (/etc/nginx/emby-backup-<timestamp>-<pid>/, printed at the
# end). It may contain the keys file, so it is only readable by root.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SSH="$HERE/../nginx-ssh.sh"

VHOST=""; KEYS=""; FAIL2BAN=0; NGINX_CONF="/etc/nginx/nginx.conf"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --vhost) VHOST="$2"; shift 2 ;;
        --keys) KEYS="$2"; shift 2 ;;
        --fail2ban) FAIL2BAN=1; shift ;;
        --nginx-conf) NGINX_CONF="$2"; shift 2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
[ -n "$VHOST" ] || { echo "usage: $0 --vhost /etc/nginx/conf.d/emby.conf [--keys FILE] [--fail2ban] [--nginx-conf FILE]" >&2; exit 2; }
for p in "$VHOST" "$NGINX_CONF"; do
    case "$p" in *[!A-Za-z0-9._/-]*) echo "unsupported character in path: $p" >&2; exit 2 ;; esac
done

umask 077
LOCAL="$(mktemp -d)"; STAGE=""
cleanup() {
    rm -rf "${LOCAL:?}"
    [ -z "$STAGE" ] || "$SSH" -- "rm -rf '${STAGE:?}'" </dev/null 2>/dev/null || true
}
trap cleanup EXIT

FILES=(nginx/conf.d/emby-api-cache.conf nginx/snippets/emby-cors-proxy.conf
       nginx/snippets/emby-api-proxy.conf nginx/snippets/emby-api-common.conf)
[ "$FAIL2BAN" = "0" ] || FILES+=(fail2ban/filter.d/emby-api-proxy.conf fail2ban/jail.d/emby-api-proxy.conf)
for f in "${FILES[@]}"; do mkdir -p "$LOCAL/$(dirname "$f")"; cp "$HERE/etc/$f" "$LOCAL/$f"; done
if [ -n "$KEYS" ]; then cp "$KEYS" "$LOCAL/nginx/snippets/emby-api-keys.conf"; fi
cp "$HERE/activate.sh" "$LOCAL/activate.sh"
(cd "$LOCAL" && find . -type f ! -name 'SHA256SUMS*' -exec sha256sum {} + > SHA256SUMS.tmp && mv SHA256SUMS.tmp SHA256SUMS)

echo "== uploading to a staging directory =="
# --no-same-owner: root's tar would otherwise keep the local user's id.
# shellcheck disable=SC2016 # expands on the remote side
STAGE="$(tar -C "$LOCAL" -cf - . | "$SSH" -- 'umask 077; D="$(mktemp -d)" || exit 1; if tar -C "$D" --no-same-owner --no-same-permissions -xf -; then echo "$D"; else rm -rf "${D:?}"; exit 1; fi')"
case "$STAGE" in /?*/?*) ;; *) echo "upload failed" >&2; STAGE=""; exit 1 ;; esac

echo "== activating on the host =="
"$SSH" -- "bash '$STAGE/activate.sh' '$STAGE' '$VHOST' '$NGINX_CONF' '$FAIL2BAN'" </dev/null
echo "Next: ./deploy/nginx/check.sh https://<your Emby domain>"
