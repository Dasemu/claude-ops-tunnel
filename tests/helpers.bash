# shellcheck shell=bash disable=SC2034
# Shared setup for the bats suites.
REPO="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"
INSTALL="${REPO}/server/install.sh"
CONNECT="${REPO}/client/connect.sh"

common_setup() {
  export MOCK_LOG="${BATS_TEST_TMPDIR}/mock.log"
  export MOCK_STATE="${BATS_TEST_TMPDIR}/mock-state"
  mkdir -p "${MOCK_STATE}"
  : >"${MOCK_LOG}"
  export PATH="${REPO}/tests/mocks:${PATH}"
}

# Fake server filesystem under CLAUDE_OPS_ROOT, with one 443 site.
server_setup() {
  common_setup
  export CLAUDE_OPS_ROOT="${BATS_TEST_TMPDIR}/root"
  R="${CLAUDE_OPS_ROOT}"
  mkdir -p "${R}/etc/claude-ops" "${R}/etc/nginx/sites-available" "${R}/etc/ssh/sshd_config.d" \
    "${R}/usr/local/bin" "${R}/etc/sudoers.d" "${R}/etc/systemd/system"
  cp "${REPO}/tests/mocks/wstunnel" "${R}/usr/local/bin/wstunnel"
  echo "Include /etc/ssh/sshd_config.d/*.conf" >"${R}/etc/ssh/sshd_config"
  write_site "${R}/etc/nginx/sites-available/lex-asturias" lex-asturias.skycloud.es
  write_conf lex-prod lex-asturias.skycloud.es lex-asturias 8090 root
}

write_site() { # <file> <domain>
  cat >"$1" <<SITE
server {
    listen 80;
    server_name $2;
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
    server_name $2 www.$2;
    ssl_certificate /etc/ssl/x.pem;

    location / {
        proxy_pass http://127.0.0.1:3000;
    }

    location /static/ {
        root /srv;
    }
}
SITE
}

write_conf() { # <target> <domain> <site> <port> <permissions> [ops_user]
  cat >"${CLAUDE_OPS_ROOT}/etc/claude-ops/$1.conf" <<CONF
# test config
DOMAIN=$2
NGINX_SITE=/etc/nginx/sites-available/$3
OPS_USER=${6:-claude-ops}
PERMISSIONS=$5
APP_USER=lex-asturias
SERVICE_GLOB=lex-asturias-*
LOCAL_PORT=$4
SSH_TARGET=127.0.0.1:22
CONF
}

state() { echo "${CLAUDE_OPS_ROOT}/var/lib/claude-ops/$1"; }
site() { echo "${CLAUDE_OPS_ROOT}/etc/nginx/sites-available/lex-asturias"; }
akeys() { echo "${CLAUDE_OPS_ROOT}/home/claude-ops/.ssh/authorized_keys"; }
mode_of() { stat -c '%a' "$1"; }

write_caddyfile() { # <file> <domain>
  cat >"$1" <<SITE
{
	email admin@example.org
}

(common) {
	encode gzip
}

http://$2 {
	redir https://{host}{uri}
}

www.$2, https://$2:443 {
	import common
	@api path /api/*
	reverse_proxy @api 127.0.0.1:3000
	file_server {
		root /srv
	}
}

other.example.org {
	respond "other"
}
SITE
}

# Switch the lex-prod target to Caddy.
caddy_setup() {
  mkdir -p "${R}/etc/caddy"
  write_caddyfile "${R}/etc/caddy/Caddyfile" lex-asturias.skycloud.es
  sed -i 's|^NGINX_SITE=.*|CADDY_SITE=/etc/caddy/Caddyfile|' "${R}/etc/claude-ops/lex-prod.conf"
}
caddyfile() { echo "${CLAUDE_OPS_ROOT}/etc/caddy/Caddyfile"; }
