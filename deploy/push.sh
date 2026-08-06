#!/usr/bin/env bash
# deploy/push.sh — BUILD LOCALLY, UPLOAD, RESTART. The build-on-your-laptop flow.
#
# Cross-compiles the Go API for linux/amd64 and builds the Vite bundle on your
# machine, scps both to the server, installs the binary as reqtra:reqtra,
# publishes dist/ to the nginx web root, and restarts the API service.
# No git pull / no Go or Node toolchain needed on the server.
#
# Usage:
#   ./deploy/push.sh            # both api + web
#   ./deploy/push.sh api        # backend only
#   ./deploy/push.sh web        # frontend only
#   ./deploy/push.sh all user@host
#
# The user@host defaults to REMOTE_DEFAULT below; override as the 2nd arg or via
# the REQTRA_REMOTE env var. That login user needs passwordless sudo for
# `install`, `systemctl restart`, and writing the web root.
#
# Service/dir/binary mapping must match deploy/reqtra-api.service — the source
# of truth for this box. If you change it there, change it here too.

set -euo pipefail

# ───────────────────────────────── CONFIG ─────────────────────────────────
REMOTE_DEFAULT="${REQTRA_REMOTE:-rajan@skolio}"
SSH_KEY="${REQTRA_SSH_KEY:-$HOME/keys/googleDev}"   # ssh -i key

API_SERVICE="reqtra-api"
DEPLOY_DIR="/opt/reqtra/backend"
SERVER_BIN="reqtra-api"            # must match the unit's ExecStart
RUN_USER="reqtra"

WEB_ROOT="/var/www/reqtra"
WEB_OWNER="www-data"
# ───────────────────────────────────────────────────────────────────────────

TARGET="${1:-all}"
REMOTE="${2:-$REMOTE_DEFAULT}"
case "$TARGET" in
  api|web|all) ;;
  *) echo "usage: $0 {api|web|all} [user@host]" >&2; exit 1 ;;
esac

SSH="ssh -i $SSH_KEY $REMOTE"
SCP() { scp -i "$SSH_KEY" "$1" "$REMOTE:$2"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

[[ -f "$SSH_KEY" ]] || { echo "!! ssh key not found: $SSH_KEY" >&2; exit 1; }

REV="$(git rev-parse --short HEAD 2>/dev/null || echo non-git)"

# ─────────────────────────────── BACKEND ───────────────────────────────
push_api() {
  echo ">> building $SERVER_BIN (linux/amd64) from $REV ..."
  rm -f /tmp/reqtra-api
  # go.mod lives in Backend/, not the repo root, so build from inside it.
  # CGO off + GOOS/GOARCH override the local windows toolchain defaults.
  cd "$REPO_ROOT/Backend"
  GOOS=linux GOARCH=amd64 CGO_ENABLED=0 \
    go build -trimpath -ldflags="-s -w" -o /tmp/reqtra-api .
  cd "$REPO_ROOT"

  echo ">> uploading binary to $REMOTE:/tmp ..."
  SCP /tmp/reqtra-api /tmp/reqtra-api
  rm -f /tmp/reqtra-api

  echo ">> installing + restarting on server ..."
  $SSH bash -s <<EOF
set -euo pipefail

# HARD GUARD: the service must actually launch the binary we install, or a
# restart silently runs the OLD build.
EXEC_PATH="\$(systemctl show -p ExecStart --value "$API_SERVICE" 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p' | head -1)"
echo ">> $API_SERVICE ExecStart -> \${EXEC_PATH:-<none>}"
if [[ -z "\$EXEC_PATH" ]]; then
  echo "!! WARNING: could not read ExecStart for '$API_SERVICE' — check the service name." >&2
elif [[ "\$EXEC_PATH" != "$DEPLOY_DIR/$SERVER_BIN" ]]; then
  echo "!! ABORT: '$API_SERVICE' runs '\$EXEC_PATH' but we installed '$DEPLOY_DIR/$SERVER_BIN'." >&2
  exit 1
fi

# Stop first: overwriting a running executable gives ETXTBSY.
sudo systemctl stop "$API_SERVICE" || true
sudo install -o $RUN_USER -g $RUN_USER -m 0755 /tmp/reqtra-api "$DEPLOY_DIR/$SERVER_BIN"
rm -f /tmp/reqtra-api

echo ">> installed binary (mtime should be now):"
sudo ls -l --time-style=+%Y-%m-%dT%H:%M:%S "$DEPLOY_DIR/$SERVER_BIN"

sudo systemctl start "$API_SERVICE"
sleep 2
sudo systemctl is-active --quiet "$API_SERVICE" && echo "OK: $API_SERVICE running" || {
  echo "FAIL: $API_SERVICE"; sudo journalctl -u "$API_SERVICE" -n 40 --no-pager; exit 1; }
EOF
}

# ─────────────────────────────── FRONTEND ───────────────────────────────
push_web() {
  echo ">> building frontend from $REV (uses Frontend/.env.production) ..."
  cd "$REPO_ROOT/Frontend"
  [[ -d node_modules ]] || npm ci
  npm run build
  [[ -f dist/index.html ]] || { echo "!! build produced no dist/index.html" >&2; exit 1; }

  # One tarball beats hundreds of small scp round-trips, and rsync isn't
  # reliably present in Git-Bash on Windows.
  rm -f /tmp/reqtra-dist.tar.gz
  tar -czf /tmp/reqtra-dist.tar.gz -C dist .
  cd "$REPO_ROOT"

  echo ">> uploading dist to $REMOTE:/tmp ..."
  SCP /tmp/reqtra-dist.tar.gz /tmp/reqtra-dist.tar.gz
  rm -f /tmp/reqtra-dist.tar.gz

  echo ">> publishing to $WEB_ROOT ..."
  $SSH bash -s <<EOF
set -euo pipefail
rm -rf /tmp/reqtra-dist && mkdir -p /tmp/reqtra-dist
tar -xzf /tmp/reqtra-dist.tar.gz -C /tmp/reqtra-dist

# Swap via a staging dir so the site is never half-written, and stale hashed
# assets from the previous build are dropped rather than accumulating.
sudo rm -rf "${WEB_ROOT}.new"
sudo mkdir -p "${WEB_ROOT}.new"
sudo cp -a /tmp/reqtra-dist/. "${WEB_ROOT}.new/"
sudo chown -R $WEB_OWNER:$WEB_OWNER "${WEB_ROOT}.new"
sudo rm -rf "${WEB_ROOT}.old"
sudo mv "$WEB_ROOT" "${WEB_ROOT}.old" 2>/dev/null || true
sudo mv "${WEB_ROOT}.new" "$WEB_ROOT"
sudo rm -rf "${WEB_ROOT}.old"
rm -rf /tmp/reqtra-dist /tmp/reqtra-dist.tar.gz

echo ">> published files:"
sudo ls -l "$WEB_ROOT" | head -5

sudo nginx -t && sudo systemctl reload nginx && echo "OK: nginx reloaded"
EOF
}

case "$TARGET" in
  api) push_api ;;
  web) push_web ;;
  all) push_api; push_web ;;
esac

echo ">> verifying ..."
$SSH 'curl -s -o /dev/null -w "   api /check -> %{http_code}\n" https://api.reqtra.skolio.online/check || true
      curl -s -o /dev/null -w "   web /      -> %{http_code}\n" https://reqtra.skolio.online/ || true'

echo ">> [$TARGET] deploy complete."
