#!/usr/bin/env bash
# Same checks as the `ci` job in .github/workflows/ci.yml; used by Claude Code hooks.
# Usage: ci.sh [install|quick|full]
set -euo pipefail
MODE="${1:-full}"
cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

lint() {
  shellcheck -x server/install.sh client/connect.sh tests/helpers.bash tests/mocks/*
}

case "$MODE" in
  install)
    if ! command -v shellcheck >/dev/null || ! command -v bats >/dev/null; then
      sudo=""
      [ "$(id -u)" -eq 0 ] || sudo=sudo
      $sudo apt-get update -qq
      $sudo apt-get install -y -qq shellcheck bats
    fi
    ;;
  quick) lint ;;
  full) lint; bats tests/ ;;
  *) echo "usage: $0 [install|quick|full]" >&2; exit 2 ;;
esac
echo "ci.sh $MODE: ok"
