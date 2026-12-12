#!/bin/bash
# 启动隔离的 ttyd + upload server，跑页面测试（Playwright Firefox）。
# 页面用测试 token/端口单独构建，不依赖生产 var/ 和生成页。
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$ROOT/tests/tmp/page-$$
mkdir -p "$TMP/var" "$TMP/work"
chmod 700 "$TMP"
LOG=$TMP/ttyd.log
UP_LOG=$TMP/upload.log
TOKEN_FILE=$TMP/control-token
printf '%s\n' "$(python3 -c 'import secrets; print(secrets.token_hex(32))')" > "$TOKEN_FILE"
chmod 600 "$TOKEN_FILE"
INDEX=$TMP/index.html

cleanup() {
    [ -n "${TPID:-}" ] && kill "$TPID" 2>/dev/null || true
    [ -n "${UPID:-}" ] && kill "$UPID" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

[ -x "$ROOT/bin/ttyd" ] || { echo "ttyd 不可执行" >&2; exit 1; }
command -v node >/dev/null 2>&1 || { echo "node 不可用" >&2; exit 1; }

PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
UP_PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')

PORTABLE_AGENT_CONTROL_TOKEN_FILE="$TOKEN_FILE" \
PORTABLE_AGENT_PORT="$PORT" \
PORTABLE_AGENT_UPLOAD=1 \
PORTABLE_AGENT_UPLOAD_PORT="$UP_PORT" \
PORTABLE_AGENT_UPLOAD_MAX=26214400 \
    "$ROOT/web/build-index.sh" "$INDEX" >/dev/null || { echo "页面构建失败" >&2; exit 1; }

env -i HOME="$HOME" PATH="$PATH" LANG=C.UTF-8 \
    PA_ROOT="$ROOT" PA_VAR="$TMP/var" PA_TOKEN_FILE="$TOKEN_FILE" \
    PA_UPLOAD_DIR="$TMP/work/.pa-inbox" PA_WORKDIR="$TMP/work" \
    PA_PAGE_PORT="$PORT" PA_BIND=127.0.0.1 PA_UPLOAD_PORT="$UP_PORT" \
    PA_UPLOAD_MAX=26214400 PA_PID_FILE="$TMP/var/.upload-server.pid" \
    python3 "$ROOT/scripts/upload-server.py" >> "$UP_LOG" 2>&1 &
UPID=$!

up_ready=0
for _ in $(seq 1 40); do
    if curl -fsS -o /dev/null "http://127.0.0.1:$UP_PORT/health" 2>/dev/null; then up_ready=1; break; fi
    sleep 0.1
done
[ "$up_ready" = 1 ] || { echo "upload server 未启动" >&2; tail -20 "$UP_LOG" >&2; exit 1; }

"$ROOT/bin/ttyd" -i 127.0.0.1 -p "$PORT" -m 1 -W -O -t fontSize=16 \
    -I "$INDEX" "$ROOT/tests/page-command.sh" >> "$LOG" 2>&1 &
TPID=$!

ready=0
for _ in $(seq 1 50); do
    if curl -fsS -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then ready=1; break; fi
    sleep 0.1
done
[ "$ready" = 1 ] || { echo "测试 ttyd 未启动" >&2; tail -20 "$LOG" >&2; exit 1; }

node "$ROOT/tests/page.test.cjs" "http://127.0.0.1:$PORT" "$TMP/work/.pa-inbox"
RC=$?
if [ "$RC" -ne 0 ]; then
    echo '--- ttyd log ---' >&2
    tail -40 "$LOG" >&2 || true
    echo '--- upload log ---' >&2
    tail -20 "$UP_LOG" >&2 || true
fi
exit "$RC"
