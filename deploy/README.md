# deploy/ · SSH helpers and nginx files

**[English](#english) · [Español](#español)**

---

# English

Connection details for your hosts, kept **only locally**, plus the nginx files (CORS proxy, API proxy, fail2ban) and the helpers that install and test them.

## Setup (once)

```bash
cp deploy/truenas.env.example deploy/truenas.env      # fill in host, port, user, path to your private key
```

`truenas.env` is gitignored and is read straight from disk by the helpers — it never needs to be pasted anywhere. The private key itself stays where it already is (e.g. `~/.ssh/`); the file only points to it. `NGINX_HOST_REMOTE_*` are the same thing for the host that runs nginx.

## Helpers

```bash
./deploy/truenas-ssh.sh                          # interactive session on the Emby host
./deploy/truenas-ssh.sh -- docker ps -a           # one command
./deploy/truenas-ssh.sh --scp file.txt dest       # scp with the same settings
./deploy/nginx-ssh.sh -- nginx -t -c /etc/nginx/nginx.conf   # same, for the nginx host
```

Both use `StrictHostKeyChecking=accept-new`: a new host is accepted on first contact, a *changed* host key aborts.

`emby-reapply-watchdog.sh` runs on the Emby host from cron: it checks the addons, the `index.html` tags and the theme entry are still in the container and runs the newest `reapply-<timestamp>.sh` when a container recreation wiped them; if Emby's version changed it re-runs the installer (`--installer /path/to/install-emby-custom.sh`), or without that flag logs that a reinstall is needed (`--dry-run` only reports). See the README, "Rollback, reapply, watchdog".

## nginx

`deploy/nginx/` **mirrors the nginx host**: every file goes to the same path it has under `deploy/nginx/` (e.g. `deploy/nginx/etc/nginx/conf.d/emby-api-cache.conf` → `/etc/nginx/conf.d/emby-api-cache.conf`). `nginx.conf` is never modified: `conf.d/*.conf` is already included in `http {}`, and the Emby `server {}` only needs these lines:

```nginx
include snippets/emby-cors-proxy.conf;        # only used with ENABLE_SITE_SCRAPING=1; leave it out otherwise
include snippets/emby-api-proxy.conf;
add_header Set-Cookie $emby_session_cookie;   # server level: reflects the Emby session into the /api-proxy/ cookie
```

nginx must be built with `--with-http_auth_request_module` (check `nginx -V`); `install.sh` adds all three lines when missing, and leaves an `include` you commented out as it is.

> **Updating from 1.3.3 or earlier?** Those snippets let line breaks and an encoded `?` in the path alter the outgoing request. Run `install.sh` again (or paste the snippets again if you pasted them) and then `check.sh`. Cause, scope and a harmless test: [docs/SECURITY-LAYERS.md](../docs/SECURITY-LAYERS.md), layer 7b.

The snippets use names your vhost has to define: `$emby_lan_client`, the `emby_backend` upstream, the `disk_cache` zone and the `emby_cache` / `emby_timing` log formats. If it does not have them, start from `conf.d/emby-prerequisites.conf.example`.

| File (under `deploy/nginx/etc/`) | Context | What |
|---|---|---|
| `nginx/conf.d/emby-prerequisites.conf.example` | `http` | What the other files expect from your configuration: Emby upstream, LAN addresses, CORS cache zone, access-log formats that redact the usual credentials (a repeated parameter is only redacted once). Copy and adjust only what you do not have |
| `nginx/snippets/emby-cors-proxy.conf` | `server` | Allow-listed CORS proxy for the Rotten Tomatoes / AlloCiné fallback. Rejects control characters in the path (`400`) |
| `nginx/conf.d/emby-api-cache.conf` | `http` | API proxy: cache zone, key-stripping map, client-origin maps (nothing hardcoded), rate-limit zone, include of the keys file |
| `nginx/snippets/emby-api-proxy.conf` | `server` | `location = /_emby_auth` (session check via `auth_request`: LAN source IP or the `emby_proxy_token` cookie validated against Emby) + the four `location ^~ /api-proxy/{mdblist,tmdb,kinopoisk,omdb}/` (`omdb/` answers `503` when there is no OMDb key) |
| `nginx/snippets/emby-api-common.conf` | — | Common body included by each API-proxy location. Rejects control characters and an encoded `?` or `#` in the path (`400`) and keeps the API keys out of the error log |
| `nginx/snippets/emby-api-keys.conf.example` | `http` | Template of the real keys file (`map` constants for TMDB, MDBList, Kinopoisk and OMDb; the OMDb one must exist even if empty). Copy to `emby-api-keys.conf`, chmod 600; generate it with `render-keys.sh` |
| `nginx/snippets/emby-resolver.conf.example` | `location` | Template of the per-site `resolver` used by the API and CORS proxies. Copy to `emby-resolver.conf` with the DNS servers your LAN may use (if your network only allows its own DNS, public resolvers here make the proxies return 502) |
| `nginx/snippets/emby-scan-block.conf` | `server` | Native block (regex `location`, returns 444) of WordPress/PHP vulnerability-scan paths on the Emby vhost. No WAF engine in the path, so it cannot stall WebSocket/streaming; still logged so fail2ban bans repeat offenders. See [docs/SECURITY-LAYERS.md](../docs/SECURITY-LAYERS.md) layer 11b |
| `nginx/conf.d/emby-log-redaction.conf` | `http` | Access-log privacy + traceability: redacts `X-Emby-Token=` from the URL (chained on the api_key `map`) and defines the njs `$emby_token_id` (pseudonymized session id). See [docs/SECURITY-LAYERS.md](../docs/SECURITY-LAYERS.md) layer 13 |
| `nginx/njs/emby-log.js` | njs | njs module computing `token_id = HMAC-SHA256(secret, token)` at log time (not reversible, not a credential), from the token in the URL or in the headers. Reads the secret from `secrets/emby-token-hmac.key` |
| `nginx/main.d/njs.conf` | **main** | `load_module` for njs. Loaded by a one-time `include /etc/nginx/main.d/*.conf;` at the top of `nginx.conf` (the only main-context line these improvements need) |
| `fail2ban/filter.d/emby-api-proxy.conf`, `fail2ban/jail.d/emby-api-proxy.conf` | fail2ban | Bans repeated 400/403/405/429 produced by nginx on `/api-proxy/` and `/cors-proxy/`. Set `ignoreip` to your network in `/etc/fail2ban/jail.local`, section `[emby-api-proxy]` (`install.sh` replaces this file) |
| `fail2ban/filter.d/emby-web-scan.conf`, `fail2ban/jail.d/emby-web-scan.conf` | fail2ban | Bans WordPress/PHP vulnerability scanners hitting the Emby vhost (`/wp-json`, `xmlrpc`, `.env`, …) |

The Emby log_formats (`emby_timing` / `emby_cache`, in the infra project's `conf.d/emby-tuning.conf`) reference `$emby_args_safe`, `token_id=$emby_token_id` and `request_id=$request_id`; the HMAC secret is generated on the host with `openssl rand -hex 32 > /etc/nginx/secrets/emby-token-hmac.key` (chmod 600) and is never committed.

Scripts in `deploy/nginx/`:

```bash
./deploy/nginx/render-keys.sh --from-truenas --out /tmp/keys.conf   # keys file from the NAS's secrets/api.env, never printed
./deploy/nginx/install.sh --vhost /etc/nginx/conf.d/emby.conf --keys /tmp/keys.conf --fail2ban
./deploy/nginx/check.sh https://emby.example.com --lan-origin http://192.168.1.10:8096   # add --cors-upstream only with ENABLE_SITE_SCRAPING=1
./deploy/nginx-ssh.sh -- /path/to/purge-assets.sh                  # after an install that changed the CSS, drop nginx's cached theme.css (--all-web: every /web/ entry)
```

`install.sh` uploads everything to a private staging directory, verifies the checksums before touching anything, backs up the current files and the vhost in `/etc/nginx/emby-backup-<timestamp>-<pid>/`, swaps the files, runs `nginx -t` **with the real config path** (`--nginx-conf` if it is not `/etc/nginx/nginx.conf`) and reloads; if any step fails, or the connection drops, it puts the previous files back. With `--fail2ban` it then installs the jail, reloads fail2ban and checks that the jail reads the logs (a failure here reverts only fail2ban). The host half is `activate.sh`. The files are replaced: local edits to them survive only in the backup. `check.sh` is the external test matrix (allowed API targets 200 + CORS header + cache HIT; Rotten Tomatoes/AlloCiné pages only with `--cors-upstream`; OMDb 200 or `503` if no key, denied 403, control characters or an encoded `?` in the path 400, preflight 204, POST 405, no key leaks). From outside the LAN use `--from-wan` and run it once: it produces 9 answers that the jail counts, and it bans at 10 in 10 minutes, so adding the manual checks of layer 7b gets you banned. Always run `check.sh` after `install.sh`.

If your nginx layout differs (Debian `sites-available`, Nginx Proxy Manager, Docker): the snippets are plain `location` blocks and the `conf.d` file is plain `http`-context directives — put them wherever your setup includes such files (NPM: the snippets go into the proxy host's *Custom locations* / *Advanced* tab; the `http`-context file into a custom `conf.d` include). Pasted copies are not updated by `install.sh`: paste them again after each update, or use `include` where possible.

## What does NOT go here

The API keys used by the installer live in `secrets/api.env` **inside the Emby data path on the NAS** (the wizard creates it). The optional key fields in `truenas.env.example` exist only to bootstrap a `--silent` run without the wizard, or to feed `render-keys.sh --from-env`.

---

# Español

Datos de conexión a tus hosts, guardados **solo localmente**, más los archivos de nginx (CORS proxy, API proxy, fail2ban) y los helpers que los instalan y prueban.

## Setup (una vez)

```bash
cp deploy/truenas.env.example deploy/truenas.env      # completá host, puerto, usuario y la ruta a tu clave privada
```

`truenas.env` está gitignored y los helpers lo leen directo del disco — nunca hace falta pegarlo en ningún lado. La clave privada queda donde ya esté (p. ej. `~/.ssh/`); el archivo solo apunta a ella. `NGINX_HOST_REMOTE_*` es lo mismo para el host donde corre nginx.

## Helpers

```bash
./deploy/truenas-ssh.sh                          # sesión interactiva en el host de Emby
./deploy/truenas-ssh.sh -- docker ps -a           # un comando puntual
./deploy/truenas-ssh.sh --scp archivo.txt destino # scp con la misma configuración
./deploy/nginx-ssh.sh -- nginx -t -c /etc/nginx/nginx.conf   # ídem, para el host de nginx
```

Ambos usan `StrictHostKeyChecking=accept-new`: un host nuevo se acepta en el primer contacto; una clave de host *cambiada* corta.

`emby-reapply-watchdog.sh` corre en el host de Emby desde cron: comprueba que los addons, los tags de `index.html` y la entrada del tema siguen en el container y ejecuta el `reapply-<timestamp>.sh` más reciente cuando una recreación del container los borró; si cambió la versión de Emby vuelve a correr el instalador (`--installer /ruta/a/install-emby-custom.sh`), o sin esa opción deja registrado que hace falta reinstalar (`--dry-run` solo informa). Ver el README, "Rollback, reapply, watchdog".

## nginx

`deploy/nginx/` **espeja el host de nginx**: cada archivo va al mismo path que tiene bajo `deploy/nginx/` (p. ej. `deploy/nginx/etc/nginx/conf.d/emby-api-cache.conf` → `/etc/nginx/conf.d/emby-api-cache.conf`). `nginx.conf` nunca se modifica: `conf.d/*.conf` ya se incluye en `http {}`, y el `server {}` de Emby solo necesita estas líneas:

```nginx
include snippets/emby-cors-proxy.conf;        # solo se usa con ENABLE_SITE_SCRAPING=1; si no, no la pongas
include snippets/emby-api-proxy.conf;
add_header Set-Cookie $emby_session_cookie;   # a nivel server: refleja la sesión de Emby en la cookie de /api-proxy/
```

nginx tiene que estar compilado con `--with-http_auth_request_module` (ver `nginx -V`); `install.sh` agrega las tres líneas si faltan, y deja como está un `include` que hayas comentado.

> **¿Actualizás desde la 1.3.3 o anterior?** Esos snippets dejaban que los saltos de línea y un `?` codificado en la ruta alteraran el pedido de salida. Volvé a correr `install.sh` (o a pegar los snippets, si los habías pegado) y después `check.sh`. Causa, alcance y una prueba inofensiva: [docs/SECURITY-LAYERS.md](../docs/SECURITY-LAYERS.md), capa 7b.

Los snippets usan nombres que tu vhost tiene que definir: `$emby_lan_client`, el upstream `emby_backend`, la zona `disk_cache` y los formatos de log `emby_cache` / `emby_timing`. Si no los tiene, partí de `conf.d/emby-prerequisites.conf.example`.

| Archivo (bajo `deploy/nginx/etc/`) | Contexto | Qué es |
|---|---|---|
| `nginx/conf.d/emby-prerequisites.conf.example` | `http` | Lo que los demás archivos esperan de tu configuración: upstream de Emby, direcciones de la LAN, zona de caché del CORS proxy, formatos de log de acceso que redactan las credenciales habituales (un parámetro repetido solo se redacta una vez). Copiá y ajustá solo lo que no tengas |
| `nginx/snippets/emby-cors-proxy.conf` | `server` | CORS proxy con lista blanca para el fallback de Rotten Tomatoes / AlloCiné. Rechaza caracteres de control en la ruta (`400`) |
| `nginx/conf.d/emby-api-cache.conf` | `http` | API proxy: zona de caché, map que quita la key, maps de origen del cliente (nada hardcodeado), zona de rate limit, include del archivo de keys |
| `nginx/snippets/emby-api-proxy.conf` | `server` | `location = /_emby_auth` (chequeo de sesión vía `auth_request`: IP de origen en la LAN o la cookie `emby_proxy_token` validada contra Emby) + las cuatro `location ^~ /api-proxy/{mdblist,tmdb,kinopoisk,omdb}/` (`omdb/` responde `503` si no hay key de OMDb) |
| `nginx/snippets/emby-api-common.conf` | — | Cuerpo común incluido por cada location del API proxy. Rechaza caracteres de control y un `?` o `#` codificado en la ruta (`400`) y mantiene las keys de API fuera del log de errores |
| `nginx/snippets/emby-api-keys.conf.example` | `http` | Plantilla del archivo real de keys (constantes `map` para TMDB, MDBList, Kinopoisk y OMDb; la de OMDb tiene que existir aunque esté vacía). Copiar a `emby-api-keys.conf`, chmod 600; generarlo con `render-keys.sh` |
| `nginx/snippets/emby-resolver.conf.example` | `location` | Plantilla del `resolver` por sitio que usan el API proxy y el CORS proxy. Copiar a `emby-resolver.conf` con los DNS que tu LAN puede usar (si tu red solo permite su propio DNS, poner resolvers públicos acá hace que los proxies devuelvan 502) |
| `nginx/snippets/emby-scan-block.conf` | `server` | Bloqueo nativo (`location` regex, devuelve 444) de rutas de escaneo WordPress/PHP en el vhost de Emby. Sin motor WAF en el camino, así que no puede colgar WebSocket/streaming; se loguea igual para que fail2ban banee reincidentes. Ver [docs/SECURITY-LAYERS.md](../docs/SECURITY-LAYERS.md) capa 11b |
| `nginx/conf.d/emby-log-redaction.conf` | `http` | Privacidad + trazabilidad del log de acceso: redacta `X-Emby-Token=` de la URL (encadenado sobre el `map` de api_key) y define el `$emby_token_id` njs (id de sesión pseudonimizado). Ver [docs/SECURITY-LAYERS.md](../docs/SECURITY-LAYERS.md) capa 13 |
| `nginx/njs/emby-log.js` | njs | Módulo njs que calcula `token_id = HMAC-SHA256(secret, token)` en tiempo de log (no reversible, no es credencial), a partir del token en la URL o en los headers. Lee el secreto de `secrets/emby-token-hmac.key` |
| `nginx/main.d/njs.conf` | **principal** | `load_module` de njs. Cargado por un `include /etc/nginx/main.d/*.conf;` de una sola vez al tope de `nginx.conf` (la única línea de contexto principal que estas mejoras necesitan) |
| `fail2ban/filter.d/emby-api-proxy.conf`, `fail2ban/jail.d/emby-api-proxy.conf` | fail2ban | Banea 400/403/405/429 repetidos que produce nginx en `/api-proxy/` y `/cors-proxy/`. Poné tu red en `ignoreip`, en `/etc/fail2ban/jail.local`, sección `[emby-api-proxy]` (`install.sh` reemplaza este archivo) |
| `fail2ban/filter.d/emby-web-scan.conf`, `fail2ban/jail.d/emby-web-scan.conf` | fail2ban | Banea escáneres de vulnerabilidades WordPress/PHP contra el vhost de Emby (`/wp-json`, `xmlrpc`, `.env`, …) |

Los log_format de Emby (`emby_timing` / `emby_cache`, en el `conf.d/emby-tuning.conf` del proyecto de infra) referencian `$emby_args_safe`, `token_id=$emby_token_id` y `request_id=$request_id`; el secreto HMAC se genera en el host con `openssl rand -hex 32 > /etc/nginx/secrets/emby-token-hmac.key` (chmod 600) y nunca se commitea.

Scripts en `deploy/nginx/`:

```bash
./deploy/nginx/render-keys.sh --from-truenas --out /tmp/keys.conf   # archivo de keys desde el secrets/api.env del NAS, sin imprimirlas
./deploy/nginx/install.sh --vhost /etc/nginx/conf.d/emby.conf --keys /tmp/keys.conf --fail2ban
./deploy/nginx/check.sh https://emby.example.com --lan-origin http://192.168.1.10:8096   # --cors-upstream solo con ENABLE_SITE_SCRAPING=1
./deploy/nginx-ssh.sh -- /ruta/a/purge-assets.sh                  # tras una instalación que cambió el CSS, descartar el theme.css cacheado (--all-web: todo /web/)
```

`install.sh` sube todo a un directorio temporal privado, verifica los checksums antes de tocar nada, respalda los archivos actuales y el vhost en `/etc/nginx/emby-backup-<timestamp>-<pid>/`, intercambia los archivos, corre `nginx -t` **con la ruta real de la config** (`--nginx-conf` si no es `/etc/nginx/nginx.conf`) y recarga; si falla cualquier paso, o se corta la conexión, vuelve a poner los archivos anteriores. Con `--fail2ban` instala después la jail, recarga fail2ban y comprueba que la jail lea los logs (una falla acá revierte solo fail2ban). La mitad que corre en el host es `activate.sh`. Los archivos se reemplazan: las ediciones locales sobre ellos sobreviven solo en el backup. `check.sh` es la matriz de pruebas externa (destinos de API permitidos 200 + header CORS + HIT de caché; páginas de Rotten Tomatoes/AlloCiné solo con `--cors-upstream`; OMDb 200 o `503` si no hay key, denegados 403, caracteres de control o un `?` codificado en la ruta 400, preflight 204, POST 405, sin fugas de keys). Desde afuera de la LAN usá `--from-wan` y corrélo una sola vez: produce 9 respuestas que la jail cuenta, y banea a las 10 en 10 minutos, así que sumarle las pruebas manuales de la capa 7b te deja baneado. Corré siempre `check.sh` después de `install.sh`.

Si tu nginx tiene otra estructura (Debian `sites-available`, Nginx Proxy Manager, Docker): los snippets son bloques `location` planos y el archivo de `conf.d` son directivas planas de contexto `http` — ponelos donde tu instalación incluya ese tipo de archivos (NPM: los snippets van en *Custom locations* / *Advanced* del proxy host; el archivo de contexto `http` en un include propio de `conf.d`). `install.sh` no actualiza las copias pegadas: volvé a pegarlas en cada actualización, o usá `include` donde se pueda.

## Qué NO va acá

Las API keys que usa el instalador viven en `secrets/api.env` **dentro de la ruta de datos de Emby en el NAS** (las crea el wizard). Los campos opcionales de keys en `truenas.env.example` existen solo para bootstrapear una corrida `--silent` sin wizard, o para alimentar `render-keys.sh --from-env`.
