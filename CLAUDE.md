# CLAUDE.md

SSH access to production servers from Claude cloud sessions via SSH over
WebSocket (wstunnel) behind nginx or Caddy and Cloudflare. Pure bash, no secrets in the repo.

## Layout
- `server/install.sh <setup|print-env|rotate-key|status|teardown|adopt> <target>`: runs as root on the server.
- `client/connect.sh [--install-only]`: runs in the cloud session (SessionStart hook).
- `templates/`: unit, nginx location, Caddy handle, sudoers, sshd drop-in (placeholders `@NAME@`).
- Web server: `NGINX_SITE` or `CADDY_SITE` in the target config selects nginx or Caddy;
  both use the `# BEGIN/END claude-ops <target>` markers and validate-or-restore.
- `VERSION_WSTUNNEL`: pinned wstunnel version + sha256; `client/connect.sh` embeds the same values.
- `tests/`: bats suites; `tests/mocks/` fakes systemctl, nginx, caddy, sshd, visudo, ssh, wstunnel, etc.

## Commands
```bash
shellcheck -x server/install.sh client/connect.sh tests/helpers.bash tests/mocks/*
bats tests/
```

## Conventions
- `CLAUDE_OPS_ROOT` is a path prefix used only by the tests; mocks are put first in `PATH`.
- In bats, `! cmd` does not fail a test: write `! cmd || false` or `run !`.
- Never print keys or tunnel paths (except `print-env`); pass the path to wstunnel
  through `WSTUNNEL_*_PATH_PREFIX` env vars, never argv.
- When bumping wstunnel, update `VERSION_WSTUNNEL` and the constants in `client/connect.sh`
  (`tests/version.bats` checks they match), then tag a new release.
