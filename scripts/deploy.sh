#!/usr/bin/env bash
set -euo pipefail

KINDLE_HOST="${KINDLE_HOST:-root@192.168.66.179}"
KINDLE_PORT="${KINDLE_PORT:-2222}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REMOTE_DIR="/mnt/us/koreader/plugins/fanqie.koplugin"

echo "Checking Lua syntax across fanqie.koplugin..."
if command -v /opt/homebrew/bin/luajit >/dev/null 2>&1; then
    while IFS= read -r f; do
        /opt/homebrew/bin/luajit -bl "$f" >/dev/null
    done < <(find "$REPO_DIR" -name '*.lua' -not -path '*/.git/*')
    echo "All Lua files passed luajit syntax check."
fi

echo "Deploying $REPO_DIR -> $KINDLE_HOST:$REMOTE_DIR ..."
COPYFILE_DISABLE=1 tar -C "$REPO_DIR" \
    --exclude='.git' \
    --exclude='scripts' \
    --exclude='._*' \
    --exclude='.DS_Store' \
    -czf - . | ssh -p "$KINDLE_PORT" "$KINDLE_HOST" "mkdir -p '$REMOTE_DIR' && tar -xzf - -C '$REMOTE_DIR'"

echo "Restarting KOReader on Kindle..."
ssh -p "$KINDLE_PORT" "$KINDLE_HOST" '
    killall -TERM reader.lua 2>/dev/null || true
    for i in 1 2 3 4 5; do
        pidof reader.lua >/dev/null || break
        sleep 1
    done
    sleep 1
    nohup /mnt/us/koreader/koreader.sh --asap >/dev/null 2>&1 &
    sleep 3
    pidof reader.lua && echo "KOReader restarted successfully."
'
