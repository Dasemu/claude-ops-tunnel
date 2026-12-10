#!/usr/bin/env bats
load helpers

@test "client/connect.sh pins the same wstunnel release as VERSION_WSTUNNEL" {
  for key in WSTUNNEL_VERSION WSTUNNEL_SHA256_LINUX_AMD64 WSTUNNEL_SHA256_LINUX_ARM64; do
    a="$(sed -n "s/^${key}=//p" "${REPO}/VERSION_WSTUNNEL")"
    b="$(sed -n "s/^${key}=//p" "${CONNECT}")"
    [ -n "${a}" ]
    [ "${a}" = "${b}" ]
  done
}

@test "sha256 values are 64 hex characters" {
  run grep -cE '^WSTUNNEL_SHA256_LINUX_(AMD64|ARM64)=[0-9a-f]{64}$' "${REPO}/VERSION_WSTUNNEL"
  [ "${output}" = 2 ]
}
