#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
load helpers

setup() {
  common_setup
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  export OPS_BIN_DIR="${HOME}/.local/bin"
  mkdir -p "${OPS_BIN_DIR}"
  cp "${REPO}/tests/mocks/wstunnel" "${OPS_BIN_DIR}/wstunnel"
  export OPS_FIRST_PORT=$((30000 + RANDOM % 20000))
  export OPS_READY_TIMEOUT=5
  unset HTTPS_PROXY https_proxy
  ssh-keygen -q -t ed25519 -N '' -C test -f "${BATS_TEST_TMPDIR}/key"
  export OPS_TARGETS=lex-prod
  export OPS_LEX_PROD_URL=wss://lex.example.org
  export OPS_LEX_PROD_PATH=secretpath0123456789abcdef
  OPS_LEX_PROD_KEY_B64="$(base64 -w0 <"${BATS_TEST_TMPDIR}/key")"
  export OPS_LEX_PROD_KEY_B64
  export OPS_LEX_PROD_KNOWN_HOST="lex-prod ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMOCK"
}

teardown() {
  local f
  for f in "${HOME}"/.ssh/claude-ops/*.pid; do
    [[ -f ${f} ]] && kill -TERM -- "-$(cat "${f}")" 2>/dev/null
  done
  return 0
}

@test "does nothing without OPS_TARGETS" {
  unset OPS_TARGETS
  run "${CONNECT}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  [ ! -e "${HOME}/.ssh" ]
}

@test "sets up the tunnel, ssh config and known host" {
  echo "ServerAliveInterval 60" >"${BATS_TEST_TMPDIR}/cfg"
  mkdir -p "${HOME}/.ssh" && cp "${BATS_TEST_TMPDIR}/cfg" "${HOME}/.ssh/config"
  run --separate-stderr "${CONNECT}"
  [ "${status}" -eq 0 ]
  d="${HOME}/.ssh/claude-ops"
  cmp "${d}/lex-prod.key" "${BATS_TEST_TMPDIR}/key"
  [ "$(stat -c %a "${d}/lex-prod.key")" = 600 ]
  grep -qx "lex-prod ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMOCK" "${HOME}/.ssh/known_hosts"
  cfg="${HOME}/.ssh/config"
  grep -qx "Host lex-prod" "${cfg}"
  grep -qx "    Port ${OPS_FIRST_PORT}" "${cfg}"
  grep -qx "    User claude-ops" "${cfg}"
  grep -qx "    HostKeyAlias lex-prod" "${cfg}"
  grep -qx "    ServerAliveInterval 30" "${cfg}"
  grep -qx "    IdentitiesOnly yes" "${cfg}"
  # The user's own settings stay global (after "Host *").
  [ "$(tail -n1 "${cfg}")" = "ServerAliveInterval 60" ]
  [ -x "${OPS_BIN_DIR}/ops-all" ]
  [[ ${output} == *"'ssh lex-prod' ready"* ]]
  # wstunnel got the path through the environment, never in argv.
  [ "$(cat "${MOCK_STATE}/tunnel-${OPS_FIRST_PORT}")" = "${OPS_LEX_PROD_PATH}" ]
  argv="$(cat "${MOCK_STATE}/argv-${OPS_FIRST_PORT}")"
  [[ ${argv} == *"--tls-verify-certificate"* ]]
  [[ ${argv} == *"-L tcp://127.0.0.1:${OPS_FIRST_PORT}:127.0.0.1:22"* ]]
  [[ ${argv} == *"wss://lex.example.org:443"* ]]
  [[ ${argv} != *"${OPS_LEX_PROD_PATH}"* ]]
  # Nothing secret on stdout or stderr.
  [[ "${output}${stderr}" != *"${OPS_LEX_PROD_PATH}"* ]]
  [[ "${output}${stderr}" != *"${OPS_LEX_PROD_KEY_B64:0:40}"* ]]
}

@test "uses the outbound proxy when HTTPS_PROXY is set" {
  HTTPS_PROXY=http://proxy.local:3128 OPS_CHECK=0 run "${CONNECT}"
  [ "${status}" -eq 0 ]
  grep -q -- "--http-proxy http://proxy.local:3128" "${MOCK_STATE}/argv-${OPS_FIRST_PORT}"
}

@test "re-running replaces the managed block and restarts the tunnel" {
  OPS_CHECK=0 "${CONNECT}"
  pid1="$(cat "${HOME}/.ssh/claude-ops/lex-prod.pid")"
  OPS_CHECK=0 run "${CONNECT}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^# BEGIN claude-ops' "${HOME}/.ssh/config")" = 1 ]
  [ "$(grep -c '^lex-prod ' "${HOME}/.ssh/known_hosts")" = 1 ]
  pid2="$(cat "${HOME}/.ssh/claude-ops/lex-prod.pid")"
  [ "${pid1}" != "${pid2}" ]
  sleep 0.5
  # Gone, or a zombie when PID 1 does not reap (containers).
  st="$(ps -o stat= -p "${pid1}" || true)"
  [[ -z ${st} || ${st} == Z* ]]
}

@test "missing variables skip the target without failing" {
  export OPS_TARGETS="lex-prod,other-prod"
  OPS_CHECK=0 run --separate-stderr "${CONNECT}"
  [ "${status}" -eq 0 ]
  [[ ${stderr} == *"other-prod: missing OPS_OTHER_PROD_URL"* ]]
  grep -qx "Host lex-prod" "${HOME}/.ssh/config"
  ! grep -q "Host other-prod" "${HOME}/.ssh/config" || false
}

@test "two targets get consecutive ports and ops-all prefixes output" {
  export OPS_TARGETS="lex-prod, b-prod"
  export OPS_B_PROD_URL=wss://b.example.org:8443
  export OPS_B_PROD_PATH=otherpath
  export OPS_B_PROD_KEY_B64="${OPS_LEX_PROD_KEY_B64}"
  export OPS_B_PROD_KNOWN_HOST="b-prod ssh-ed25519 AAAAB"
  export OPS_B_PROD_USER=deploy
  OPS_CHECK=0 run "${CONNECT}"
  [ "${status}" -eq 0 ]
  grep -q -- "wss://b.example.org:8443" "${MOCK_STATE}/argv-$((OPS_FIRST_PORT + 1))"
  grep -qx "    User deploy" "${HOME}/.ssh/config"
  MOCK_SSH_OUTPUT=hello run "${OPS_BIN_DIR}/ops-all" uptime
  [ "${status}" -eq 0 ]
  [[ ${output} == *"[lex-prod] hello"* ]]
  [[ ${output} == *"[b-prod] hello"* ]]
  MOCK_SSH_RC=3 run "${OPS_BIN_DIR}/ops-all" false
  [ "${status}" -eq 1 ]
}

@test "invalid key and target names are skipped" {
  export OPS_TARGETS="Bad_Name,lex-prod"
  export OPS_LEX_PROD_KEY_B64='***'
  OPS_CHECK=0 run --separate-stderr "${CONNECT}"
  [ "${status}" -eq 0 ]
  [[ ${stderr} == *"invalid target name 'Bad_Name'"* ]]
  [[ ${stderr} == *"not valid base64"* ]]
  [[ ${stderr} == *"no usable targets"* ]]
}

@test "unknown option is a usage error" {
  run "${CONNECT}" --nope
  [ "${status}" -eq 2 ]
}
