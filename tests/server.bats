#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
load helpers

setup() { server_setup; }

@test "usage without arguments" {
  run "${INSTALL}"
  [ "${status}" -eq 2 ]
  [[ ${output} == *"Usage"* ]]
}

@test "rejects invalid target names and missing config" {
  run "${INSTALL}" setup 'Bad_Name'
  [ "${status}" -ne 0 ]
  run "${INSTALL}" setup nope
  [[ ${output} == *"missing config"* ]]
}

@test "config validation" {
  write_conf other example.org lex-asturias 8090 root
  run "${INSTALL}" setup other
  [[ ${output} == *"LOCAL_PORT 8090 is already used by target lex-prod"* ]]

  write_conf other example.org lex-asturias 8091 superuser
  run "${INSTALL}" setup other
  [[ ${output} == *"PERMISSIONS must be minimal or root"* ]]

  write_conf other example.org lex-asturias 8091 minimal
  sed -i 's/^APP_USER=.*/APP_USER=/' "${R}/etc/claude-ops/other.conf"
  run "${INSTALL}" setup other
  [[ ${output} == *"needs a valid APP_USER"* ]]

  echo "EVIL=1" >>"${R}/etc/claude-ops/other.conf"
  run "${INSTALL}" setup other
  [[ ${output} == *"unknown key EVIL"* ]]
}

@test "setup installs everything for the target" {
  run "${INSTALL}" setup lex-prod
  [ "${status}" -eq 0 ]
  s="$(state lex-prod)"
  path="$(cat "${s}/tunnel-path")"
  [[ ${path} =~ ^[0-9a-f]{48}$ ]]
  [ "$(mode_of "${s}")" = 700 ]
  [ "$(mode_of "${s}/key")" = 600 ]
  [ "$(mode_of "${s}/wstunnel.env")" = 600 ]
  grep -qx "WSTUNNEL_RESTRICT_HTTP_UPGRADE_PATH_PREFIX=${path}" "${s}/wstunnel.env"
  grep -qx "LOCAL_PORT=8090" "${s}/wstunnel.env"

  # Unit: hardened, path not in the unit.
  unit="${R}/etc/systemd/system/wstunnel@.service"
  grep -q '^DynamicUser=yes' "${unit}"
  grep -q '^ProtectSystem=strict' "${unit}"
  grep -q -- '--restrict-to ${SSH_TARGET} ws://127.0.0.1:${LOCAL_PORT}' "${unit}"
  ! grep -q "${path}" "${unit}" || false
  grep -q 'systemctl enable wstunnel@lex-prod.service' "${MOCK_LOG}"
  grep -q 'systemctl restart wstunnel@lex-prod.service' "${MOCK_LOG}"

  # nginx: marked block inside the 443 server, before its first location.
  run awk '/listen 443/{s=1} s && /# BEGIN claude-ops lex-prod/{print NR; exit}' "$(site)"
  begin="${output}"
  first_loc="$(grep -n 'location / {' "$(site)" | cut -d: -f1)"
  [ -n "${begin}" ] && [ "${begin}" -lt "${first_loc}" ]
  grep -q "location /${path}/ {" "$(site)"
  grep -q 'proxy_pass http://127.0.0.1:8090;' "$(site)"
  grep -q 'access_log off;' "$(site)"
  grep -q 'proxy_buffering off;' "$(site)"
  grep -q 'systemctl reload nginx' "${MOCK_LOG}"

  # User, key, sudoers, sshd, known host.
  grep -q '^adduser --disabled-password' "${MOCK_LOG}"
  grep -q '^usermod -aG adm,systemd-journal claude-ops' "${MOCK_LOG}"
  run cat "$(akeys)"
  [[ ${output} == 'from="127.0.0.1,::1" ssh-ed25519 '*' claude-ops:lex-prod' ]]
  grep -qx 'claude-ops ALL=(ALL:ALL) NOPASSWD: ALL' "${R}/etc/sudoers.d/claude-ops-lex-prod"
  [ "$(mode_of "${R}/etc/sudoers.d/claude-ops-lex-prod")" = 440 ]
  grep -qx 'Match User claude-ops' "${R}/etc/ssh/sshd_config.d/50-claude-ops.conf"
  ! grep -q AllowUsers "${R}/etc/ssh/sshd_config.d/50-claude-ops.conf" || false
  grep -q '^sshd -t' "${MOCK_LOG}"
  run cat "${s}/known_host"
  [[ ${output} == "lex-prod ssh-ed25519 AAAA"* ]]
}

@test "setup is idempotent" {
  "${INSTALL}" setup lex-prod
  s="$(state lex-prod)"
  before="$(md5sum "$(site)" "${s}/key" "${s}/tunnel-path" "$(akeys)" | awk '{print $1}')"
  : >"${MOCK_LOG}"
  run "${INSTALL}" setup lex-prod
  [ "${status}" -eq 0 ]
  after="$(md5sum "$(site)" "${s}/key" "${s}/tunnel-path" "$(akeys)" | awk '{print $1}')"
  [ "${before}" = "${after}" ]
  [ "$(grep -c 'BEGIN claude-ops lex-prod' "$(site)")" = 1 ]
  [ "$(wc -l <"$(akeys)")" = 1 ]
  ! grep -q 'systemctl restart' "${MOCK_LOG}" || false
  ! grep -q 'systemctl reload nginx' "${MOCK_LOG}" || false
  grep -q 'systemctl start wstunnel@lex-prod.service' "${MOCK_LOG}"
}

@test "minimal permissions sudoers" {
  write_conf lex-prod lex-asturias.skycloud.es lex-asturias 8090 minimal
  run "${INSTALL}" setup lex-prod
  [ "${status}" -eq 0 ]
  f="${R}/etc/sudoers.d/claude-ops-lex-prod"
  grep -qx 'claude-ops ALL=(lex-asturias) NOPASSWD: ALL' "${f}"
  grep -q '/usr/bin/systemctl restart lex-asturias-\*' "${f}"
  ! grep -q 'ALL=(ALL' "${f}" || false
}

@test "nginx -t failure restores the site" {
  cp "$(site)" "${BATS_TEST_TMPDIR}/orig"
  MOCK_NGINX_FAIL=1 run "${INSTALL}" setup lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"nginx -t failed"* ]]
  cmp "$(site)" "${BATS_TEST_TMPDIR}/orig"
}

@test "visudo failure installs no sudoers" {
  MOCK_VISUDO_FAIL=1 run "${INSTALL}" setup lex-prod
  [ "${status}" -ne 0 ]
  [ ! -e "${R}/etc/sudoers.d/claude-ops-lex-prod" ]
}

@test "sshd -t failure removes the new drop-in" {
  MOCK_SSHD_FAIL=1 run "${INSTALL}" setup lex-prod
  [ "${status}" -ne 0 ]
  [ ! -e "${R}/etc/ssh/sshd_config.d/50-claude-ops.conf" ]
}

@test "existing AllowUsers/AllowGroups are extended, not created" {
  MOCK_SSHD_T_OUTPUT=$'allowusers admin\nallowgroups sshusers' run "${INSTALL}" setup lex-prod
  [ "${status}" -eq 0 ]
  f="${R}/etc/ssh/sshd_config.d/50-claude-ops.conf"
  grep -qx 'AllowUsers claude-ops' "${f}"
  grep -qx 'AllowGroups claude-ops' "${f}"
}

@test "wstunnel download is verified with sha256" {
  rm "${R}/usr/local/bin/wstunnel"
  echo "not the release" >"${BATS_TEST_TMPDIR}/fake.tgz"
  MOCK_CURL_FILE="${BATS_TEST_TMPDIR}/fake.tgz" run "${INSTALL}" setup lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"sha256 mismatch"* ]]
  [ ! -e "${R}/usr/local/bin/wstunnel" ]
}

@test "print-env prints one-line variables" {
  "${INSTALL}" setup lex-prod
  run --separate-stderr "${INSTALL}" print-env lex-prod
  [ "${status}" -eq 0 ]
  s="$(state lex-prod)"
  [[ ${output} == *"OPS_TARGETS=lex-prod"* ]]
  [[ ${output} == *"OPS_LEX_PROD_URL=wss://lex-asturias.skycloud.es"* ]]
  [[ ${output} == *"OPS_LEX_PROD_PATH=$(cat "${s}/tunnel-path")"* ]]
  [[ ${output} == *"OPS_LEX_PROD_KNOWN_HOST=lex-prod ssh-ed25519 "* ]]
  [[ ${output} == *"OPS_LEX_PROD_USER=claude-ops"* ]]
  b64="$(sed -n 's/^OPS_LEX_PROD_KEY_B64=//p' <<<"${output}")"
  [ "$(base64 -d <<<"${b64}")" = "$(cat "${s}/key")" ]
  [ "$(grep -c . <<<"${output}")" = 7 ]
  [[ ${stderr} == *"secrets"* ]]
}

@test "rotate-key replaces only this target's key line" {
  "${INSTALL}" setup lex-prod
  echo 'ssh-ed25519 AAAAOTHER admin@laptop' >>"$(akeys)"
  old="$(cat "$(state lex-prod)/key.pub")"
  run "${INSTALL}" rotate-key lex-prod
  [ "${status}" -eq 0 ]
  new="$(cat "$(state lex-prod)/key.pub")"
  [ "${old}" != "${new}" ]
  grep -qF "${new}" "$(akeys)"
  ! grep -qF "$(awk '{print $2}' <<<"${old}")" "$(akeys)" || false
  grep -q 'admin@laptop' "$(akeys)"
  [ "$(grep -c 'claude-ops:lex-prod' "$(akeys)")" = 1 ]
  [[ ${output} == *"OPS_LEX_PROD_KEY_B64="* ]]
}

@test "two targets share the user; teardown of one keeps the other" {
  write_site "${R}/etc/nginx/sites-available/other" other.example.org
  write_conf other other.example.org other 8091 minimal
  "${INSTALL}" setup lex-prod
  "${INSTALL}" setup other
  [ "$(grep -c 'claude-ops:' "$(akeys)")" = 2 ]
  [ "$(grep -c 'claude-ops' "${MOCK_STATE}/users")" = 1 ]

  run "${INSTALL}" teardown other
  [ "${status}" -eq 0 ]
  [ ! -e "$(state other)" ]
  [ ! -e "${R}/etc/sudoers.d/claude-ops-other" ]
  ! grep -q 'claude-ops other' "${R}/etc/nginx/sites-available/other" || false
  grep -q 'claude-ops:lex-prod' "$(akeys)"
  ! grep -q 'claude-ops:other' "$(akeys)" || false
  grep -q claude-ops "${MOCK_STATE}/users"
  [ -e "${R}/etc/ssh/sshd_config.d/50-claude-ops.conf" ]
  [ -e "${R}/usr/local/bin/wstunnel" ]
  grep -q 'systemctl disable --now wstunnel@other.service' "${MOCK_LOG}"
}

@test "teardown of the last target removes everything" {
  cp "$(site)" "${BATS_TEST_TMPDIR}/orig"
  "${INSTALL}" setup lex-prod
  run "${INSTALL}" teardown lex-prod
  [ "${status}" -eq 0 ]
  cmp "$(site)" "${BATS_TEST_TMPDIR}/orig"
  [ ! -e "$(state lex-prod)" ]
  [ ! -e "${R}/etc/ssh/sshd_config.d/50-claude-ops.conf" ]
  [ ! -e "${R}/etc/sudoers.d/claude-ops-lex-prod" ]
  [ ! -e "${R}/etc/systemd/system/wstunnel@.service" ]
  [ ! -e "${R}/usr/local/bin/wstunnel" ]
  ! grep -q claude-ops "${MOCK_STATE}/users" || false
  [ -e "${R}/etc/claude-ops/lex-prod.conf" ]
}

@test "status passes when everything works" {
  "${INSTALL}" setup lex-prod
  export MOCK_TUNNEL_PATH="$(cat "$(state lex-prod)/tunnel-path")"
  run "${INSTALL}" status lex-prod
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ ${output} != *FAIL* ]]
  [[ ${output} == *"end-to-end"* ]]
  [[ ${output} == *"rejects a wrong upgrade path"* ]]
  [[ ${output} == *"key is rejected on 203.0.113.5:22"* ]]
  # The path is passed to wstunnel through the environment, not argv.
  ! grep -qF "${MOCK_TUNNEL_PATH}" "${MOCK_STATE}"/argv-* || false
}

@test "status fails on public key acceptance and wide listeners" {
  "${INSTALL}" setup lex-prod
  export MOCK_TUNNEL_PATH="$(cat "$(state lex-prod)/tunnel-path")"
  MOCK_SSH_PUBLIC_OK=1 MOCK_SS_OUTPUT='LISTEN 0 4096 0.0.0.0:8090 0.0.0.0:*' run "${INSTALL}" status lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"[FAIL] port 8090 also listens on: 0.0.0.0:8090"* ]]
  [[ ${output} == *"[FAIL] the key is accepted"* ]]
}

legacy_setup() {
  L="${R}/root/claude-ops"
  mkdir -p "${L}" "${R}/home/claude-ops/.ssh"
  echo claude-ops >>"${MOCK_STATE}/users"
  LPATH="0123456789abcdef0123456789abcdef0123456789abcdef"
  echo "${LPATH}" >"${L}/tunnel-path"
  ssh-keygen -q -t ed25519 -N '' -C manual -f "${L}/claude-ops-key"
  echo "[lex-asturias.skycloud.es]:443 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILEGACYHOSTKEY" >"${L}/known_host"
  echo "from=\"127.0.0.1\" $(cat "${L}/claude-ops-key.pub")" >"$(akeys)"
  echo 'ssh-ed25519 AAAAOTHER admin@laptop' >>"$(akeys)"
  rm "${L}/claude-ops-key.pub"
  cat >"${R}/etc/systemd/system/wstunnel.service" <<UNIT
[Service]
ExecStart=/usr/local/bin/wstunnel server --restrict-to 127.0.0.1:22 --restrict-http-upgrade-path-prefix ${LPATH} ws://127.0.0.1:8090
UNIT
  echo 'claude-ops ALL=(ALL) NOPASSWD: ALL' >"${R}/etc/sudoers.d/claude-ops"
  printf 'Match User claude-ops\n    PasswordAuthentication no\n' >"${R}/etc/ssh/sshd_config.d/50-claude-ops.conf"
  # Hand-made location without markers.
  awk -v p="${LPATH}" '{print} /ssl_certificate/{
    print "    location /" p "/ {"; print "        proxy_pass http://127.0.0.1:8090;";
    print "        proxy_http_version 1.1;"; print "    }" }' "$(site)" >"${BATS_TEST_TMPDIR}/s"
  cp "${BATS_TEST_TMPDIR}/s" "$(site)"
}

@test "adopt migrates a manual install keeping path and key" {
  legacy_setup
  key_before="$(cat "${L}/claude-ops-key")"
  export MOCK_TUNNEL_PATH="${LPATH}"
  run "${INSTALL}" adopt lex-prod
  echo "${output}"
  [ "${status}" -eq 0 ]
  s="$(state lex-prod)"
  [ "$(cat "${s}/tunnel-path")" = "${LPATH}" ]
  [ "$(cat "${s}/key")" = "${key_before}" ]
  [ "$(cat "${s}/known_host")" = "lex-prod ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILEGACYHOSTKEY" ]
  # One location, now between markers.
  [ "$(grep -c "location /${LPATH}/" "$(site)")" = 1 ]
  awk '/# BEGIN claude-ops lex-prod/{b=1} b && /location \/'"${LPATH}"'\//{found=1} /# END claude-ops lex-prod/{b=0} END{exit !found}' "$(site)"
  # authorized_keys: same key, now with our options and comment; others kept.
  [ "$(grep -c "$(awk '{print $2}' "${s}/key.pub")" "$(akeys)")" = 1 ]
  grep -q 'from="127.0.0.1,::1" ssh-ed25519 .* claude-ops:lex-prod$' "$(akeys)"
  grep -q 'admin@laptop' "$(akeys)"
  # Legacy pieces replaced.
  [ ! -e "${R}/etc/systemd/system/wstunnel.service" ]
  [ ! -e "${R}/etc/sudoers.d/claude-ops" ]
  [ -e "${R}/etc/sudoers.d/claude-ops-lex-prod" ]
  [ ! -e "${L}" ]
  ls "${s}/backups" | grep -q '^legacy-'
  grep -q 'systemctl stop wstunnel.service' "${MOCK_LOG}"
  grep -q 'systemctl disable wstunnel.service' "${MOCK_LOG}"
  [[ ${output} == *"rotate-key"* ]]
  [[ ${output} != *FAIL* ]]
}

@test "adopt rolls back to the legacy unit if the new one fails" {
  legacy_setup
  MOCK_SYSTEMCTL_START_FAIL=wstunnel@lex-prod run "${INSTALL}" adopt lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"legacy wstunnel.service restarted"* ]]
  grep -q 'systemctl start wstunnel.service' "${MOCK_LOG}"
  [ -e "${R}/etc/systemd/system/wstunnel.service" ]
}

@test "setup refuses to run over a manual install" {
  legacy_setup
  run "${INSTALL}" setup lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"adopt lex-prod"* ]]
}
