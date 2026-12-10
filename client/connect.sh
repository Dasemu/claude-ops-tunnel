#!/usr/bin/env bash
# claude-ops-tunnel client: opens SSH-over-WebSocket tunnels from a Claude
# cloud session to the servers listed in OPS_TARGETS.
#
# Meant for a SessionStart hook (the environment setup script cannot read the
# environment variables):
#   curl -fsSL https://raw.githubusercontent.com/dasemu/claude-ops-tunnel/<tag>/client/connect.sh | bash
#
# Options:
#   --install-only   only install wstunnel (usable from the setup script)
#
# Without OPS_TARGETS it does nothing and exits 0. It never fails the session:
# problems are reported as warnings. It never prints keys or tunnel paths.
set -uo pipefail
umask 077

# Keep in sync with VERSION_WSTUNNEL (checked by tests/version.bats).
WSTUNNEL_VERSION=11.1.0
WSTUNNEL_SHA256_LINUX_AMD64=512edf4e7bb64fc133522220123514868fae75b5bae4124b53e396787276aa23
WSTUNNEL_SHA256_LINUX_ARM64=148895f957a68be39e2b65d28c5f2065b9c58c4a0cfd48c560b2b3267f398464

OPS_DIR="${HOME}/.ssh/claude-ops"
BIN_DIR="${OPS_BIN_DIR:-${HOME}/.local/bin}"
FIRST_PORT="${OPS_FIRST_PORT:-2201}"
READY_TIMEOUT="${OPS_READY_TIMEOUT:-10}"
# Set OPS_CHECK=0 to skip the "ssh <target> true" test at the end.
CHECK="${OPS_CHECK:-1}"
SSH_CONFIG="${HOME}/.ssh/config"
KNOWN_HOSTS="${HOME}/.ssh/known_hosts"
WSTUNNEL=""

log() { printf '[claude-ops] %s\n' "$*" >&2; }
warn() { printf '[claude-ops] WARNING: %s\n' "$*" >&2; }

port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

has_version() { "$1" --version 2>/dev/null | grep -qF "${WSTUNNEL_VERSION}"; }

install_wstunnel() {
  local candidate
  for candidate in "${BIN_DIR}/wstunnel" "$(command -v wstunnel 2>/dev/null)"; do
    if [[ -n ${candidate} && -x ${candidate} ]] && has_version "${candidate}"; then
      WSTUNNEL="${candidate}"
      return 0
    fi
  done
  local arch sha name tmp rc=0
  case "$(uname -m)" in
    x86_64 | amd64) arch=amd64 sha="${WSTUNNEL_SHA256_LINUX_AMD64}" ;;
    aarch64 | arm64) arch=arm64 sha="${WSTUNNEL_SHA256_LINUX_ARM64}" ;;
    *) warn "unsupported architecture $(uname -m)"; return 1 ;;
  esac
  name="wstunnel_${WSTUNNEL_VERSION}_linux_${arch}.tar.gz"
  tmp="$(mktemp -d)"
  if ! curl -fsSL --retry 3 -o "${tmp}/${name}" \
    "https://github.com/erebe/wstunnel/releases/download/v${WSTUNNEL_VERSION}/${name}"; then
    warn "cannot download ${name}"
    rc=1
  elif ! (cd "${tmp}" && printf '%s  %s\n' "${sha}" "${name}" | sha256sum -c --quiet - >/dev/null 2>&1); then
    warn "sha256 mismatch for ${name}; not installing"
    rc=1
  elif ! tar -xzf "${tmp}/${name}" -C "${tmp}" wstunnel; then
    warn "cannot extract ${name}"
    rc=1
  else
    mkdir -p "${BIN_DIR}"
    install -m 0755 "${tmp}/wstunnel" "${BIN_DIR}/wstunnel"
    WSTUNNEL="${BIN_DIR}/wstunnel"
    log "installed wstunnel ${WSTUNNEL_VERSION} in ${BIN_DIR}"
  fi
  rm -rf "${tmp}"
  return "${rc}"
}

# Stop supervisors started by a previous run.
stop_previous() {
  local pidfile pid
  for pidfile in "${OPS_DIR}"/*.pid; do
    [[ -f ${pidfile} ]] || continue
    pid="$(cat "${pidfile}")"
    if [[ ${pid} =~ ^[0-9]+$ ]] && grep -qa claude-ops-supervisor "/proc/${pid}/cmdline" 2>/dev/null; then
      kill -TERM -- "-${pid}" 2>/dev/null || kill -TERM "${pid}" 2>/dev/null || true
    fi
    rm -f "${pidfile}"
  done
}

next_free_port() {
  local p="$1"
  while port_open "${p}"; do p=$((p + 1)); done
  echo "${p}"
}

# Echo the variable OPS_<T>_<name>.
target_var() {
  local name="OPS_${2}_${3}"
  printf '%s' "${!name:-}"
}

PROXY="${HTTPS_PROXY:-${https_proxy:-}}"

# start_tunnel <target> <port> <ssh_target> <url> <path>
start_tunnel() {
  local t="$1" port="$2" ssh_target="$3" url="$4" path="$5" args=()
  args=(client --tls-verify-certificate -L "tcp://127.0.0.1:${port}:${ssh_target}")
  [[ -n ${PROXY} ]] && args+=(--http-proxy "${PROXY}")
  args+=("${url}")
  : >"${OPS_DIR}/${t}.log"
  # The path goes through the environment, never through argv.
  WSTUNNEL_HTTP_UPGRADE_PATH_PREFIX="${path}" RUST_LOG=warn \
    setsid bash -c 'while :; do "$@"; sleep 3; done' claude-ops-supervisor \
    "${WSTUNNEL}" "${args[@]}" >>"${OPS_DIR}/${t}.log" 2>&1 </dev/null &
  echo "$!" >"${OPS_DIR}/${t}.pid"
}

# setup_target <target> <port>; sets the globals used by write_ssh_config.
setup_target() {
  local t="$1" port="$2" T url path key_b64 known user ssh_target rest fields
  T="$(tr 'a-z-' 'A-Z_' <<<"${t}")"
  url="$(target_var "${t}" "${T}" URL)"
  path="$(target_var "${t}" "${T}" PATH)"
  key_b64="$(target_var "${t}" "${T}" KEY_B64)"
  known="$(target_var "${t}" "${T}" KNOWN_HOST)"
  user="$(target_var "${t}" "${T}" USER)"
  user="${user:-claude-ops}"
  ssh_target="$(target_var "${t}" "${T}" SSH_TARGET)"
  ssh_target="${ssh_target:-127.0.0.1:22}"
  local missing=()
  [[ -n ${url} ]] || missing+=("OPS_${T}_URL")
  [[ -n ${path} ]] || missing+=("OPS_${T}_PATH")
  [[ -n ${key_b64} ]] || missing+=("OPS_${T}_KEY_B64")
  [[ -n ${known} ]] || missing+=("OPS_${T}_KNOWN_HOST")
  if ((${#missing[@]})); then
    warn "${t}: missing ${missing[*]}; skipped"
    return 1
  fi
  [[ ${url} == wss://* ]] || { warn "${t}: OPS_${T}_URL must start with wss://; skipped"; return 1; }
  rest="${url#wss://}"
  rest="${rest%%/*}"
  [[ ${rest} == *:* ]] || url="wss://${rest}:443"

  if ! printf '%s' "${key_b64}" | base64 -d >"${OPS_DIR}/${t}.key" 2>/dev/null; then
    warn "${t}: OPS_${T}_KEY_B64 is not valid base64; skipped"
    rm -f "${OPS_DIR}/${t}.key"
    return 1
  fi
  chmod 0600 "${OPS_DIR}/${t}.key"

  # known_hosts entry under the HostKeyAlias (the target name).
  read -r -a fields <<<"${known}"
  if ((${#fields[@]} < 3)); then
    warn "${t}: OPS_${T}_KNOWN_HOST must be '<alias> <type> <key>'; skipped"
    return 1
  fi
  touch "${KNOWN_HOSTS}"
  local tmp
  tmp="$(mktemp)"
  awk -v t="${t}" '$1 != t { print }' "${KNOWN_HOSTS}" >"${tmp}"
  printf '%s %s %s\n' "${t}" "${fields[1]}" "${fields[2]}" >>"${tmp}"
  cat "${tmp}" >"${KNOWN_HOSTS}"
  rm -f "${tmp}"

  start_tunnel "${t}" "${port}" "${ssh_target}" "${url}" "${path}"
  HOSTS+=("${t}")
  PORTS+=("${port}")
  USERS+=("${user}")
}

write_ssh_config() {
  local i tmp
  touch "${SSH_CONFIG}"
  tmp="$(mktemp)"
  {
    echo "# BEGIN claude-ops (managed by claude-ops-tunnel client/connect.sh)"
    for i in "${!HOSTS[@]}"; do
      cat <<EOF
Host ${HOSTS[$i]}
    HostName 127.0.0.1
    Port ${PORTS[$i]}
    User ${USERS[$i]}
    IdentityFile ${OPS_DIR}/${HOSTS[$i]}.key
    HostKeyAlias ${HOSTS[$i]}
    ServerAliveInterval 30
    IdentitiesOnly yes
EOF
    done
    # Close the scope so the rest of the file keeps applying to all hosts.
    echo "Host *"
    echo "# END claude-ops"
    awk '
      $0 ~ /^# BEGIN claude-ops/ { skip = 1; next }
      skip && $0 ~ /^# END claude-ops/ { skip = 0; next }
      !skip { print }' "${SSH_CONFIG}"
  } >"${tmp}"
  cat "${tmp}" >"${SSH_CONFIG}"
  rm -f "${tmp}"
  chmod 0600 "${SSH_CONFIG}"
  printf '%s\n' "${HOSTS[@]}" >"${OPS_DIR}/targets"
}

write_ops_all() {
  mkdir -p "${BIN_DIR}"
  cat >"${BIN_DIR}/ops-all" <<'EOF'
#!/usr/bin/env bash
# Managed by claude-ops-tunnel client/connect.sh.
# Usage: ops-all '<command>'  - runs the command on every claude-ops target.
set -uo pipefail
if [[ $# -lt 1 ]]; then
  echo "usage: ops-all '<command>'" >&2
  exit 2
fi
targets_file="${HOME}/.ssh/claude-ops/targets"
[[ -s ${targets_file} ]] || { echo "ops-all: no targets (run connect.sh)" >&2; exit 1; }
mapfile -t targets <"${targets_file}"
pids=()
for t in "${targets[@]}"; do
  (
    ssh -n -o BatchMode=yes "${t}" "$@" 2>&1 | sed -u "s/^/[${t}] /"
    exit "${PIPESTATUS[0]}"
  ) &
  pids+=("$!")
done
rc=0
for i in "${!pids[@]}"; do
  if ! wait "${pids[$i]}"; then
    echo "[${targets[$i]}] failed" >&2
    rc=1
  fi
done
exit "${rc}"
EOF
  chmod 0755 "${BIN_DIR}/ops-all"
}

main() {
  local install_only=0
  if [[ ${1:-} == --install-only ]]; then
    install_only=1
  elif [[ $# -gt 0 ]]; then
    echo "usage: connect.sh [--install-only]" >&2
    return 2
  fi
  if ((!install_only)) && [[ -z ${OPS_TARGETS:-} ]]; then
    return 0
  fi
  install_wstunnel || { warn "wstunnel not available; no tunnels started"; return 0; }
  ((install_only)) && return 0

  mkdir -p "${OPS_DIR}"
  chmod 0700 "${HOME}/.ssh" "${OPS_DIR}"
  stop_previous

  HOSTS=() PORTS=() USERS=()
  local t port="${FIRST_PORT}" raw
  IFS=, read -r -a raw <<<"${OPS_TARGETS}"
  for t in "${raw[@]}"; do
    t="${t//[[:space:]]/}"
    [[ -z ${t} ]] && continue
    if [[ ! ${t} =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
      warn "invalid target name '${t}' (use a-z, 0-9 and -); skipped"
      continue
    fi
    [[ " ${HOSTS[*]} " == *" ${t} "* ]] && continue
    port="$(next_free_port "${port}")"
    setup_target "${t}" "${port}" && port=$((port + 1))
  done
  ((${#HOSTS[@]})) || { warn "no usable targets"; return 0; }
  write_ssh_config
  write_ops_all

  local i waited=0
  for i in "${!HOSTS[@]}"; do
    while ! port_open "${PORTS[$i]}" && ((waited < READY_TIMEOUT * 4)); do
      sleep 0.25
      waited=$((waited + 1))
    done
    if ! port_open "${PORTS[$i]}"; then
      echo "claude-ops: tunnel for '${HOSTS[$i]}' not listening; see ${OPS_DIR}/${HOSTS[$i]}.log"
    elif ((CHECK)) && ! timeout 20 ssh -n -o BatchMode=yes -o ConnectTimeout=15 "${HOSTS[$i]}" true >/dev/null 2>&1; then
      echo "claude-ops: 'ssh ${HOSTS[$i]}' configured but the test connection failed; see ${OPS_DIR}/${HOSTS[$i]}.log"
    else
      echo "claude-ops: 'ssh ${HOSTS[$i]}' ready (local tunnel on 127.0.0.1:${PORTS[$i]})"
    fi
  done
  echo "claude-ops: run a command on all targets with: ${BIN_DIR}/ops-all '<command>'"
  return 0
}

main "$@"
