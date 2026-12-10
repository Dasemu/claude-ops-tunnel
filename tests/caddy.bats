#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
load helpers

setup() {
  server_setup
  caddy_setup
}

@test "caddy: config needs exactly one of NGINX_SITE and CADDY_SITE" {
  echo "NGINX_SITE=/etc/nginx/sites-available/lex-asturias" >>"${R}/etc/claude-ops/lex-prod.conf"
  run "${INSTALL}" setup lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"not both"* ]]
  sed -i '/_SITE=/d' "${R}/etc/claude-ops/lex-prod.conf"
  run "${INSTALL}" setup lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"must be an absolute path"* ]]
}

@test "caddy: setup inserts the handle block in the site of DOMAIN" {
  cp "$(caddyfile)" "${BATS_TEST_TMPDIR}/orig"
  run "${INSTALL}" setup lex-prod
  echo "${output}"
  [ "${status}" -eq 0 ]
  path="$(cat "$(state lex-prod)/tunnel-path")"
  # The block follows the opening line of the https site, not the http:// one.
  site_line="$(grep -n '^www.lex-asturias.skycloud.es, https://' "$(caddyfile)" | cut -d: -f1)"
  begin="$(grep -n '# BEGIN claude-ops lex-prod' "$(caddyfile)" | cut -d: -f1)"
  [ "${begin}" -eq $((site_line + 1)) ]
  grep -qF "handle /${path}/* {" "$(caddyfile)"
  grep -qF 'reverse_proxy 127.0.0.1:8090 {' "$(caddyfile)"
  grep -qP '^\t\tlog_skip$' "$(caddyfile)"
  grep -q 'caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile' "${MOCK_LOG}"
  grep -q 'systemctl reload caddy' "${MOCK_LOG}"
  ! grep -q 'nginx' "${MOCK_LOG}" || false
  # Only the block was added.
  diff <(grep -v -e 'claude-ops' -e "${path}" -e log_skip -e 'reverse_proxy 127.0.0.1:8090' \
    -e flush_interval "$(caddyfile)" | grep -vxP '\t\t}|\t}') \
    <(grep -vxP '\t\t}|\t}' "${BATS_TEST_TMPDIR}/orig")
}

@test "caddy: setup is idempotent" {
  "${INSTALL}" setup lex-prod
  before="$(md5sum <"$(caddyfile)")"
  : >"${MOCK_LOG}"
  run "${INSTALL}" setup lex-prod
  [ "${status}" -eq 0 ]
  [ "$(md5sum <"$(caddyfile)")" = "${before}" ]
  [ "$(grep -c 'BEGIN claude-ops lex-prod' "$(caddyfile)")" = 1 ]
  ! grep -q 'systemctl reload caddy' "${MOCK_LOG}" || false
}

@test "caddy: older releases get skip_log" {
  MOCK_CADDY_VERSION="2.6.2" run "${INSTALL}" setup lex-prod
  [ "${status}" -eq 0 ]
  grep -qP '^\t\tskip_log$' "$(caddyfile)"
}

@test "caddy: validate failure restores the Caddyfile" {
  cp "$(caddyfile)" "${BATS_TEST_TMPDIR}/orig"
  MOCK_CADDY_FAIL=1 run "${INSTALL}" setup lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"caddy validate failed"* ]]
  cmp "$(caddyfile)" "${BATS_TEST_TMPDIR}/orig"
}

@test "caddy: no site block for DOMAIN fails without changes" {
  sed -i 's/lex-asturias.skycloud.es/elsewhere.example.org/g' "$(caddyfile)"
  cp "$(caddyfile)" "${BATS_TEST_TMPDIR}/orig"
  run "${INSTALL}" setup lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"no site block for lex-asturias.skycloud.es"* ]]
  cmp "$(caddyfile)" "${BATS_TEST_TMPDIR}/orig"
}

@test "caddy: an unmarked handle for the path is replaced" {
  mkdir -p "$(state lex-prod)"
  LPATH="0123456789abcdef0123456789abcdef0123456789abcdef"
  echo "${LPATH}" >"$(state lex-prod)/tunnel-path"
  sed -i "/import common/a\\
\\treverse_proxy /${LPATH}/* 127.0.0.1:8090" "$(caddyfile)"
  run "${INSTALL}" setup lex-prod
  [ "${status}" -eq 0 ]
  [ "$(grep -c "/${LPATH}/" "$(caddyfile)")" = 1 ]
  grep -qF "handle /${LPATH}/* {" "$(caddyfile)"
}

@test "caddy: status checks the handle block" {
  "${INSTALL}" setup lex-prod
  export MOCK_TUNNEL_PATH="$(cat "$(state lex-prod)/tunnel-path")"
  run "${INSTALL}" status lex-prod
  [ "${status}" -eq 0 ]
  [[ ${output} == *"[ok]   caddy block present in /etc/caddy/Caddyfile"* ]]
  sed -i '/claude-ops lex-prod/d' "$(caddyfile)"
  run "${INSTALL}" status lex-prod
  [ "${status}" -ne 0 ]
  [[ ${output} == *"[FAIL] caddy block missing"* ]]
}

@test "caddy: teardown restores the original Caddyfile" {
  cp "$(caddyfile)" "${BATS_TEST_TMPDIR}/orig"
  "${INSTALL}" setup lex-prod
  run "${INSTALL}" teardown lex-prod
  [ "${status}" -eq 0 ]
  cmp "$(caddyfile)" "${BATS_TEST_TMPDIR}/orig"
}
