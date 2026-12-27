# Security layers, in request order · Capas de seguridad, en el orden del flujo

[English](#english) · [Español](#español) · Summary: [../SECURITY.md](../SECURITY.md)

---

## English

This walks the path of one request from a browser to the third-party rating
APIs and back, naming every layer it crosses, what that layer stops, and
the recommended setting. Layers marked *(vhost)* are part of the Emby
reverse-proxy vhost the installer assumes exists; layers marked *(this
project)* ship in `deploy/nginx/`; *(host)* are host services.

```
browser ──TLS──> nginx vhost ──> [host check] ──> [location match]
                                                     │
              /emby/…, /web/…  ── admin paths LAN-only ── method gate (WAN) ── Emby
              /api-proxy/…     ── path check ── client-origin gate ── rate limit ── key injection ── cache ── TMDB/MDBList/Kinopoisk/OMDb
              /cors-proxy/…    ── path check ── target allow-list ── method gate ── cache ── RT/AlloCiné web (opt-in)
                                                     │
                       fail2ban (reads the access logs of the three paths above)
```

### 1. Transport *(vhost)*
TLS with Let's Encrypt, HTTP→HTTPS 301, HTTP/2 + HTTP/3, OCSP stapling,
HSTS (`max-age` rolled out gradually), `X-Content-Type-Options`,
`Referrer-Policy: strict-origin-when-cross-origin`, `Permissions-Policy`.
Stops: passive interception, protocol downgrade. Note: a location that sets
its own `add_header` does not inherit these; the project's snippets set
their own `nosniff`/`Referrer-Policy` for that reason.

### 2. Host check *(vhost)*
`if ($host != "emby.example.com") { return 444; }` — requests for any other
name on this IP are dropped without a response. Stops: IP-scanning bots.

### 3. Admin surface *(vhost)*
`/swagger`, `/emby/System/Configuration|Logs|Restart`, `/emby/ScheduledTasks`,
`/emby/Plugins`, `/emby/Library/Refresh`, activity log: `allow <LAN>; deny all;`
→ a real `403` from WAN (so fail2ban can see it). Stops: remote
administration of the server through the public name.

### 4. Method gate on the app path *(vhost)*
Non-LAN clients may only use GET/HEAD/POST/OPTIONS on `/`. Login
(`/emby/Users/AuthenticateByName`) is rate-limited to 5 POST/min per IP
(`429`). Stops: credential stuffing at speed; odd verbs from scanners.

### 5. Emby's own authentication *(Emby)*
Every `/emby/` API call carries `X-Emby-Token`, validated by Emby. The
installer never weakens this: `EMBY_API_KEY` is only used server-side by
the installer, via a `curl -K` config file, never on a command line.

### 6. API proxy — client-origin gate *(this project)*
`/api-proxy/*` answers only if `Referer`/`Origin` is the vhost's own origin
(PCRE back-reference against `$scheme://$host`, no hostname hardcoded) or a
private-range `http://` origin (Emby opened by LAN IP). Otherwise `403`.
**Strength: soft** — both headers are client-controlled; it is the cheap
first filter and feeds layer 11. Real authentication is layer 6b.

### 6b. API proxy — Emby session (`auth_request`) *(this project)*
Emby's web sends its access token as `X-Emby-Token` on every `/emby/`
call; nginx reflects that token, on 2xx responses only, into a cookie
`emby_proxy_token` (`Path=/api-proxy/; Secure; HttpOnly; SameSite=Strict;
Max-Age=30d` — no JS can read it, it only travels to `/api-proxy/`, another
site cannot make the browser send it). Every `/api-proxy/*` request then
runs `auth_request /_emby_auth`: a LAN source IP passes (Emby opened by IP
has no cookie for the domain, and is already inside the house); otherwise
the cookie is validated against Emby with `GET /emby/System/Info` (200 =
valid session, 401 = refused), result cached 5 min per token. Logging out
or removing the device in Emby invalidates the token and therefore the
proxy. Needs nginx built with `--with-http_auth_request_module`. Kill
switch: comment the `auth_request` line in `emby-api-common.conf`. Stops:
anyone without a live Emby session using the proxy, even with a forged
Referer.

### 7. API proxy — rate limit and method gate *(this project)*
`limit_req` 2 r/s per IP, burst 20 → `429`; only GET/HEAD (`405`);
`OPTIONS` answered locally (`204`). Stops: bulk scraping through the proxy,
which would burn the daily quota of the MDBList key.

### 7b. Both proxies — control characters in the path *(this project)*
First directive of the CORS proxy location and of `emby-api-common.conf`:

```nginx
if ($uri ~ "[\x00-\x1F\x7F]") { return 400; }
```

**Why it is needed.** nginx stores the path percent-decoded in `$uri` and in
the captures of a regex `location`. When `proxy_pass` contains variables,
nginx sends the resulting URI exactly as written, without encoding it again.
So `%0D%0A` in the requested path became a real line break in the request
nginx sent out: whatever followed it was read as a new header, or as a second
request on the same connection (CWE-93, CRLF injection / request splitting).
A second effect, in the CORS proxy's allow-list: in PCRE `$` also matches
before a trailing newline, so `<allowed host>%0A` passed the host check and
put that newline in the outgoing `Host` header.

The API proxy has a second check, right after the first:
`if ($uri ~ "[?#]") { return 400; }`. For the same reason, an encoded `?`
(`%3F`) in the path became the start of the outgoing query string: the client
could put its own parameters *before* the ones nginx adds, and the real key
ended up inside the value of the client's last parameter. The CORS proxy does
not need it: its `location` does not match a path with a decoded `?`, and its
requests carry no credentials.

**Affected:** `emby-cors-proxy.conf` and `emby-api-common.conf` of versions
1.0.0 to 1.3.3, if your vhost includes them.

| | CORS proxy | API proxy |
|---|---|---|
| Who could send it | anyone who can reach the vhost, no session needed. `ENABLE_SITE_SCRAPING=0` does not change that: it only stops the addons from using the location | a client that passes layers 6 and 6b: a valid Emby session, or a LAN address |
| Where it went | only the servers of the allow-listed sites (`rottentomatoes.com`, `allocine.fr` and, up to 1.3.1, `themoviedb.org`), from your server's address | only the API provider of that location; the altered request carried your API key for that same provider |
| What it did not allow | choosing another server to connect to | choosing another server to connect to. Reading the key through an encoded `?` could **not be ruled out**: it depends on whether the provider repeats a parameter in its answer. Fixed in 1.3.4 |

Reproduced against a simulated destination with the complete snippets. What
the real sites and APIs do with such a request was not tested, and there is no
evidence of it having been used. If people you do not fully trust have an
account on your Emby, consider rotating the API keys after updating.

**Update an existing installation:**

1. Get the current files and run `./deploy/nginx/install.sh --vhost <your vhost file> --fail2ban`
   (it backs up, tests and reverts by itself). By hand: copy
   `emby-cors-proxy.conf` and `emby-api-common.conf` over the old ones, then
   `nginx -t` and reload.
2. If you **pasted** the locations instead of including the files (e.g. in
   Nginx Proxy Manager's *Advanced* tab), paste the new version again, or add
   the first line above inside each `/cors-proxy/` and `/api-proxy/` location,
   before anything else, and the `[?#]` one after it in the `/api-proxy/` ones.
3. If you do not use website scraping, you can also close the CORS proxy:
   comment out `include snippets/emby-cors-proxy.conf;` (`install.sh`
   respects a commented include).

**Verify, against your own server.** None of these requests leaves nginx,
updated or not: the first asks for a host outside the allow-list, the others
are an `OPTIONS` that nginx answers itself.

```bash
curl -s -o /dev/null -w '%{http_code}\n' --path-as-is \
  'https://emby.example.com/cors-proxy/https://example.com/%0d%0ax'            # 400 = updated, 403 = outdated
curl -s -o /dev/null -w '%{http_code}\n' --path-as-is -X OPTIONS -H 'Referer: https://emby.example.com/web/index.html' \
  'https://emby.example.com/api-proxy/tmdb/3/configuration%0d%0ax'             # 400 = updated, 204 = outdated
curl -s -o /dev/null -w '%{http_code}\n' --path-as-is -X OPTIONS -H 'Referer: https://emby.example.com/web/index.html' \
  'https://emby.example.com/api-proxy/tmdb/3/configuration%3Fx'                # 400 = updated, 204 = outdated
```

Each one counts for the fail2ban jail. From outside the LAN, do not add them
to a `check.sh --from-wan` run (9 counted answers) within 10 minutes: at 10
your address is banned for an hour.

`check.sh` includes them, and the installer warns when the API proxy it is
configured with does not answer `400`.

**Limits.** It covers these two snippets, not other locations of your vhost:
any `proxy_pass` built with `$uri` or with captures of a regex `location`
needs the same check. It looks at the path only; the query string (`$args`)
is not decoded by nginx and still reaches the destination encoded. Spaces and
non-ASCII characters are still sent decoded, as before: they cannot break the
request into two.

### 8. API proxy — key injection and one fixed upstream per location *(this project)*
The addons are installed with a placeholder instead of the real keys; nginx
strips `api_key=`/`apikey=` from the query and adds the real value (query
for TMDB/MDBList/OMDb, `X-API-KEY` header for Kinopoisk) from
`snippets/emby-api-keys.conf` (`chmod 600`, read by the master as root).
Each location proxies to exactly one host — it is not an open proxy. The
installer refuses to install if a real key value is found in a staged
addon. Stops: key exfiltration from the client, key sharing between users.

### 9. Shared cache *(this project)*
`proxy_cache` keyed by provider + path + query-without-key; `24h`/`7d`
TTLs; stale entries served instantly while refreshed in the background.
Besides speed, it caps how much traffic any one client can generate toward
the third-party API (a repeated request never leaves nginx). Recommended:
keep `inactive`/`max_size` bounded (30d / 512 MB); watch hit ratio with
`deploy/nginx/check.sh`.

### 10. CORS proxy — target allow-list *(this project)*
`/cors-proxy/<url>` forwards only to `rottentomatoes.com` and `allocine.fr`
(`403` otherwise; TMDB's website is excluded on purpose), GET/HEAD only, cookies stripped both
ways, target CSP/frame headers removed, redirects rewritten back through
the proxy (and therefore through the allow-list again). Stops: SSRF-style
use of the proxy to reach arbitrary hosts, cookie leakage.

### 11. fail2ban *(host)*
Jails read nginx's access logs: `[emby]` (Emby app-level auth failures),
`[emby-admin-probe]` (403 on the admin paths), and this project's
`[emby-api-proxy]` (400/403/405/429 on `/api-proxy/` and `/cors-proxy/`, including the
rate-limit 429, which nginx logs with the already rewritten upstream path,
`maxretry 10` in `10m`, `bantime 1h`), and `[emby-web-scan]` (WordPress/PHP
vulnerability scanners on the vhost: `/wp-json`, `xmlrpc`, `.env`, …,
`maxretry 2`). Stops: sustained probing/abuse from one IP at the firewall,
before nginx spends more cycles on it. Test a filter with
`fail2ban-regex <log> <filter>` before enabling it.

About `[emby-api-proxy]`:
- Only answers produced by nginx count (`cache_status=-` in the log). A 400,
  403 or 429 relayed from a third party does not: it would ban a browser for
  the third party's decision.
- The `401` for a missing or expired Emby session does **not** count: a
  browser whose session expired produces a burst of them by opening one title.
- Up to 1.3.3 the shipped jail did not set `backend`. Where the distribution
  defaults to `systemd` (the RHEL family) it started, looked healthy and read
  no file, so it never banned. Check yours: `fail2ban-client get
  emby-api-proxy logpath` must list the two logs. `install.sh --fail2ban` now
  fails if it does not.
- Put your own network in `ignoreip`, in `/etc/fail2ban/jail.local`, section
  `[emby-api-proxy]` (`install.sh` replaces the file in `jail.d/`).

### 11b. Native scan-path block *(`snippets/emby-scan-block.conf`, shipped here)*
A regex `location` on the Emby vhost drops the same vulnerability-scan paths
with `return 444` (connection closed, no response) *at request time*, before
they reach the app — complementing the after-the-fact `[emby-web-scan]` ban.
It is deliberately a plain `location`, **not** a WAF engine: an OWASP Coraza
WAF was evaluated here and caused an outage (the experimental `coraza-nginx`
connector stalls WebSocket/streaming and hangs on `deny`), so the engine was
deferred.
A `location`/`return` cannot sit on the WebSocket/streaming data path, so it
carries none of that risk.

### 12. Installer-side controls *(this project)*
Downloads hashed and compared with the last good install
(`--require-known-hashes` to hard-stop on change; `CSS_PIN_REF` to pin);
every file verified byte-for-byte in the container; `skinmanager.js`
patched at one unique anchor and verified to differ from Emby's original by
exactly the inserted entry; full backup + rollback before anything is
touched; config file parsed and validated, never sourced; secrets file
ownership/permissions checked; concurrent runs excluded with `flock`.

### 13. Access-log token privacy + traceability *(`conf.d/emby-log-redaction.conf` + `njs/emby-log.js`, shipped here; the nginx host is managed elsewhere)*
Found 2026-09-28 while comparing an old (2015) open-source Samsung Smart TV
Emby client against this deployment's real traffic, as a side project to
understand the protocol better (not a scheduled audit): the old client sent
the session token as the `X-MediaBrowser-Token` **header**; every current
Emby client (Emby Web, Emby for Android, Emby for Samsung/Tizen) instead
sends it as an `X-Emby-Token=<32-hex>` **URL query parameter**. The vhost
already had a redaction map for the `api_key=` URL-parameter fallback,
but its own comment explicitly assumed *"the header form
(X-Emby-Token) is unaffected"* — true for the 2015 protocol, false for every
client in use today. Result: **2,576 unredacted session tokens** in a single
day's `emby_access.log` before the fix (confirmed by grep, not estimated).

Fix (kept OUT of the shared `nginx.conf` by design): a new dedicated file
`conf.d/emby-log-redaction.conf` (http context, shipped in this repo under
`deploy/nginx/etc/nginx/conf.d/`) defines `map $args_safe $emby_args_safe`
that chains on the existing api_key-redacted `$args_safe` and additionally
redacts `X-Emby-Token=<value>`; the Emby `log_format`s (`emby_timing` /
`emby_cache` in `conf.d/emby-tuning.conf`) are pointed at `$emby_args_safe`.
`nginx.conf` is left untouched. Backed up, `nginx -t`, reloaded with zero
downtime.
**Pseudonymization instead of blind redaction (traceability preserved).**
Full redaction removes a credential but also destroys the ability to
correlate a session's requests. So alongside redacting the raw token from the
URL, the Emby `log_format`s now also carry:
- `token_id=$emby_token_id` — a stable `HMAC-SHA256(server_secret, token)`
  truncated to 16 hex, computed at log time by the njs module
  `njs/emby-log.js`. It is the **same** value for every request of one
  session (so cliente → sesión → requests → playback → timestamps can be
  reconstructed) and for token reuse/theft detection (same token_id from two
  IPs/devices), yet it is **not reversible** to the token and is **not a
  usable credential**. The secret lives in `/etc/nginx/secrets/emby-token-hmac.key`
  (chmod 600), read once per worker; rotating it changes all token_ids
  (breaks cross-time correlation — documented, acceptable). The token is
  looked up in the URL first and then in the headers (`X-Emby-Token`,
  `X-MediaBrowser-Token`, `Token="…"` in `X-Emby-Authorization` /
  `Authorization`), so Android/TV apps — which never put it in the URL — get
  a token_id too, and the same token gives the same id either way.
- `request_id=$request_id` — nginx's native per-request unique id, for
  per-request tracing. No module or secret needed.

Together with what the URL already carries unredacted (`X-Emby-Device-Id`,
`X-Emby-Client`, and `UserId` on user-scoped paths, plus `PlaySessionId` on
playback), the access log keeps device-, user-, session- and request-level
traceability with **no** plaintext credential.

Enabling njs cost exactly **one** generic line in `nginx.conf`
(`include /etc/nginx/main.d/*.conf;`); `load_module` (main-context only, so it
cannot live in `conf.d/`) sits in `main.d/njs.conf`. That is the only
`nginx.conf` line these improvements need, and it is dynamic-module
infrastructure, not Emby logic.

Verified against **real production traffic** (the household's Samsung TV,
mid-playback) rather than a synthetic request: `X-Emby-Token=REDACTED` and
`api_key=REDACTED` confirmed, `token_id` stable across a session (1 id / 4
requests) while `request_id` was unique per request, zero raw tokens in the
**access** logs since (the error log is a separate problem: layer 13b).
Stops: session tokens sitting in plaintext, readable by anything with
read access to the log file (backups, a log-shipper, another service on the
same host), for as long as the log retention window (weeks to months here) —
without losing forensic correlation.

**Known gaps, left as-is on purpose:**
- Logs written *before* the fix (rotated `.gz` files going back to August,
  plus that day's own log before the reload) still hold real tokens in
  plaintext. Purging/rotating them is a retention decision for whoever owns
  that host, not something this project's tooling did unilaterally.
- The nginx host is managed by a separate, Ansible-managed infrastructure
  project. `nginx.conf` is deliberately not modified; the redaction lives in
  `conf.d/emby-log-redaction.conf` (new) plus a two-token change to
  `conf.d/emby-tuning.conf`'s Emby `log_format`s. Those live on the host but
  will be overwritten by that project's next provisioning run unless ported
  into its templates. Documented here because the *finding* came from this project's
  investigation and affects this deployment either way.

### 13b. Credentials in the nginx error log *(API proxy: this project; the rest: vhost)*
`log_format` does not apply to `error_log`: its format is fixed, and every
message about a request carries `request: "…"` and, if the failure concerns
the upstream, `upstream: "…"`, both with the full query string. No `map` can
redact them. Two credentials end up there:

- **Emby session tokens**, when a client sends `X-Emby-Token=` in the URL and
  that request fails (typically while Emby restarts).
- **The third-party API keys**, in the API proxy: `upstream:` shows the URL
  *after* nginx adds the key. A refused connection or a failed TLS handshake
  with the provider was enough. Up to 1.3.3 the snippet logged at `warn`.

nginx options, and what each one costs:

| Option | Effect | Cost |
|---|---|---|
| Raise the `error_log` level of the locations that handle credentials (**used here**) | the messages are not written | the text of the reason is lost; compensated in the access log, below |
| `limit_req_log_level` | removes only the rate-limit messages | connection failures, the most frequent case, stay |
| Shorter retention (`rotate` in logrotate) | bounds how long a token stays on disk | they are still written; lowering it deletes older logs at the next rotation, needed ones included |
| Permissions (`640`, a group without members) | limits who reads them | they are still written, and backups copy them |
| Send `error_log` to syslog and rewrite it there | keeps the text, redacted | another component to maintain, and rules that must cover every repetition of the parameter |

What ships: `emby-api-common.conf` logs at `emerg`, because messages at any
lower level can include the key. The CORS proxy stays at `warn`: its URLs
carry no credentials. Recommended for the vhost: `error_log … crit;` in the
locations that proxy `/emby/` and `/web/` (`crit` keeps e.g. a full disk; such
a message can still include a URL, but it is rare).

To keep the diagnosis, add `upstream_addr=$upstream_addr
upstream_status=$upstream_status` to the access `log_format`s
(`conf.d/emby-prerequisites.conf.example` has them):

| Access log | Meaning |
|---|---|
| `502`, `upstream_addr=-` | the name did not resolve: check `emby-resolver.conf` |
| `502` with an address | connection refused or dropped, or TLS failure |
| `504` | the destination did not answer in time |
| `429`, `upstream_addr=-` | this server's rate limit |

For the exact text, set the level back to `warn` while you reproduce the
problem, then restore it and delete what was written.

**Old logs keep what they already have.** Changing the level does not clean
them. If that matters to you: remove or rewrite the old `emby_error.log*`
(and their backups), sign out or remove the affected devices in Emby, which
invalidates their tokens, and rotate any API key that shows up. To count lines without displaying them:

```bash
zgrep -ciE '(X-Emby-Token|api_?key)=[0-9a-z]{8,}' /var/log/nginx/emby_error.log*
```

---

## Español

Recorre el camino de un pedido desde el navegador hasta las APIs de ratings
de terceros y vuelta, nombrando cada capa que atraviesa, qué frena esa capa
y la configuración recomendada. Las capas marcadas *(vhost)* son parte del
vhost del reverse proxy de Emby que el instalador da por existente; las
marcadas *(este proyecto)* vienen en `deploy/nginx/`; *(host)* son servicios
del host.

```
navegador ──TLS──> vhost nginx ──> [chequeo de host] ──> [match de location]
                                                          │
              /emby/…, /web/…  ── rutas admin solo LAN ── filtro de métodos (WAN) ── Emby
              /api-proxy/…     ── chequeo de ruta ── origen del cliente ── rate limit ── inyección de key ── caché ── TMDB/MDBList/Kinopoisk/OMDb
              /cors-proxy/…    ── chequeo de ruta ── lista blanca de destinos ── filtro de métodos ── caché ── RT/AlloCiné web (opcional)
                                                          │
                          fail2ban (lee los access logs de las tres rutas de arriba)
```

### 1. Transporte *(vhost)*
TLS con Let's Encrypt, 301 de HTTP a HTTPS, HTTP/2 + HTTP/3, OCSP
stapling, HSTS (`max-age` desplegado gradualmente),
`X-Content-Type-Options`, `Referrer-Policy: strict-origin-when-cross-origin`,
`Permissions-Policy`. Frena: intercepción pasiva, downgrade de protocolo.
Nota: una location que define su propio `add_header` no hereda estos; por
eso los snippets del proyecto ponen sus propios `nosniff`/`Referrer-Policy`.

### 2. Chequeo de host *(vhost)*
`if ($host != "emby.example.com") { return 444; }` — los pedidos a
cualquier otro nombre sobre esta IP se cortan sin respuesta. Frena: bots
que barren IPs.

### 3. Superficie de administración *(vhost)*
`/swagger`, `/emby/System/Configuration|Logs|Restart`, `/emby/ScheduledTasks`,
`/emby/Plugins`, `/emby/Library/Refresh`, activity log: `allow <LAN>; deny all;`
→ un `403` real desde WAN (para que fail2ban lo vea). Frena: administrar el
servidor a través del nombre público.

### 4. Filtro de métodos en la ruta de la app *(vhost)*
Los clientes fuera de la LAN solo pueden usar GET/HEAD/POST/OPTIONS en `/`.
El login (`/emby/Users/AuthenticateByName`) se limita a 5 POST/min por IP
(`429`). Frena: credential stuffing a velocidad; verbos raros de scanners.

### 5. La autenticación propia de Emby *(Emby)*
Cada llamada `/emby/` lleva `X-Emby-Token`, validado por Emby. El instalador
nunca la debilita: `EMBY_API_KEY` solo la usa el instalador del lado
servidor, vía un archivo de config de `curl -K`, nunca en una línea de
comando.

### 6. API proxy — origen del cliente *(este proyecto)*
`/api-proxy/*` responde solo si `Referer`/`Origin` es el origen del propio
vhost (retrorreferencia PCRE contra `$scheme://$host`, sin hostname
hardcodeado) o un origen `http://` de rango privado (Emby abierto por IP de
LAN). Si no, `403`. **Fuerza: blanda** — ambos headers los controla el
cliente; es el primer filtro barato y alimenta la capa 11. La autenticación
real es la capa 6b.

### 6b. API proxy — sesión de Emby (`auth_request`) *(este proyecto)*
La web de Emby manda su token de acceso como `X-Emby-Token` en cada llamada
a `/emby/`; nginx refleja ese token, solo en respuestas 2xx, en una cookie
`emby_proxy_token` (`Path=/api-proxy/; Secure; HttpOnly; SameSite=Strict;
Max-Age=30d` — ningún JS la lee, solo viaja a `/api-proxy/`, otro sitio no
puede hacer que el navegador la mande). Cada pedido a `/api-proxy/*` corre
entonces `auth_request /_emby_auth`: una IP de origen en la LAN pasa (Emby
abierto por IP no tiene la cookie del dominio y ya está dentro de casa); si
no, la cookie se valida contra Emby con `GET /emby/System/Info` (200 =
sesión válida, 401 = rechazada), resultado cacheado 5 min por token.
Cerrar sesión o borrar el dispositivo en Emby invalida el token y por lo
tanto el proxy. Requiere nginx compilado con
`--with-http_auth_request_module`. Kill switch: comentar la línea
`auth_request` en `emby-api-common.conf`. Frena: a cualquiera sin una
sesión viva de Emby, aunque falsifique el Referer.

### 7. API proxy — rate limit y filtro de métodos *(este proyecto)*
`limit_req` 2 r/s por IP, burst 20 → `429`; solo GET/HEAD (`405`); `OPTIONS`
respondido localmente (`204`). Frena: scraping masivo a través del proxy,
que quemaría el cupo diario de la key de MDBList.

### 7b. Los dos proxies — caracteres de control en la ruta *(este proyecto)*
Primera directiva de la location del CORS proxy y de `emby-api-common.conf`:

```nginx
if ($uri ~ "[\x00-\x1F\x7F]") { return 400; }
```

**Por qué hace falta.** nginx guarda la ruta decodificada en `$uri` y en las
capturas de una `location` con regex. Cuando `proxy_pass` lleva variables,
nginx manda la URI resultante tal cual, sin volver a codificarla. Así, un
`%0D%0A` en la ruta pedida se convertía en un salto de línea real en el
pedido que salía de nginx: lo que seguía se leía como un header nuevo, o como
un segundo pedido por la misma conexión (CWE-93, inyección de CRLF / request
splitting). Un segundo efecto, en la lista blanca del CORS proxy: en PCRE `$`
también coincide antes de un salto de línea final, así que
`<host permitido>%0A` pasaba el chequeo de host y dejaba ese salto en el
header `Host` de salida.

El API proxy tiene un segundo chequeo, justo después del primero:
`if ($uri ~ "[?#]") { return 400; }`. Por el mismo motivo, un `?` codificado
(`%3F`) en la ruta pasaba a ser el comienzo del query string de salida: el
cliente podía poner parámetros propios *antes* de los que agrega nginx, y la
key real quedaba dentro del valor del último parámetro del cliente. El CORS
proxy no lo necesita: su `location` no coincide con una ruta que tenga un `?`
decodificado, y sus pedidos no llevan credenciales.

**Afecta a:** `emby-cors-proxy.conf` y `emby-api-common.conf` de las versiones
1.0.0 a 1.3.3, si tu vhost los incluye.

| | CORS proxy | API proxy |
|---|---|---|
| Quién podía mandarlo | cualquiera que llegue al vhost, sin sesión. `ENABLE_SITE_SCRAPING=0` no lo cambia: solo hace que los addons no usen la location | un cliente que pase las capas 6 y 6b: una sesión válida de Emby o una dirección de la LAN |
| Adónde iba | solo a los servidores de los sitios de la lista blanca (`rottentomatoes.com`, `allocine.fr` y, hasta la 1.3.1, `themoviedb.org`), desde la dirección de tu servidor | solo al proveedor de API de esa location; el pedido alterado llevaba tu key de ese mismo proveedor |
| Qué no permitía | elegir otro servidor al cual conectarse | elegir otro servidor al cual conectarse. La lectura de la key mediante un `?` codificado **no pudo descartarse**: depende de que el proveedor repita un parámetro en su respuesta. Corregido en la 1.3.4 |

Reproducido contra un destino simulado, con los snippets completos. No se
probó qué hacen los sitios y las APIs reales con un pedido así, y no hay
evidencia de que se haya usado. Si en tu Emby tienen cuenta personas en las que
no confiás del todo, considerá rotar las keys de API después de actualizar.

**Actualizar una instalación existente:**

1. Traé los archivos actuales y corré `./deploy/nginx/install.sh --vhost <tu archivo de vhost> --fail2ban`
   (respalda, prueba y revierte solo). A mano: copiá `emby-cors-proxy.conf` y
   `emby-api-common.conf` sobre los anteriores, después `nginx -t` y recargar.
2. Si **pegaste** las locations en vez de incluir los archivos (p. ej. en la
   pestaña *Advanced* de Nginx Proxy Manager), volvé a pegar la versión nueva,
   o agregá la primera línea de arriba dentro de cada location `/cors-proxy/` y
   `/api-proxy/`, antes que nada, y la de `[?#]` después de ella en las
   `/api-proxy/`.
3. Si no usás el scraping de sitios web, también podés cerrar el CORS proxy:
   comentá `include snippets/emby-cors-proxy.conf;` (`install.sh` respeta un
   include comentado).

**Verificar, contra tu propio servidor.** Ninguno de estos pedidos sale de
nginx, esté actualizado o no: el primero pide un host fuera de la lista
blanca, los otros son un `OPTIONS` que nginx contesta solo.

```bash
curl -s -o /dev/null -w '%{http_code}\n' --path-as-is \
  'https://emby.example.com/cors-proxy/https://example.com/%0d%0ax'            # 400 = actualizado, 403 = desactualizado
curl -s -o /dev/null -w '%{http_code}\n' --path-as-is -X OPTIONS -H 'Referer: https://emby.example.com/web/index.html' \
  'https://emby.example.com/api-proxy/tmdb/3/configuration%0d%0ax'             # 400 = actualizado, 204 = desactualizado
curl -s -o /dev/null -w '%{http_code}\n' --path-as-is -X OPTIONS -H 'Referer: https://emby.example.com/web/index.html' \
  'https://emby.example.com/api-proxy/tmdb/3/configuration%3Fx'                # 400 = actualizado, 204 = desactualizado
```

Cada uno cuenta para la jail de fail2ban. Desde afuera de la LAN no los sumes
a una corrida de `check.sh --from-wan` (9 respuestas contadas) dentro de los
10 minutos: a las 10 tu dirección queda baneada una hora.

`check.sh` los incluye, y el instalador avisa cuando el API proxy que
tiene configurado no responde `400`.

**Límites.** Cubre estos dos snippets, no otras locations de tu vhost:
cualquier `proxy_pass` armado con `$uri` o con capturas de una `location` con
regex necesita el mismo chequeo. Mira solo la ruta; nginx no decodifica el
query string (`$args`), que sigue llegando codificado al destino. Los
espacios y los caracteres no ASCII se siguen mandando decodificados, como
antes: no pueden partir el pedido en dos.

### 8. API proxy — inyección de key y un solo destino por location *(este proyecto)*
Los addons se instalan con un placeholder en vez de las keys reales; nginx
quita `api_key=`/`apikey=` del query y agrega el valor real (query para
TMDB/MDBList/OMDb, header `X-API-KEY` para Kinopoisk) desde
`snippets/emby-api-keys.conf` (`chmod 600`, lo lee el master como root).
Cada location proxya exactamente a un host — no es un proxy abierto. El
instalador se niega a instalar si encuentra una key real en un addon
preparado. Frena: exfiltración de keys desde el cliente, keys compartidas
entre usuarios.

### 9. Caché compartida *(este proyecto)*
`proxy_cache` con clave proveedor + ruta + query-sin-key; TTL `24h`/`7d`;
las entradas vencidas se sirven al instante mientras se refrescan en
segundo plano. Además de velocidad, acota cuánto tráfico puede generar un
cliente hacia la API de terceros (un pedido repetido nunca sale de nginx).
Recomendado: `inactive`/`max_size` acotados (30d / 512 MB); mirar el hit
ratio con `deploy/nginx/check.sh`.

### 10. CORS proxy — lista blanca de destinos *(este proyecto)*
`/cors-proxy/<url>` reenvía solo a `rottentomatoes.com` y `allocine.fr`
(`403` si no; el sitio de TMDB queda fuera a propósito), solo GET/HEAD, cookies vaciadas en ambos
sentidos, CSP/frame del destino eliminados, redirects reescritos para volver
a pasar por el proxy (y por la lista blanca). Frena: uso tipo SSRF del proxy
para llegar a hosts arbitrarios, fuga de cookies.

### 11. fail2ban *(host)*
Las jails leen los access logs de nginx: `[emby]` (fallos de auth de la app
Emby), `[emby-admin-probe]` (403 en las rutas admin) y la de este proyecto
`[emby-api-proxy]` (400/403/405/429 en `/api-proxy/` y `/cors-proxy/`, incluido el
429 del rate limit, que nginx registra con la ruta del upstream ya reescrita,
`maxretry 10` en `10m`, `bantime 1h`) y `[emby-web-scan]` (escáneres de
vulnerabilidades WordPress/PHP en el vhost: `/wp-json`, `xmlrpc`, `.env`, …,
`maxretry 2`). Frena: sondeo/abuso sostenido desde una IP, en el firewall,
antes de que nginx gaste más ciclos. Probar un filtro con
`fail2ban-regex <log> <filtro>` antes de habilitarlo.

Sobre `[emby-api-proxy]`:
- Solo cuentan las respuestas que produce nginx (`cache_status=-` en el log).
  Un 400, 403 o 429 que viene de un tercero no cuenta: sería banear a un
  navegador por una decisión del tercero.
- El `401` por sesión de Emby ausente o vencida **no** cuenta: un navegador
  con la sesión vencida produce una ráfaga con solo abrir un título.
- Hasta la 1.3.3 la jail incluida no fijaba `backend`. Donde la distribución
  usa `systemd` por defecto (la familia RHEL) arrancaba, parecía sana y no
  leía ningún archivo, así que nunca baneaba. Revisá la tuya:
  `fail2ban-client get emby-api-proxy logpath` tiene que listar los dos logs.
  `install.sh --fail2ban` ahora falla si no es así.
- Poné tu propia red en `ignoreip`, en `/etc/fail2ban/jail.local`, sección
  `[emby-api-proxy]` (`install.sh` reemplaza el archivo de `jail.d/`).

### 11b. Bloqueo nativo de rutas de escaneo *(`snippets/emby-scan-block.conf`, incluido acá)*
Un `location` regex en el vhost de Emby dropea las mismas rutas de escaneo con
`return 444` (cierra la conexión, sin respuesta) *en tiempo de request*, antes
de que lleguen a la app — complementa el ban a posteriori de `[emby-web-scan]`.
Es a propósito un `location` plano, **no** un motor WAF: se evaluó Coraza (WAF
OWASP) acá y provocó un corte de acceso (el connector experimental
`coraza-nginx` cuelga WebSocket/streaming y traba en `deny`), así que el motor
quedó pospuesto.
Un `location`/`return` no puede sentarse sobre el camino de datos de
WebSocket/streaming, así que no tiene ese riesgo.

### 12. Controles del lado del instalador *(este proyecto)*
Descargas hasheadas y comparadas con la última instalación buena
(`--require-known-hashes` para frenar ante un cambio; `CSS_PIN_REF` para
fijar); cada archivo verificado byte a byte en el container;
`skinmanager.js` parcheado en un único ancla y verificado para que difiera
del original de Emby exactamente en la entrada insertada; backup completo +
rollback antes de tocar nada; archivo de configuración parseado y validado,
nunca "sourceado"; dueño/permisos del archivo de secretos verificados;
corridas concurrentes excluidas con `flock`.

### 13. Privacidad del token + trazabilidad en el log de acceso *(`conf.d/emby-log-redaction.conf` + `njs/emby-log.js`, incluidos acá; el host de nginx se gestiona aparte)*
Encontrado el 2026-09-28 al comparar un cliente viejo (2015), open source, de
Emby para Samsung Smart TV contra el tráfico real de este despliegue, como
proyecto paralelo para entender mejor el protocolo (no una auditoría
agendada): el cliente viejo mandaba el token de sesión por el **header**
`X-MediaBrowser-Token`; todo cliente actual de Emby (Emby Web, Emby for
Android, Emby for Samsung/Tizen) lo manda en cambio como **parámetro de URL**
`X-Emby-Token=<32-hex>`. El vhost ya tenía un `map` de enmascarado para el
fallback por URL `api_key=`, pero su propio comentario
asumía explícitamente *"the header form (X-Emby-Token) is unaffected"*
—cierto para el protocolo de 2015, falso para cualquier cliente de hoy.
Resultado: **2.576 tokens de sesión sin enmascarar** en un solo día de
`emby_access.log` antes del fix (confirmado con grep, no estimado).

Arreglo (dejado FUERA del `nginx.conf` compartido a propósito): un archivo
nuevo `conf.d/emby-log-redaction.conf` (contexto http, incluido en este repo
bajo `deploy/nginx/etc/nginx/conf.d/`) define `map $args_safe $emby_args_safe`
que se encadena sobre el `$args_safe` ya existente (con api_key redactada) y
además enmascara `X-Emby-Token=<valor>`; los `log_format` de Emby
(`emby_timing` / `emby_cache` en `conf.d/emby-tuning.conf`) se apuntan a
`$emby_args_safe`. `nginx.conf` queda intacto. Con backup, `nginx -t`,
recargado sin caída.

**Pseudonimización en vez de redacción a ciegas (trazabilidad preservada).**
Borrar el token del todo quita una credencial pero también destruye la
correlación entre las requests de una sesión. Por eso, además de redactar el
token crudo de la URL, los `log_format` de Emby ahora llevan:
- `token_id=$emby_token_id` — un `HMAC-SHA256(secret_servidor, token)`
  truncado a 16 hex, calculado en tiempo de log por el módulo njs
  `njs/emby-log.js`. Es el **mismo** valor para todas las requests de una
  sesión (permite reconstruir cliente → sesión → requests → reproducción →
  timestamps) y detectar reuso/robo de token (mismo token_id desde dos
  IPs/devices), pero **no es reversible** al token ni sirve como credencial.
  El secreto vive en `/etc/nginx/secrets/emby-token-hmac.key` (chmod 600),
  leído una vez por worker; rotarlo cambia todos los token_ids (rompe la
  correlación histórica — documentado, aceptable). El token se busca primero
  en la URL y después en los headers (`X-Emby-Token`, `X-MediaBrowser-Token`,
  `Token="…"` en `X-Emby-Authorization` / `Authorization`), así las apps de
  Android/TV — que nunca lo ponen en la URL — también tienen token_id, y el
  mismo token da el mismo id por cualquiera de las dos vías.
- `request_id=$request_id` — el id único por request nativo de nginx, para
  trazado por-request. No necesita módulo ni secreto.

Junto con lo que la URL ya lleva sin redactar (`X-Emby-Device-Id`,
`X-Emby-Client`, y `UserId` en rutas por usuario, más `PlaySessionId` en
reproducción), el log de acceso mantiene trazabilidad a nivel dispositivo, usuario,
sesión y request **sin** ninguna credencial en texto plano.

Habilitar njs costó exactamente **una** línea genérica en `nginx.conf`
(`include /etc/nginx/main.d/*.conf;`); el `load_module` (solo contexto
principal, no puede ir en `conf.d/`) vive en `main.d/njs.conf`. Es la única
línea de `nginx.conf` que estas mejoras necesitan, y es infraestructura de
carga de módulos, no lógica de Emby.

Verificado contra **tráfico real de producción** (la Smart TV Samsung de la
casa, reproduciendo algo) en vez de un pedido sintético: `X-Emby-Token=REDACTED`
y `api_key=REDACTED` confirmados, `token_id` estable en la sesión (1 id / 4
requests) y `request_id` único por request, cero tokens crudos en los logs de
**acceso** desde entonces (el log de errores es otro problema: capa 13b).
Frena: tokens de sesión quedando en texto plano, legibles por cualquier cosa
con acceso de lectura al archivo de log (backups, un log-shipper, otro servicio
en el mismo host), durante toda la ventana de retención — sin perder la
correlación forense.

**Huecos conocidos, dejados a propósito:**
- Los logs escritos *antes* del fix (los `.gz` rotados desde agosto, más lo
  que ese mismo día ya había quedado escrito antes del reload) siguen con
  tokens reales en texto plano. Purgar/rotar esos archivos es una decisión
  de retención de quien administra ese host, no algo que la herramienta de
  este proyecto hizo por su cuenta.
- El host de nginx lo gestiona un proyecto de infraestructura separado
  (Ansible). `nginx.conf` NO se modifica a propósito; la redacción vive en
  `conf.d/emby-log-redaction.conf` (nuevo) más un cambio de dos tokens en los
  `log_format` de Emby de `conf.d/emby-tuning.conf`. Eso quedó en vivo en el
  host, pero la próxima corrida de ese otro proyecto lo va a pisar salvo que se
  porte a sus templates. Se documenta acá porque
  el *hallazgo* salió de la investigación de este proyecto y afecta a este
  despliegue de cualquier manera.

### 13b. Credenciales en el log de errores de nginx *(API proxy: este proyecto; el resto: vhost)*
`log_format` no se aplica a `error_log`: su formato es fijo, y cada mensaje
sobre un pedido lleva `request: "…"` y, si la falla es del upstream,
`upstream: "…"`, los dos con el query string completo. Ningún `map` los puede
redactar. Ahí terminan dos credenciales:

- **Tokens de sesión de Emby**, cuando un cliente manda `X-Emby-Token=` en la
  URL y ese pedido falla (lo típico: mientras Emby reinicia).
- **Las keys de las APIs de terceros**, en el API proxy: `upstream:` muestra
  la URL *después* de que nginx agrega la key. Alcanzaba con una conexión
  rechazada o un handshake TLS fallido con el proveedor. Hasta la 1.3.3 el
  snippet registraba en nivel `warn`.

Opciones de nginx, y qué cuesta cada una:

| Opción | Efecto | Costo |
|---|---|---|
| Subir el nivel de `error_log` en las locations que manejan credenciales (**la usada acá**) | los mensajes no se escriben | se pierde el texto del motivo; se compensa en el log de acceso, abajo |
| `limit_req_log_level` | quita solo los mensajes del rate limit | quedan las fallas de conexión, el caso más frecuente |
| Menos retención (`rotate` en logrotate) | acota cuánto tiempo queda un token en disco | se siguen escribiendo; bajarla borra logs viejos en la próxima rotación, incluidos los que hagan falta |
| Permisos (`640`, un grupo sin miembros) | limita quién los lee | se siguen escribiendo, y los backups los copian |
| Mandar `error_log` a syslog y reescribirlo ahí | conserva el texto, redactado | otro componente que mantener, y reglas que tienen que cubrir cada repetición del parámetro |

Lo que viene en el proyecto: `emby-api-common.conf` registra en `emerg`,
porque los mensajes de cualquier nivel inferior pueden incluir la key. El CORS
proxy queda en `warn`: sus URLs no llevan credenciales. Recomendado para el
vhost: `error_log … crit;` en las locations que proxyan `/emby/` y `/web/`
(`crit` conserva, p. ej., un disco lleno; un mensaje así todavía puede incluir
una URL, pero es raro).

Para no perder diagnóstico, agregá `upstream_addr=$upstream_addr
upstream_status=$upstream_status` a los `log_format` de acceso
(`conf.d/emby-prerequisites.conf.example` los trae):

| Log de acceso | Significado |
|---|---|
| `502`, `upstream_addr=-` | el nombre no resolvió: revisar `emby-resolver.conf` |
| `502` con una dirección | conexión rechazada o cortada, o falla de TLS |
| `504` | el destino no contestó a tiempo |
| `429`, `upstream_addr=-` | el rate limit de este servidor |

Si hace falta el texto exacto, volvé el nivel a `warn` mientras reproducís el
problema; después restauralo y borrá lo que se haya escrito.

**Los logs viejos conservan lo que ya tienen.** Cambiar el nivel no los
limpia. Si te importa: borrá o reescribí los `emby_error.log*` viejos (y sus
backups), cerrá la sesión de los dispositivos afectados en Emby o eliminalos,
lo que invalida sus tokens, y rotá cualquier key de API que aparezca.
Para contar líneas sin mostrarlas:

```bash
zgrep -ciE '(X-Emby-Token|api_?key)=[0-9a-z]{8,}' /var/log/nginx/emby_error.log*
```
