#!/bin/bash
# 集成测试：强制接管（隔离端口/会话/tmux，不碰生产实例）。
# 构造一个 -m 1 的测试 ttyd + 一个占用槽位的 WS 客户端，触发 watcher，
# 验证旧 ttyd 被替换、新 ttyd 起来、takeover 日志落盘。
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PYTHON_BIN=${PYTHON_BIN:-$(command -v python3 2>/dev/null || echo python3)}
TMP=$ROOT/tests/tmp/takeover-$$
VAR=$TMP/var
WORK=$TMP/work
SESSION=pa-takeover-test
INDEX=$ROOT/web/ttyd-index.html
mkdir -p "$VAR" "$WORK"
chmod 700 "$TMP"
LOG=$VAR/ttyd.log
TOKEN=$("$PYTHON_BIN" -c 'import secrets; print(secrets.token_hex(32))' 2>/dev/null || python3 -c 'import secrets; print(secrets.token_hex(32))')
printf '%s\n' "$TOKEN" > "$VAR/.control-token"
chmod 600 "$VAR/.control-token"
printf '#!/bin/bash\nexec sleep 1000\n' > "$TMP/launcher.sh"
chmod +x "$TMP/launcher.sh"

OLD_PID=
HOLD_PID=
WATCH_PID=
NEW_PIDS=

cleanup() {
    [ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null || true
    [ -n "$HOLD_PID" ] && kill "$HOLD_PID" 2>/dev/null || true
    [ -n "$OLD_PID" ] && kill "$OLD_PID" 2>/dev/null || true
    if [ -n "${TP:-}" ]; then
        for p in $(PORTABLE_AGENT_VAR="$VAR" PORTABLE_AGENT_PORT="$TP" \
                    PORTABLE_AGENT_SESSION="$SESSION" PORTABLE_AGENT_VIEW=0 \
                    TTYD_BIN="$ROOT/bin/ttyd" bash -c 'source "$1"; ttyd_pids_for_port "$2"' _ "$ROOT/scripts/config.sh" "$TP" 2>/dev/null); do
            kill "$p" 2>/dev/null || true
        done
    fi
    tmux kill-session -t "$SESSION" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "[takeover-test] FAIL: $*" >&2
    echo '--- ttyd.log ---' >&2
    tail -30 "$LOG" 2>/dev/null >&2 || true
    echo '--- takeover.log ---' >&2
    tail -30 "$VAR/takeover.log" 2>/dev/null >&2 || true
    exit 1
}

command -v node >/dev/null 2>&1 || fail "node 不可用"
[ -f "$INDEX" ] || fail "缺少 $INDEX（先运行 web/build-index.sh）"

TP=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')

echo "[takeover-test] 启动测试 ttyd :$TP"
PORTABLE_AGENT_LAUNCHER="$TMP/launcher.sh" \
    "$ROOT/bin/ttyd" -i 127.0.0.1 -p "$TP" -m 1 -W -O -t fontSize=16 \
    -w "$WORK" -I "$INDEX" "$TMP/launcher.sh" >> "$LOG" 2>&1 &
OLD_PID=$!

ready=0
for _ in $(seq 1 40); do
    if curl -fsS -o /dev/null "http://127.0.0.1:$TP/" 2>/dev/null; then ready=1; break; fi
    sleep 0.1
done
[ "$ready" = 1 ] || fail "测试 ttyd 未启动"

TOK_JSON=$(curl -fsS "http://127.0.0.1:$TP/token" 2>/dev/null || true)
WS_TOKEN=$(printf '%s' "$TOK_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])' 2>/dev/null || true)

echo "[takeover-test] 占用唯一客户端槽位"
node "$ROOT/scripts/ws-probe.mjs" "ws://127.0.0.1:$TP/ws" "$WS_TOKEN" hold \
    "http://127.0.0.1:$TP" > "$TMP/hold.out" 2>&1 &
HOLD_PID=$!
for _ in $(seq 1 40); do
    grep -q '^OPEN' "$TMP/hold.out" 2>/dev/null && break
    sleep 0.1
done
grep -q '^OPEN' "$TMP/hold.out" || fail "WS 客户端未能占用槽位"

echo "[takeover-test] 启动 watcher"
env -i \
    HOME="$HOME" PATH="$PATH" LANG=C.UTF-8 \
    PA_ROOT="$ROOT" PA_VAR="$VAR" PA_TTYD_LOG="$LOG" \
    PA_TOKEN_FILE="$VAR/.control-token" PA_SESSION="$SESSION" \
    PA_TAKEOVER_LOG="$VAR/takeover.log" PA_PID_FILE="$VAR/.takeover-watch.pid" \
    PA_LOCK_FILE="$VAR/.takeover.lock" \
    PA_TAKEOVER_SCRIPT="$ROOT/scripts/takeover.sh" PA_TTYD_PORT="$TP" \
    PORTABLE_AGENT_VAR="$VAR" PORTABLE_AGENT_PORT="$TP" \
    PORTABLE_AGENT_SESSION="$SESSION" PORTABLE_AGENT_WORKDIR="$WORK" \
    PORTABLE_AGENT_VIEW=0 PORTABLE_AGENT_LAUNCHER="$TMP/launcher.sh" \
    PORTABLE_AGENT_CONTROL_TOKEN_FILE="$VAR/.control-token" \
    TTYD_BIN="$ROOT/bin/ttyd" TTYD_INDEX_HTML="$INDEX" \
    python3 "$ROOT/scripts/takeover-watch.py" >> "$VAR/takeover.log" 2>&1 &
WATCH_PID=$!
for _ in $(seq 1 40); do
    [ -s "$VAR/.takeover-watch.pid" ] && break
    sleep 0.1
done

echo "[takeover-test] 无效 token 不应触发接管"
curl -s -o /dev/null "http://127.0.0.1:$TP/__pa_takeover_deadbeefdeadbeefdeadbeefdeadbeef" || true
sleep 1.2
kill -0 "$OLD_PID" 2>/dev/null || fail "无效 token 不应杀死旧 ttyd"

echo "[takeover-test] 请求接管路径"
curl -s -o /dev/null "http://127.0.0.1:$TP/__pa_takeover_$TOKEN" || fail "接管请求 HTTP 失败"

# 旧 ttyd 应该消失；watchdog 应拉起新 ttyd。
gone=0
for _ in $(seq 1 120); do
    if ! kill -0 "$OLD_PID" 2>/dev/null; then gone=1; break; fi
    sleep 0.1
done
[ "$gone" = 1 ] || fail "旧 ttyd 未被替换"

new_pid=""
for _ in $(seq 1 120); do
    new_pid=$(PORTABLE_AGENT_VAR="$VAR" PORTABLE_AGENT_PORT="$TP" \
        PORTABLE_AGENT_SESSION="$SESSION" PORTABLE_AGENT_VIEW=0 \
        TTYD_BIN="$ROOT/bin/ttyd" bash -c 'source "$1"; ttyd_pids_for_port "$2"' \
        _ "$ROOT/scripts/config.sh" "$TP" 2>/dev/null | head -n1)
    [ -n "$new_pid" ] && break
    sleep 0.1
done
[ -n "$new_pid" ] || fail "接管后没有新 ttyd"

for _ in $(seq 1 40); do
    grep -q 'takeover complete' "$VAR/takeover.log" 2>/dev/null && break
    sleep 0.1
done
grep -q 'takeover complete' "$VAR/takeover.log" || fail "takeover 未记录完成"

# 旧客户端连接应已断开。
for _ in $(seq 1 40); do
    kill -0 "$HOLD_PID" 2>/dev/null || break
    sleep 0.1
done
kill -0 "$HOLD_PID" 2>/dev/null && fail "旧 WS 客户端仍然存活"

echo "[takeover-test] PASS: old=$OLD_PID new=$new_pid"
exit 0
