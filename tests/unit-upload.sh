#!/bin/bash
# 单元测试：upload-server.py 的 token/Origin/大小/落盘行为。
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pa-upload-test.XXXXXX")
mkdir -p "$TMP/var" "$TMP/work"
FAIL=0
check() { if eval "$2"; then echo "[ ok ] $1"; else echo "[fail] $1"; FAIL=$((FAIL + 1)); fi; }

TOKEN=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
printf '%s\n' "$TOKEN" > "$TMP/token"
chmod 600 "$TMP/token"
PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
LOG=$TMP/upload.log
PID=
cleanup() { [ -n "$PID" ] && kill "$PID" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT

env -i HOME="$HOME" PATH="$PATH" LANG=C.UTF-8 \
    PA_ROOT="$ROOT" PA_VAR="$TMP/var" PA_TOKEN_FILE="$TMP/token" \
    PA_UPLOAD_DIR="$TMP/work/.pa-inbox" PA_WORKDIR="$TMP/work" \
    PA_PAGE_PORT=18901 PA_BIND=127.0.0.1 PA_UPLOAD_PORT="$PORT" \
    PA_UPLOAD_MAX=1024 PA_PID_FILE="$TMP/var/.upload-server.pid" \
    python3 "$ROOT/scripts/upload-server.py" >> "$LOG" 2>&1 &
PID=$!

ready=0
for _ in $(seq 1 50); do
    if curl -fsS -o /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null; then ready=1; break; fi
    sleep 0.1
done
[ "$ready" = 1 ] && echo "[ ok ] server 启动" || { echo "[fail] server 未启动"; cat "$LOG"; exit 1; }

PAYLOAD=$TMP/payload.json
python3 - "$PAYLOAD" <<'PY'
import base64, json, sys
open(sys.argv[1], 'w').write(json.dumps({"name": "hello.txt", "data": base64.b64encode(b"hello").decode()}))
PY
resp=$(curl -sS -X POST "http://127.0.0.1:$PORT/upload?token=$TOKEN" \
    -H 'Content-Type: text/plain' --data-binary "@$PAYLOAD")
check "有效上传返回 ok" 'printf "%s" "$resp" | grep -q "\"ok\": true"'
file=$(find "$TMP/work/.pa-inbox" -type f -name '*hello.txt' | head -n1)
check "文件落盘" '[ -n "$file" ] && [ "$(cat "$file")" = hello ]'
check "文件权限 600" '[ -n "$file" ] && [ "$(stat -c %a "$file")" = 600 ]'

code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/upload?token=bad" \
    -H 'Content-Type: text/plain' --data-binary "@$PAYLOAD")
check "无效 token 返回 403" '[ "$code" = 403 ]'

code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/upload?token=$TOKEN" \
    -H 'Content-Type: text/plain' -H 'Origin: http://127.0.0.1:9999' --data-binary "@$PAYLOAD")
check "错误 Origin 返回 403" '[ "$code" = 403 ]'

BIG=$TMP/big.json
python3 - "$BIG" <<'PY'
import base64, json, sys
open(sys.argv[1], 'w').write(json.dumps({"name": "big.bin", "data": base64.b64encode(b"x" * 2048).decode()}))
PY
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/upload?token=$TOKEN" \
    -H 'Content-Type: text/plain' --data-binary "@$BIG")
check "超过大小限制返回 413" '[ "$code" = 413 ]'

check "日志不含 token" '! grep -q "$TOKEN" "$LOG"'
check "只监听 loopback" 'grep -q "127.0.0.1:$PORT" "$LOG"'

echo
[ "$FAIL" -eq 0 ] && echo "upload 单元测试通过" || { echo "$FAIL 项失败"; exit 1; }
