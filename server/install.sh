#!/usr/bin/env bash
# claude-ops-tunnel server installer.
#
# Usage: install.sh <setup|print-env|rotate-key|status|teardown|adopt> <target>
#
# Runs as root on the production server. Per-target configuration lives in
# /etc/claude-ops/<target>.conf; secret state in /var/lib/claude-ops/<target>/.
# Every subcommand is idempotent and safe to re-run.
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMPLATES="${REPO_DIR}/templates"
VERSION_FILE="${REPO_DIR}/VERSION_WSTUNNEL"

# CLAUDE_OPS_ROOT is a path prefix used only by the test suite.
ROOT="${CLAUDE_OPS_ROOT:-}"
ETC_DIR="${ROOT}/etc/claude-ops"
STATE_BASE="${ROOT}/var/lib/claude-ops"
SYSTEMD_DIR="${ROOT}/etc/systemd/system"
SUDOERS_DIR="${ROOT}/etc/sudoers.d"
SSHD_CONFIG="${ROOT}/etc/ssh/sshd_config"
SSHD_DROPIN="${ROOT}/etc/ssh/sshd_config.d/50-claude-ops.conf"
WSTUNNEL_BIN="${ROOT}/usr/local/bin/wstunnel"
UNIT_TEMPLATE_DST="${SYSTEMD_DIR}/wstunnel@.service"
# Manual installation migrated by "adopt".
LEGACY_DIR="${ADOPT_FROM:-${ROOT}/root/claude-ops}"
LEGACY_UNIT="${SYSTEMD_DIR}/wstunnel.service"
LEGACY_SUDOERS="${SUDOERS_DIR}/claude-ops"

TS="$(date +%Y%m%d-%H%M%S)"

log() { printf '[claude-ops] %s\n' "$*" >&2; }
warn() { printf '[claude-ops] WARNING: %s\n' "$*" >&2; }
die() { printf '[claude-ops] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat >&2 <<'EOF'
Usage: install.sh <subcommand> <target>

Subcommands:
  setup       install or update everything for <target>
  print-env   print the Claude environment variables for <target>
  rotate-key  replace the SSH key of <target> and print the new variables
  status      check service, nginx/caddy block, end-to-end tunnel and key scope
  teardown    remove everything installed for <target>
  adopt       migrate a manual installation to this layout (keeps path and key)

Configuration: /etc/claude-ops/<target>.conf
EOF
  exit 2
}

require_root() {
  if [[ ${EUID} -ne 0 && -z ${ROOT} ]]; then
    die "must run as root"
  fi
}

# --- configuration -----------------------------------------------------------

# Parse KEY=value lines without sourcing the file.
load_config() {
  local target="$1" file="${ETC_DIR}/${1}.conf" line key value
  [[ -f ${file} ]] || die "missing config ${file} (see examples/)"
  DOMAIN="" NGINX_SITE="" CADDY_SITE="" CADDY_CONFIG="/etc/caddy/Caddyfile"
  OPS_USER="claude-ops" PERMISSIONS="minimal"
  APP_USER="" SERVICE_GLOB="" LOCAL_PORT="" SSH_TARGET="127.0.0.1:22"
  while IFS= read -r line || [[ -n ${line} ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z ${line} ]] && continue
    [[ ${line} == *=* ]] || die "${file}: invalid line: ${line}"
    key="${line%%=*}"
    value="${line#*=}"
    value="${value%\"}"; value="${value#\"}"
    value="${value%\'}"; value="${value#\'}"
    case "${key}" in
      DOMAIN | NGINX_SITE | CADDY_SITE | CADDY_CONFIG | OPS_USER | PERMISSIONS | APP_USER | SERVICE_GLOB | LOCAL_PORT | SSH_TARGET)
        printf -v "${key}" '%s' "${value}" ;;
      *) die "${file}: unknown key ${key}" ;;
    esac
  done <"${file}"
  validate_config "${target}"
  STATE="${STATE_BASE}/${target}"
  if [[ -n ${NGINX_SITE} ]]; then
    WEB_SERVER=nginx SITE="${NGINX_SITE}"
  else
    WEB_SERVER=caddy SITE="${CADDY_SITE}"
  fi
  SITE_PATH="${ROOT}${SITE}"
}

validate_target_name() {
  [[ $1 =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid target name '$1' (use a-z, 0-9 and -)"
}

validate_config() {
  local target="$1"
  [[ ${DOMAIN} =~ ^[A-Za-z0-9.-]+$ ]] || die "DOMAIN is missing or invalid"
  if [[ -n ${NGINX_SITE} && -n ${CADDY_SITE} ]]; then
    die "set NGINX_SITE or CADDY_SITE, not both"
  elif [[ -n ${CADDY_SITE} ]]; then
    [[ ${CADDY_SITE} == /* ]] || die "CADDY_SITE must be an absolute path"
    [[ ${CADDY_CONFIG} == /* ]] || die "CADDY_CONFIG must be an absolute path"
  else
    [[ ${NGINX_SITE} == /* ]] || die "NGINX_SITE (or CADDY_SITE) must be an absolute path"
  fi
  [[ ${OPS_USER} =~ ^[a-z_][a-z0-9_-]*$ ]] || die "OPS_USER is invalid"
  if [[ ! ${LOCAL_PORT} =~ ^[0-9]+$ ]] || ((LOCAL_PORT < 1 || LOCAL_PORT > 65535)); then
    die "LOCAL_PORT is missing or invalid"
  fi
  [[ ${SSH_TARGET} =~ ^[A-Za-z0-9.:-]+:[0-9]+$ ]] || die "SSH_TARGET must be host:port"
  case "${PERMISSIONS}" in
    root) ;;
    minimal)
      [[ ${APP_USER} =~ ^[a-z_][a-z0-9_-]*$ ]] || die "PERMISSIONS=minimal needs a valid APP_USER"
      [[ ${SERVICE_GLOB} =~ ^[A-Za-z0-9@._*-]+$ ]] || die "PERMISSIONS=minimal needs a valid SERVICE_GLOB"
      ;;
    *) die "PERMISSIONS must be minimal or root" ;;
  esac
  local other conf other_port
  for conf in "${ETC_DIR}"/*.conf; do
    [[ -f ${conf} ]] || continue
    other="$(basename "${conf}" .conf)"
    [[ ${other} == "${target}" ]] && continue
    other_port="$(config_value "${other}" LOCAL_PORT)"
    [[ ${other_port} == "${LOCAL_PORT}" ]] && die "LOCAL_PORT ${LOCAL_PORT} is already used by target ${other}"
  done
  return 0
}

# Targets installed on this server (state directory present).
installed_targets() {
  local dir
  for dir in "${STATE_BASE}"/*/; do
    [[ -d ${dir} ]] || continue
    basename "${dir}"
  done
}

config_value() { # <target> <key>
  sed -n "s/^[[:space:]]*$2=[\"']\{0,1\}\([^\"']*\).*/\1/p" "${ETC_DIR}/$1.conf" 2>/dev/null | tail -n1
}

# --- helpers -----------------------------------------------------------------

backup_file() {
  local file="$1" dir="${BACKUP_DIR:-${STATE}/backups}"
  [[ -e ${file} ]] || return 0
  mkdir -p "${dir}"
  chmod 0700 "${dir}"
  cp -p "${file}" "${dir}/$(basename "${file}").${TS}"
}

# render_template <template> KEY=value...
render_template() {
  local content pair
  content="$(<"${TEMPLATES}/$1")"
  shift
  for pair in "$@"; do
    content="${content//@${pair%%=*}@/${pair#*=}}"
  done
  printf '%s\n' "${content}"
}

# install_if_changed <src> <dst> <mode>; returns 0 if the file changed.
install_if_changed() {
  local src="$1" dst="$2" mode="$3"
  if [[ -f ${dst} ]] && cmp -s "${src}" "${dst}"; then
    rm -f "${src}"
    return 1
  fi
  mkdir -p "$(dirname "${dst}")"
  install -m "${mode}" "${src}" "${dst}"
  rm -f "${src}"
  return 0
}

port_open() { # <host> <port>
  (exec 3<>"/dev/tcp/$1/$2") 2>/dev/null
}

home_of() {
  local home
  home="$(getent passwd "$1" | cut -d: -f6)"
  [[ -n ${home} ]] || die "cannot find home of $1"
  printf '%s%s\n' "${ROOT}" "${home}"
}

tunnel_path() { tr -d '/[:space:]' <"${STATE}/tunnel-path"; }

ssh_service() {
  if systemctl cat ssh.service >/dev/null 2>&1; then echo ssh; else echo sshd; fi
}

# --- wstunnel binary ---------------------------------------------------------

read_version() {
  WSTUNNEL_VERSION="$(sed -n 's/^WSTUNNEL_VERSION=//p' "${VERSION_FILE}")"
  local arch
  case "$(uname -m)" in
    x86_64 | amd64) arch=amd64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *) die "unsupported architecture $(uname -m)" ;;
  esac
  WSTUNNEL_ARCH="${arch}"
  WSTUNNEL_SHA256="$(sed -n "s/^WSTUNNEL_SHA256_LINUX_${arch^^}=//p" "${VERSION_FILE}")"
  [[ -n ${WSTUNNEL_VERSION} && -n ${WSTUNNEL_SHA256} ]] || die "invalid ${VERSION_FILE}"
}

install_wstunnel() {
  read_version
  if [[ -x ${WSTUNNEL_BIN} ]] && "${WSTUNNEL_BIN}" --version 2>/dev/null | grep -qF "${WSTUNNEL_VERSION}"; then
    log "wstunnel ${WSTUNNEL_VERSION} already installed"
    return 0
  fi
  local tmp name url
  tmp="$(mktemp -d)"
  name="wstunnel_${WSTUNNEL_VERSION}_linux_${WSTUNNEL_ARCH}.tar.gz"
  url="https://github.com/erebe/wstunnel/releases/download/v${WSTUNNEL_VERSION}/${name}"
  log "downloading ${url}"
  if ! curl -fsSL --retry 3 -o "${tmp}/${name}" "${url}"; then
    rm -rf "${tmp}"
    die "download failed"
  fi
  if ! (cd "${tmp}" && printf '%s  %s\n' "${WSTUNNEL_SHA256}" "${name}" | sha256sum -c --quiet - >/dev/null 2>&1); then
    rm -rf "${tmp}"
    die "sha256 mismatch for ${name}"
  fi
  tar -xzf "${tmp}/${name}" -C "${tmp}" wstunnel
  mkdir -p "$(dirname "${WSTUNNEL_BIN}")"
  install -m 0755 "${tmp}/wstunnel" "${WSTUNNEL_BIN}"
  rm -rf "${tmp}"
  log "installed wstunnel ${WSTUNNEL_VERSION} in ${WSTUNNEL_BIN}"
}

# --- state -------------------------------------------------------------------

ensure_state() {
  mkdir -p "${STATE}"
  chmod 0700 "${STATE_BASE}" "${STATE}"
  if [[ ! -s ${STATE}/tunnel-path ]]; then
    openssl rand -hex 24 >"${STATE}/tunnel-path"
    log "generated new tunnel path"
  fi
  chmod 0600 "${STATE}/tunnel-path"
  local tmp
  tmp="$(mktemp)"
  {
    echo "# Managed by claude-ops-tunnel. Read by wstunnel@$(basename "${STATE}").service."
    echo "WSTUNNEL_RESTRICT_HTTP_UPGRADE_PATH_PREFIX=$(tunnel_path)"
    echo "LOCAL_PORT=${LOCAL_PORT}"
    echo "SSH_TARGET=${SSH_TARGET}"
  } >"${tmp}"
  SERVICE_CHANGED=0
  if install_if_changed "${tmp}" "${STATE}/wstunnel.env" 0600; then SERVICE_CHANGED=1; fi
}

ensure_key() {
  if [[ ! -s ${STATE}/key ]]; then
    ssh-keygen -q -t ed25519 -N '' -C "claude-ops:${TARGET}" -f "${STATE}/key" </dev/null
    log "generated new SSH key"
  fi
  chmod 0600 "${STATE}/key"
  ssh-keygen -y -f "${STATE}/key" | awk -v c="claude-ops:${TARGET}" '{print $1, $2, c}' >"${STATE}/key.pub"
}

# --- system user -------------------------------------------------------------

ensure_user() {
  if ! getent passwd "${OPS_USER}" >/dev/null; then
    adduser --disabled-password --gecos "claude-ops" "${OPS_USER}" >/dev/null
    log "created user ${OPS_USER}"
  fi
  usermod -aG adm,systemd-journal "${OPS_USER}"
}

authorized_keys_file() { printf '%s/.ssh/authorized_keys\n' "$(home_of "${OPS_USER}")"; }

ensure_authorized_key() {
  local file dir blob line tmp
  file="$(authorized_keys_file)"
  dir="$(dirname "${file}")"
  mkdir -p "${dir}"
  touch "${file}"
  blob="$(awk '{print $2}' "${STATE}/key.pub")"
  line="from=\"127.0.0.1,::1\" $(cat "${STATE}/key.pub")"
  tmp="$(mktemp)"
  # Drop this target's previous line and any other line with the same key.
  awk -v c="claude-ops:${TARGET}" -v b="${blob}" \
    '!($NF == c) && index($0, " " b) == 0 { print }' "${file}" >"${tmp}"
  printf '%s\n' "${line}" >>"${tmp}"
  if ! cmp -s "${tmp}" "${file}"; then
    backup_file "${file}"
    cat "${tmp}" >"${file}"
    log "updated ${file}"
  fi
  rm -f "${tmp}"
  chmod 0700 "${dir}"
  chmod 0600 "${file}"
  chown -R "${OPS_USER}:" "${dir}"
}

remove_authorized_key() {
  local file tmp
  getent passwd "${OPS_USER}" >/dev/null || return 0
  file="$(authorized_keys_file)"
  [[ -f ${file} ]] || return 0
  tmp="$(mktemp)"
  awk -v c="claude-ops:${TARGET}" '$NF != c { print }' "${file}" >"${tmp}"
  if ! cmp -s "${tmp}" "${file}"; then
    cat "${tmp}" >"${file}"
    log "removed key of ${TARGET} from ${file}"
  fi
  rm -f "${tmp}"
}

# --- sudoers -----------------------------------------------------------------

sudoers_file() { printf '%s/claude-ops-%s\n' "${SUDOERS_DIR}" "${TARGET}"; }

ensure_sudoers() {
  local tmp dst
  dst="$(sudoers_file)"
  tmp="$(mktemp)"
  render_template "sudoers-${PERMISSIONS}" "TARGET=${TARGET}" "OPS_USER=${OPS_USER}" \
    "APP_USER=${APP_USER}" "SERVICE_GLOB=${SERVICE_GLOB}" >"${tmp}"
  visudo -cf "${tmp}" >/dev/null || { rm -f "${tmp}"; die "sudoers validation failed"; }
  if install_if_changed "${tmp}" "${dst}" 0440; then
    log "installed ${dst} (PERMISSIONS=${PERMISSIONS})"
  fi
}

# --- sshd --------------------------------------------------------------------

# Write the drop-in for every OPS_USER of the installed targets.
ensure_sshd() {
  local users=() user t tmp effective others groups allow=""
  for t in $(installed_targets) "${TARGET:-}"; do
    [[ -n ${t} && -f ${ETC_DIR}/${t}.conf ]] || continue
    user="$(config_value "${t}" OPS_USER)"
    user="${user:-claude-ops}"
    [[ " ${users[*]} " == *" ${user} "* ]] || users+=("${user}")
  done
  if ((${#users[@]} == 0)); then
    remove_sshd_dropin
    return 0
  fi
  if [[ -f ${SSHD_CONFIG} ]] && ! grep -Eq '^[[:space:]]*Include[[:space:]].*sshd_config\.d' "${SSHD_CONFIG}"; then
    warn "${SSHD_CONFIG} does not include sshd_config.d; the drop-in will be ignored"
  fi
  # Respect existing AllowUsers/AllowGroups: only extend them when they are set.
  effective="$(sshd -T 2>/dev/null || true)"
  others="$(awk '$1 == "allowusers" { print $2 }' <<<"${effective}" | grep -vxF -f <(printf '%s\n' "${users[@]}") || true)"
  if [[ -n ${others} ]]; then
    allow+="AllowUsers ${users[*]}"$'\n'
  fi
  groups="$(awk '$1 == "allowgroups" { print $2 }' <<<"${effective}" | grep -vxF -f <(printf '%s\n' "${users[@]}") || true)"
  if [[ -n ${groups} ]]; then
    allow+="AllowGroups ${users[*]}"$'\n'
  fi
  tmp="$(mktemp)"
  render_template sshd-match.conf "ALLOW_LINES=${allow}" \
    "OPS_USERS=$(IFS=,; printf '%s' "${users[*]}")" >"${tmp}"
  if [[ -f ${SSHD_DROPIN} ]] && cmp -s "${tmp}" "${SSHD_DROPIN}"; then
    rm -f "${tmp}"
    return 0
  fi
  local had_old=0
  if [[ -f ${SSHD_DROPIN} ]]; then
    had_old=1
    backup_file "${SSHD_DROPIN}"
    cp -p "${SSHD_DROPIN}" "${tmp}.old"
  fi
  install_if_changed "${tmp}" "${SSHD_DROPIN}" 0644 || true
  if ! sshd -t; then
    if ((had_old)); then mv "${tmp}.old" "${SSHD_DROPIN}"; else rm -f "${SSHD_DROPIN}"; fi
    die "sshd -t failed; previous drop-in restored"
  fi
  rm -f "${tmp}.old"
  systemctl try-reload-or-restart "$(ssh_service)"
  log "installed ${SSHD_DROPIN}"
}

remove_sshd_dropin() {
  [[ -f ${SSHD_DROPIN} ]] || return 0
  rm -f "${SSHD_DROPIN}"
  sshd -t || warn "sshd -t failed after removing the drop-in"
  systemctl try-reload-or-restart "$(ssh_service)"
  log "removed ${SSHD_DROPIN}"
}

# --- known host --------------------------------------------------------------

ensure_known_host() {
  [[ -s ${STATE}/known_host ]] && return 0
  local host="${SSH_TARGET%:*}" port="${SSH_TARGET##*:}" line
  line="$(ssh-keyscan -T 5 -t ed25519 -p "${port}" "${host}" 2>/dev/null | awk '!/^#/ && NF >= 3 { print $2, $3; exit }')"
  [[ -n ${line} ]] || die "ssh-keyscan ${host}:${port} returned no ed25519 key"
  printf '%s %s\n' "${TARGET}" "${line}" >"${STATE}/known_host"
  chmod 0600 "${STATE}/known_host"
}

# --- systemd -----------------------------------------------------------------

unit_name() { printf 'wstunnel@%s.service\n' "${TARGET}"; }

install_unit_template() {
  local tmp
  tmp="$(mktemp)"
  cp "${TEMPLATES}/wstunnel@.service" "${tmp}"
  if install_if_changed "${tmp}" "${UNIT_TEMPLATE_DST}" 0644; then
    SERVICE_CHANGED=1
    systemctl daemon-reload
  fi
}

ensure_service() {
  install_unit_template
  systemctl enable "$(unit_name)" >/dev/null 2>&1
  if ((SERVICE_CHANGED)); then
    systemctl restart "$(unit_name)"
  else
    systemctl start "$(unit_name)"
  fi
  systemctl is-active --quiet "$(unit_name)" || die "$(unit_name) is not active (journalctl -u $(unit_name))"
  log "$(unit_name) active on 127.0.0.1:${LOCAL_PORT}"
}

# --- nginx -------------------------------------------------------------------

# Rewrites the site so it contains exactly one marked block for the target.
# Order: replace the marked block; else replace an unmarked "location /<path>/";
# else insert before the first location of the 443 server for DOMAIN.
# shellcheck disable=SC2016 # awk program, not shell
NGINX_AWK='
function braces(s,   t, o, c) {
  sub(/#.*/, "", s); t = s
  o = gsub(/\{/, "", t); t = s; c = gsub(/\}/, "", t)
  return o - c
}
FNR == NR { block[++nb] = $0; next }
{ line[++n] = $0 }
END {
  begin = "# BEGIN claude-ops " target; end_ = "# END claude-ops " target
  s = 0; e = 0
  for (i = 1; i <= n; i++) {
    l = line[i]; gsub(/^[ \t]+|[ \t]+$/, "", l)
    if (l == begin) s = i
    if (s && !e && i >= s && l == end_) e = i
  }
  if (s && !e) { print "unterminated marker block" > "/dev/stderr"; exit 3 }
  if (!s && path != "") {
    for (i = 1; i <= n; i++) {
      l = line[i]; sub(/#.*/, "", l)
      if (l ~ ("^[ \t]*location[ \t]+(=[ \t]*)?/" path "/?[ \t]*\\{")) {
        d = 0
        for (j = i; j <= n; j++) { d += braces(line[j]); if (d <= 0) break }
        s = i; e = j; break
      }
    }
  }
  if (!s) {
    # Locate the server block listening on 443 for DOMAIN.
    depth = 0; cur = 0; ns = 0
    for (i = 1; i <= n; i++) {
      l = line[i]; sub(/#.*/, "", l)
      if (depth == 0 && l ~ /^[ \t]*server[ \t]*(\{|$)/) { cur = ++ns; sst[cur] = i }
      if (cur && depth >= 1) {
        if (l ~ /^[ \t]*listen[ \t].*443/) ssl[cur] = 1
        if (l ~ /^[ \t]*server_name[ \t]/) {
          m = " " l " "; gsub(/[;\t]/, " ", m)
          if (index(m, " " domain " ")) dom[cur] = 1
        }
        if (depth == 1 && !floc[cur] && l ~ /^[ \t]*location[ \t]/) floc[cur] = i
      }
      depth += braces(line[i])
      if (cur && depth == 0) { send[cur] = i; cur = 0 }
    }
    pick = 0; cnt = 0; only = 0
    for (k = 1; k <= ns; k++) {
      if (ssl[k] && dom[k] && !pick) pick = k
      if (ssl[k]) { cnt++; only = k }
    }
    if (!pick && cnt == 1) pick = only
    if (!pick) { print "no server block listening on 443 for " domain > "/dev/stderr"; exit 4 }
    at = floc[pick] ? floc[pick] : send[pick]
    for (i = 1; i < at; i++) print line[i]
    for (b = 1; b <= nb; b++) print block[b]
    for (i = at; i <= n; i++) print line[i]
    exit 0
  }
  for (i = 1; i < s; i++) print line[i]
  for (b = 1; b <= nb; b++) print block[b]
  for (i = e + 1; i <= n; i++) print line[i]
}'

# Removes the marked block of the target (nginx and caddy).
# shellcheck disable=SC2016 # awk program, not shell
SITE_REMOVE_AWK='
{ l = $0; gsub(/^[ \t]+|[ \t]+$/, "", l) }
l == "# BEGIN claude-ops " target { skip = 1; next }
skip && l == "# END claude-ops " target { skip = 0; next }
!skip { print }'

# --- caddy -------------------------------------------------------------------

# Rewrites the site file so it contains exactly one marked block for the target.
# Order: replace the marked block; else replace an unmarked directive (line or
# block) for "/<path>/"; else insert right after the opening line of the site
# block whose addresses include DOMAIN. Caddy sorts directives itself, so the
# position inside the site block does not matter.
# shellcheck disable=SC2016 # awk program, not shell
CADDY_AWK='
function strip(s) { sub(/(^|[ \t])#.*/, "", s); return s }
function braces(s,   t, o, c) {
  s = strip(s); t = s
  o = gsub(/\{/, "", t); t = s; c = gsub(/\}/, "", t)
  return o - c
}
function has_domain(l,   n, a, k, tok) {
  sub(/\{[ \t]*$/, "", l)
  n = split(l, a, /[ \t,]+/)
  for (k = 1; k <= n; k++) {
    tok = a[k]
    if (tok == "" || tok ~ /^http:\/\//) continue
    sub(/^https:\/\//, "", tok); sub(/\/.*$/, "", tok); sub(/:443$/, "", tok)
    if (tok == domain) return 1
  }
  return 0
}
FNR == NR { block[++nb] = $0; next }
{ line[++n] = $0 }
END {
  begin = "# BEGIN claude-ops " target; end_ = "# END claude-ops " target
  s = 0; e = 0
  for (i = 1; i <= n; i++) {
    l = line[i]; gsub(/^[ \t]+|[ \t]+$/, "", l)
    if (l == begin) s = i
    if (s && !e && i >= s && l == end_) e = i
  }
  if (s && !e) { print "unterminated marker block" > "/dev/stderr"; exit 3 }
  if (!s && path != "") {
    for (i = 1; i <= n; i++) {
      if (index(strip(line[i]), "/" path "/")) {
        d = 0
        for (j = i; j <= n; j++) { d += braces(line[j]); if (d <= 0) break }
        s = i; e = j; break
      }
    }
  }
  if (!s) {
    depth = 0; at = 0
    for (i = 1; i <= n && !at; i++) {
      l = strip(line[i]); gsub(/^[ \t]+|[ \t]+$/, "", l)
      if (depth == 0 && l ~ /\{$/ && l != "{" && l !~ /^\(/ && has_domain(l)) at = i
      depth += braces(line[i])
    }
    if (!at) { print "no site block for " domain " (addresses must be followed by {)" > "/dev/stderr"; exit 4 }
    for (i = 1; i <= at; i++) print line[i]
    for (b = 1; b <= nb; b++) print block[b]
    for (i = at + 1; i <= n; i++) print line[i]
    exit 0
  }
  for (i = 1; i < s; i++) print line[i]
  for (b = 1; b <= nb; b++) print block[b]
  for (i = e + 1; i <= n; i++) print line[i]
}'

# Caddy 2.8 renamed skip_log to log_skip.
caddy_log_skip() {
  local minor
  minor="$(caddy version 2>/dev/null | sed -n 's/^v\{0,1\}2\.\([0-9]*\)\..*/\1/p')"
  if [[ -n ${minor} ]] && ((minor < 8)); then echo skip_log; else echo log_skip; fi
}

# --- web server (nginx or caddy) ---------------------------------------------

# check_site: validate the full web server configuration.
check_site() {
  case "${WEB_SERVER}" in
    nginx) nginx -t ;;
    caddy) caddy validate --config "${CADDY_CONFIG}" --adapter caddyfile ;;
  esac
}

check_site_label() {
  if [[ ${WEB_SERVER} == nginx ]]; then echo "nginx -t"; else echo "caddy validate"; fi
}

# apply_site <new-content-file>: backup, validate, reload or restore.
apply_site() {
  local new="$1" old
  if cmp -s "${new}" "${SITE_PATH}"; then
    rm -f "${new}"
    return 1
  fi
  backup_file "${SITE_PATH}"
  old="$(mktemp)"
  cp -p "${SITE_PATH}" "${old}"
  cat "${new}" >"${SITE_PATH}"
  rm -f "${new}"
  local out
  if ! out="$(check_site 2>&1)"; then
    printf '%s\n' "${out}" >&2
    cat "${old}" >"${SITE_PATH}"
    rm -f "${old}"
    die "$(check_site_label) failed; ${SITE} restored"
  fi
  rm -f "${old}"
  systemctl reload "${WEB_SERVER}"
  return 0
}

ensure_site() {
  [[ -f ${SITE_PATH} ]] || die "${WEB_SERVER^^}_SITE ${SITE} does not exist"
  local block new program
  block="$(mktemp)"
  new="$(mktemp)"
  if [[ ${WEB_SERVER} == nginx ]]; then
    program="${NGINX_AWK}"
    render_template nginx-location.conf "TARGET=${TARGET}" "TUNNEL_PATH=$(tunnel_path)" \
      "LOCAL_PORT=${LOCAL_PORT}" >"${block}"
  else
    program="${CADDY_AWK}"
    render_template caddy-handle.caddy "TARGET=${TARGET}" "TUNNEL_PATH=$(tunnel_path)" \
      "LOCAL_PORT=${LOCAL_PORT}" "LOG_SKIP=$(caddy_log_skip)" >"${block}"
  fi
  awk -v target="${TARGET}" -v path="$(tunnel_path)" -v domain="${DOMAIN}" \
    "${program}" "${block}" "${SITE_PATH}" >"${new}" ||
    { rm -f "${block}" "${new}"; die "cannot place the ${WEB_SERVER} block in ${SITE}"; }
  rm -f "${block}"
  if apply_site "${new}"; then
    log "${WEB_SERVER} block for ${TARGET} installed in ${SITE}"
  fi
}

remove_site() {
  [[ -f ${SITE_PATH} ]] || return 0
  local new
  new="$(mktemp)"
  awk -v target="${TARGET}" "${SITE_REMOVE_AWK}" "${SITE_PATH}" >"${new}"
  if apply_site "${new}"; then
    log "${WEB_SERVER} block for ${TARGET} removed from ${SITE}"
  fi
}

# site_has_block: the marked block for the target routes the tunnel path.
site_has_block() {
  local path="$1" route
  [[ -f ${SITE_PATH} && -n ${path} ]] || return 1
  grep -q "# BEGIN claude-ops ${TARGET}\$" "${SITE_PATH}" || return 1
  if [[ ${WEB_SERVER} == nginx ]]; then route="location /${path}/"; else route="handle /${path}/*"; fi
  grep -qF "${route}" "${SITE_PATH}"
}

# --- subcommands -------------------------------------------------------------

cmd_setup() {
  if [[ -f ${LEGACY_UNIT} ]]; then
    die "manual install found (${LEGACY_UNIT}); migrate it with: $0 adopt ${TARGET}"
  fi
  install_wstunnel
  ensure_state
  ensure_user
  ensure_key
  ensure_authorized_key
  ensure_sudoers
  ensure_sshd
  ensure_known_host
  ensure_service
  ensure_site
  log "setup of ${TARGET} done. Next: $0 print-env ${TARGET}"
}

env_prefix() { printf 'OPS_%s' "$(tr 'a-z-' 'A-Z_' <<<"${TARGET}")"; }

cmd_print_env() {
  [[ -s ${STATE}/key && -s ${STATE}/tunnel-path && -s ${STATE}/known_host ]] ||
    die "${TARGET} is not set up (run setup first)"
  local p
  p="$(env_prefix)"
  {
    echo "# Claude environment variables for target ${TARGET}."
    echo "# These lines are secrets: anyone with them can SSH into this server."
    echo "# If OPS_TARGETS already lists other targets, append ${TARGET} to it (comma-separated)."
  } >&2
  echo "OPS_TARGETS=${TARGET}"
  echo "${p}_URL=wss://${DOMAIN}"
  echo "${p}_PATH=$(tunnel_path)"
  echo "${p}_KEY_B64=$(base64 -w0 <"${STATE}/key")"
  echo "${p}_KNOWN_HOST=$(cat "${STATE}/known_host")"
  echo "${p}_USER=${OPS_USER}"
  echo "${p}_SSH_TARGET=${SSH_TARGET}"
}

cmd_rotate_key() {
  [[ -s ${STATE}/key ]] || die "${TARGET} is not set up (run setup first)"
  backup_file "${STATE}/key"
  backup_file "${STATE}/key.pub"
  rm -f "${STATE}/key" "${STATE}/key.pub"
  ensure_key
  ensure_authorized_key
  log "key of ${TARGET} rotated; the old key no longer works"
  cmd_print_env
}

# status helpers
STATUS_FAIL=0
ok() { printf '[ok]   %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*"; STATUS_FAIL=1; }

free_port() {
  local p
  for p in $(seq 42201 42299); do
    port_open 127.0.0.1 "${p}" || { echo "${p}"; return 0; }
  done
  return 1
}

# tunnel_ssh <server-url> <path>: open a local wstunnel client and run "ssh true".
tunnel_ssh() {
  local url="$1" path="$2" port pid rc=1
  port="$(free_port)" || return 1
  WSTUNNEL_HTTP_UPGRADE_PATH_PREFIX="${path}" RUST_LOG=error \
    "${WSTUNNEL_BIN}" client --tls-verify-certificate \
    -L "tcp://127.0.0.1:${port}:${SSH_TARGET}" "${url}" >/dev/null 2>&1 &
  pid=$!
  for _ in $(seq 1 20); do
    port_open 127.0.0.1 "${port}" && break
    sleep 0.25
  done
  if timeout 20 ssh -F /dev/null -i "${STATE}/key" -p "${port}" \
    -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=10 \
    -o HostKeyAlias="${TARGET}" -o UserKnownHostsFile="${STATE}/known_host" \
    -o StrictHostKeyChecking=yes "${OPS_USER}@127.0.0.1" true </dev/null >/dev/null 2>&1; then
    rc=0
  fi
  kill "${pid}" 2>/dev/null || true
  wait "${pid}" 2>/dev/null || true
  return "${rc}"
}

public_ip() {
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }'
}

cmd_status() {
  local unit listeners bad path ipaddr sport="${SSH_TARGET##*:}"
  unit="$(unit_name)"
  if systemctl is-active --quiet "${unit}"; then ok "${unit} active"; else fail "${unit} not active"; fi

  listeners="$(ss -Hltn "sport = :${LOCAL_PORT}" 2>/dev/null | awk '{ print $4 }')"
  bad="$(grep -vE "^127\.0\.0\.1:${LOCAL_PORT}$" <<<"${listeners}" | grep -v '^$' || true)"
  if [[ -z ${listeners} ]]; then
    fail "nothing listens on port ${LOCAL_PORT}"
  elif [[ -n ${bad} ]]; then
    fail "port ${LOCAL_PORT} also listens on: ${bad//$'\n'/ }"
  else
    ok "port ${LOCAL_PORT} listens only on 127.0.0.1"
  fi

  path="$(tunnel_path 2>/dev/null || true)"
  if site_has_block "${path}"; then
    ok "${WEB_SERVER} block present in ${SITE}"
  else
    fail "${WEB_SERVER} block missing in ${SITE}"
  fi

  if [[ -n ${path} && -s ${STATE}/key ]] && tunnel_ssh "wss://${DOMAIN}:443" "${path}"; then
    ok "end-to-end: ssh through wss://${DOMAIN} works"
  else
    fail "end-to-end: ssh through wss://${DOMAIN} failed"
  fi

  if tunnel_ssh "ws://127.0.0.1:${LOCAL_PORT}" "wrong-$(openssl rand -hex 8)"; then
    fail "wstunnel accepts a wrong upgrade path"
  else
    ok "wstunnel rejects a wrong upgrade path"
  fi

  ipaddr="$(public_ip)"
  if [[ -z ${ipaddr} ]]; then
    fail "cannot find the public address to test the key scope"
  elif timeout 20 ssh -F /dev/null -i "${STATE}/key" -p "${sport}" -o BatchMode=yes \
    -o IdentitiesOnly=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null "${OPS_USER}@${ipaddr}" true </dev/null >/dev/null 2>&1; then
    fail "the key is accepted on ${ipaddr}:${sport} (from= restriction not working)"
  else
    ok "the key is rejected on ${ipaddr}:${sport}"
  fi
  return "${STATUS_FAIL}"
}

cmd_teardown() {
  local unit
  unit="$(unit_name)"
  # The state directory is deleted; keep config backups outside it.
  BACKUP_DIR="${STATE_BASE}/.removed/${TARGET}-${TS}"
  systemctl disable --now "${unit}" >/dev/null 2>&1 || true
  remove_site
  remove_authorized_key
  rm -f "$(sudoers_file)"
  rm -rf "${STATE}"
  log "removed ${TARGET} (config ${ETC_DIR}/${TARGET}.conf kept)"

  local t still_used=0
  for t in $(installed_targets); do
    [[ "$(config_value "${t}" OPS_USER)" == "${OPS_USER}" ]] && still_used=1
  done
  if ((!still_used)) && getent passwd "${OPS_USER}" >/dev/null; then
    if userdel -r "${OPS_USER}" 2>/dev/null; then
      log "removed user ${OPS_USER}"
    else
      warn "could not remove user ${OPS_USER} (logged in?); remove it with: userdel -r ${OPS_USER}"
    fi
  fi
  TARGET="" ensure_sshd
  if [[ -z "$(installed_targets)" ]]; then
    rm -f "${UNIT_TEMPLATE_DST}" "${WSTUNNEL_BIN}"
    systemctl daemon-reload
    log "no targets left: removed unit template and wstunnel binary"
  fi
}

# Import ${LEGACY_DIR} (manual install) into ${STATE}, keeping path and key.
adopt_import_state() {
  [[ -s ${LEGACY_DIR}/tunnel-path ]] || die "${LEGACY_DIR}/tunnel-path not found (set ADOPT_FROM)"
  [[ -s ${LEGACY_DIR}/claude-ops-key ]] || die "${LEGACY_DIR}/claude-ops-key not found (set ADOPT_FROM)"
  mkdir -p "${STATE}"
  chmod 0700 "${STATE_BASE}" "${STATE}"
  tr -d '/[:space:]' <"${LEGACY_DIR}/tunnel-path" >"${STATE}/tunnel-path"
  echo >>"${STATE}/tunnel-path"
  install -m 0600 "${LEGACY_DIR}/claude-ops-key" "${STATE}/key"
  if [[ -s ${LEGACY_DIR}/known_host ]]; then
    awk -v t="${TARGET}" '!/^#/ && NF >= 3 { print t, $2, $3; exit }' "${LEGACY_DIR}/known_host" >"${STATE}/known_host"
    chmod 0600 "${STATE}/known_host"
  fi
  log "imported tunnel path and key from ${LEGACY_DIR}"
}

adopt_switch_service() {
  install_unit_template
  systemctl enable "$(unit_name)" >/dev/null 2>&1
  if [[ -f ${LEGACY_UNIT} ]]; then
    log "stopping legacy wstunnel.service (open tunnel sessions will drop)"
    systemctl stop wstunnel.service || true
    if ! systemctl restart "$(unit_name)" || ! systemctl is-active --quiet "$(unit_name)"; then
      systemctl stop "$(unit_name)" || true
      systemctl start wstunnel.service || true
      die "$(unit_name) failed to start; legacy wstunnel.service restarted"
    fi
    systemctl disable wstunnel.service >/dev/null 2>&1 || true
    backup_file "${LEGACY_UNIT}"
    rm -f "${LEGACY_UNIT}"
    systemctl daemon-reload
    log "legacy wstunnel.service replaced by $(unit_name)"
  else
    SERVICE_CHANGED=1
    ensure_service
  fi
}

cmd_adopt() {
  if [[ -s ${STATE}/key ]]; then
    log "${TARGET} already has state in ${STATE}; running setup only"
  else
    adopt_import_state
  fi
  install_wstunnel
  ensure_state
  ensure_user
  ensure_key
  ensure_authorized_key
  ensure_sudoers
  if [[ -f ${LEGACY_SUDOERS} ]]; then
    backup_file "${LEGACY_SUDOERS}"
    rm -f "${LEGACY_SUDOERS}"
    log "removed legacy ${LEGACY_SUDOERS} (now $(sudoers_file))"
  fi
  ensure_sshd
  ensure_known_host
  adopt_switch_service
  ensure_site
  if [[ -d ${LEGACY_DIR} ]]; then
    mkdir -p "${STATE}/backups"
    mv "${LEGACY_DIR}" "${STATE}/backups/legacy-${TS}"
    log "moved ${LEGACY_DIR} to ${STATE}/backups/legacy-${TS}"
  fi
  log "adopt of ${TARGET} done. Running status:"
  cmd_status || warn "status reported failures"
  warn "the adopted key may have been exposed; run: $0 rotate-key ${TARGET}"
}

main() {
  [[ $# -eq 2 ]] || usage
  local cmd="$1"
  TARGET="$2"
  validate_target_name "${TARGET}"
  require_root
  load_config "${TARGET}"
  case "${cmd}" in
    setup) cmd_setup ;;
    print-env) cmd_print_env ;;
    rotate-key) cmd_rotate_key ;;
    status) cmd_status ;;
    teardown) cmd_teardown ;;
    adopt) cmd_adopt ;;
    *) usage ;;
  esac
}

main "$@"
