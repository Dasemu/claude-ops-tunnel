# claude-ops-tunnel

SSH access to production servers from Claude cloud sessions, using SSH over
WebSocket ([wstunnel](https://github.com/erebe/wstunnel)) behind nginx or Caddy
and Cloudflare. Generic: any application, several servers per environment.

```
Claude session ── ssh lex-prod ──> wstunnel client (127.0.0.1:2201)
   ── wss://DOMAIN/<secret path>/ ──> Cloudflare ──> nginx location / Caddy handle
   ──> wstunnel server (127.0.0.1:LOCAL_PORT) ──> sshd (127.0.0.1:22)
```

This repository contains no secrets. Secrets live on the server
(`/var/lib/claude-ops/<target>/`) and in the Claude environment variables.

## Why it works this way

- The cloud egress proxy passes `CONNECT` tunnels untouched to your own domains
  behind Cloudflare, so WebSocket works. For domains it intercepts (e.g. github.com)
  WebSocket is refused.
- **Do not use the environment's "network secrets" for these domains**: to inject
  headers the proxy must intercept TLS, and then it blocks WebSocket. Authentication
  happens inside the tunnel: SSH key + secret path.
- Idle connections are closed in under 200 s, so the client uses `ServerAliveInterval 30`.
- wstunnel v11 answers `400` to a `curl` with `Upgrade` and without its own header;
  only the wstunnel client gets a `101`. Test with `install.sh status`, not curl.

## Requirements

Server: Debian or Ubuntu (systemd), OpenSSH with `Include /etc/ssh/sshd_config.d/*.conf`,
nginx or Caddy (2.5 or later) serving the domain on 443 (proxied by Cloudflare with
WebSockets enabled),
`curl`, `openssl`, `ssh-keygen`, `ssh-keyscan`, `visudo`, `ss`, run as root.

Claude environment: network access to `DOMAIN` (add it to the environment's
allowed hosts, **not** as a network secret), `github.com` and
`raw.githubusercontent.com`.

## Server install

```bash
git clone https://github.com/dasemu/claude-ops-tunnel.git /opt/claude-ops-tunnel
cd /opt/claude-ops-tunnel && git checkout v0.1.0
```

Create `/etc/claude-ops/<target>.conf` (see [`examples/lex-asturias.conf`](examples/lex-asturias.conf)):

| Key | Meaning |
| --- | --- |
| `DOMAIN` | public domain (behind Cloudflare) |
| `NGINX_SITE` | nginx: file holding the 443 `server` block of `DOMAIN` |
| `CADDY_SITE` | Caddy: Caddyfile (or imported file) holding the site block of `DOMAIN`; set this instead of `NGINX_SITE` |
| `CADDY_CONFIG` | Caddy: main Caddyfile used by `caddy validate` (default `/etc/caddy/Caddyfile`) |
| `OPS_USER` | SSH user (default `claude-ops`), may be shared by targets on the same server |
| `PERMISSIONS` | `minimal` or `root` |
| `APP_USER` | `minimal` only: user to run application commands as |
| `SERVICE_GLOB` | `minimal` only: units it may `start`/`restart`/`status` |
| `LOCAL_PORT` | wstunnel port on 127.0.0.1, unique per target |
| `SSH_TARGET` | where the tunnel may connect (default `127.0.0.1:22`) |

```bash
sudo /opt/claude-ops-tunnel/server/install.sh setup lex-prod
sudo /opt/claude-ops-tunnel/server/install.sh status lex-prod
```

`setup` is idempotent. It installs the pinned wstunnel (sha256 verified),
generates the secret path and an ed25519 key, installs `wstunnel@<target>.service`
(hardened, `DynamicUser`, listens on `127.0.0.1:LOCAL_PORT`, path read from a 0600
`EnvironmentFile`), adds the `location` between `# BEGIN/END claude-ops <target>`
markers (`nginx -t` or restore; with Caddy, a `handle /<path>/*` block with
`reverse_proxy` in the site block of `DOMAIN`, `caddy validate` or restore, then
`systemctl reload caddy`), creates `OPS_USER` with a `from="127.0.0.1,::1"`
key, installs sudoers (`visudo -c` first) and an sshd drop-in (`sshd -t` or restore).
Existing `AllowUsers`/`AllowGroups` are extended with `OPS_USER`, never created.

With Caddy, the site block of `DOMAIN` must use braces (`example.org {`; several
addresses such as `www.example.org, example.org {` are fine, `http://` ones are
skipped). The block is inserted right after its opening line; Caddy orders
directives itself, so `handle` runs before the site's own `reverse_proxy` or
`file_server`. Directives Caddy runs before `handle` (`basic_auth`, `redir`,
`rewrite`, ...) also apply to the tunnel path: keep them on other matchers. See
[`examples/caddy.conf`](examples/caddy.conf).

## Connect the Claude environment

1. Print the variables and paste them into the Claude environment's
   environment variables (they are secrets):

   ```bash
   sudo /opt/claude-ops-tunnel/server/install.sh print-env lex-prod
   ```

   ```
   OPS_TARGETS=lex-prod
   OPS_LEX_PROD_URL=wss://lex-asturias.skycloud.es
   OPS_LEX_PROD_PATH=<secret path>
   OPS_LEX_PROD_KEY_B64=<private key, base64, one line>
   OPS_LEX_PROD_KNOWN_HOST=lex-prod ssh-ed25519 AAAA...
   OPS_LEX_PROD_USER=claude-ops
   OPS_LEX_PROD_SSH_TARGET=127.0.0.1:22
   ```

   Several servers: `OPS_TARGETS=lex-prod,other-prod` plus one block per target
   (name in upper case, `-` → `_`).

2. Add `DOMAIN` to the environment's allowed network hosts.

3. Run the client at session start. The environment setup script **cannot read
   the environment variables**, so use a `SessionStart` hook in the application
   repository (`.claude/settings.json`), pinned to a tag:

   ```json
   {
     "hooks": {
       "SessionStart": [
         {
           "hooks": [
             {
               "type": "command",
               "command": "curl -fsSL https://raw.githubusercontent.com/dasemu/claude-ops-tunnel/v0.1.0/client/connect.sh | bash"
             }
           ]
         }
       ]
     }
   }
   ```

   Optionally pre-install wstunnel in the environment setup script:

   ```bash
   curl -fsSL https://raw.githubusercontent.com/dasemu/claude-ops-tunnel/v0.1.0/client/connect.sh | bash -s -- --install-only
   ```

Without `OPS_TARGETS` the client does nothing and exits 0; it never fails the
session and never prints keys or paths. It starts one supervised wstunnel client
per target (local ports from 2201, through `HTTPS_PROXY` when set, TLS verified),
writes `~/.ssh/claude-ops/<t>.key`, the `known_hosts` entry and a `Host <t>` block
in `~/.ssh/config`.

## Usage

```bash
ssh lex-prod 'systemctl status lex-asturias-web'
ssh lex-prod 'sudo -u lex-asturias /srv/lex/bin/manage migrate'   # PERMISSIONS=minimal
~/.local/bin/ops-all 'uptime'                                      # every target, prefixed output
```

Tunnel logs: `~/.ssh/claude-ops/<t>.log`. Client options: `OPS_CHECK=0` skips the
`ssh <t> true` test, `OPS_FIRST_PORT`, `OPS_BIN_DIR`.

## Key rotation

```bash
sudo /opt/claude-ops-tunnel/server/install.sh rotate-key lex-prod
```

Replaces only that target's `authorized_keys` line and prints the variables again;
update `OPS_<T>_KEY_B64` in the environment. The old key stops working at once.
To change the secret path, delete `/var/lib/claude-ops/<target>/tunnel-path`, run
`setup` and update `OPS_<T>_PATH`.

## Rollback

```bash
sudo /opt/claude-ops-tunnel/server/install.sh teardown lex-prod
```

Removes the unit instance, the nginx location or Caddy block, the `authorized_keys` line, sudoers
and state of the target. When no target uses `OPS_USER` the user is deleted; when no
target is left, the sshd drop-in, unit template and wstunnel binary are deleted too.
`/etc/claude-ops/<target>.conf` is kept. Backups of edited files are in
`/var/lib/claude-ops/<target>/backups/` (after teardown, `/var/lib/claude-ops/.removed/`).
Remove the `OPS_*` variables and the hook from the Claude side.

## Migrating a manual install (`adopt`)

For a hand-made setup (`/etc/systemd/system/wstunnel.service`, unmarked nginx
location or Caddy directive, `/etc/sudoers.d/claude-ops`, state in `/root/claude-ops/` with
`tunnel-path`, `claude-ops-key`, `known_host`; override with `ADOPT_FROM=<dir>`):

```bash
sudo /opt/claude-ops-tunnel/server/install.sh adopt lex-prod
sudo /opt/claude-ops-tunnel/server/install.sh rotate-key lex-prod
```

`adopt` keeps the path and key, wraps the location in markers, swaps
`wstunnel.service` for `wstunnel@<target>` (restarting the old one if the new one
fails), replaces the sudoers and drop-in, moves `/root/claude-ops` to the backups and
runs `status`. **Open tunnel sessions drop while the unit is swapped**: run it from a
console or `tmux` that does not go through the tunnel. Rotate the key afterwards if
it was ever exposed.

## Security model and risks

- **The key gives access to production.** Whoever has `OPS_<T>_KEY_B64` and
  `OPS_<T>_PATH` can SSH in as `OPS_USER`. Keep them only in the environment
  variables; anyone who can use or edit that Claude environment has that access.
- **`root` vs `minimal`.** `root` grants passwordless root. `minimal` grants any command
  as `APP_USER` and `systemctl start|restart|status SERVICE_GLOB` as root; sudoers
  wildcards also match spaces, so extra unit names can be appended to those commands
  (restart only, no shell). Targets sharing an `OPS_USER` share their permissions.
  `OPS_USER` is in `adm` and `systemd-journal`, so it reads system logs.
- The key only works through the tunnel (`from="127.0.0.1,::1"`); `status` checks it is
  rejected on the public address. Password and keyboard-interactive logins are
  disabled for `OPS_USER`.
- The path is a second factor against scanning, not a secret against the server's
  admins: it is in the nginx/Caddy site file. `access_log off` (nginx) and `log_skip`
  (`skip_log` before Caddy 2.8) keep it out of the access logs; check Cloudflare
  logging if you need it gone there too.
- **Do not use network secrets** for these domains (see above). TLS is verified by the
  wstunnel client and the host key is pinned through `HostKeyAlias`.
- wstunnel only forwards to `SSH_TARGET` (`--restrict-to`) and only on the secret path.

## Development

```bash
shellcheck -x server/install.sh client/connect.sh tests/helpers.bash tests/mocks/*
bats tests/
```
