#!/usr/bin/env bash
# Build + deploy Reqtra. Run from the repo root ON THE SERVER as a sudo-capable user.
#   ./deploy/deploy.sh          # both
#   ./deploy/deploy.sh api      # backend only
#   ./deploy/deploy.sh web      # frontend only
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WEB_ROOT=/var/www/reqtra
API_DIR=/opt/reqtra/backend
TARGET="${1:-all}"

deploy_api() {
    echo "==> Building Go backend"
    cd "$REPO_ROOT/Backend"
    # Static-ish build; CGO off keeps the binary portable across the host's libc.
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /tmp/reqtra-api .

    echo "==> Installing binary"
    sudo install -d -o reqtra -g reqtra "$API_DIR"
    # Stop before replacing: the running binary's inode is busy under some FS setups.
    sudo systemctl stop reqtra-api || true
    sudo install -o reqtra -g reqtra -m 0755 /tmp/reqtra-api "$API_DIR/reqtra-api"
    rm -f /tmp/reqtra-api

    sudo systemctl start reqtra-api
    sleep 2
    sudo systemctl --no-pager --lines=15 status reqtra-api
}

deploy_web() {
    echo "==> Building frontend"
    cd "$REPO_ROOT/Frontend"
    npm ci
    # Vite picks up .env.production automatically for `build`.
    npm run build

    echo "==> Publishing to $WEB_ROOT"
    sudo mkdir -p "$WEB_ROOT"
    # --delete removes old hashed assets; index.html is written last by rsync
    # ordering, and it is served no-cache, so the window for a stale ref is tiny.
    sudo rsync -a --delete dist/ "$WEB_ROOT/"
    sudo chown -R www-data:www-data "$WEB_ROOT"

    sudo nginx -t && sudo systemctl reload nginx
}

case "$TARGET" in
    api) deploy_api ;;
    web) deploy_web ;;
    all) deploy_api; deploy_web ;;
    *) echo "usage: $0 [api|web|all]" >&2; exit 1 ;;
esac

echo "==> Done."
