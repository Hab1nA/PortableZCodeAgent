#!/bin/bash
# 单元测试：uninstall.sh 只清理本实例（端口 + PORTABLE_AGENT_VAR），
# 不移除无关 cron 行，不误杀同机其它实例。
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pa-uninstall-test.XXXXXX")
VAR=$TMP/var
WORK=$TMP/work
SESSION=pa-uninstall-test
mkdir -p "$VAR" "$WORK"
FAIL=0
check() { if eval "$2"; then echo "[ ok ] $1"; else echo "[fail] $1"; FAIL=$((FAIL + 1)); fi; }

MP=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
VP=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
OP=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')

MAIN_PID=
VIEW_PID=
OTHER_PID=
cleanup() {
    [ -n "$MAIN_PID" ] && kill "$MAIN_PID" 2>/dev/null || true
    [ -n "$VIEW_PID" ] && kill "$VIEW_PID" 2>/dev/null || true
    [ -n "$OTHER_PID" ] && kill "$OTHER_PID" 2>/dev/null || true
    tmux kill-session -t "$SESSION" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

# 本实例的主/观察 ttyd（带 PORTABLE_AGENT_VAR）
env PORTABLE_AGENT_VAR="$VAR" "$ROOT/bin/ttyd" -i 127.0.0.1 -p "$MP" -m 1 -W \
    -I "$ROOT/web/ttyd-index.html" /bin/sleep 1000 >/dev/null 2>&1 &
MAIN_PID=$!
env PORTABLE_AGENT_VAR="$VAR" "$ROOT/bin/ttyd" -i 127.0.0.1 -p "$VP" -m 4 \
    -I "$ROOT/web/ttyd-index.html" /bin/sleep 1000 >/dev/null 2>&1 &
VIEW_PID=$!
# 另一个实例：同二进制、不同 VAR、不同 -I 页面
printf '<html>other</html>' > "$TMP/other.html"
env PORTABLE_AGENT_VAR="$TMP/other-var" "$ROOT/bin/ttyd" -i 127.0.0.1 -p "$OP" -m 1 -W \
    -I "$TMP/other.html" /bin/sleep 1000 >/dev/null 2>&1 &
OTHER_PID=$!

for _ in $(seq 1 40); do
    curl -fsS -o /dev/null "http://127.0.0.1:$MP/" 2>/dev/null && \
    curl -fsS -o /dev/null "http://127.0.0.1:$VP/" 2>/dev/null && \
    curl -fsS -o /dev/null "http://127.0.0.1:$OP/" 2>/dev/null && break
    sleep 0.1
done
kill -0 "$MAIN_PID" 2>/dev/null && kill -0 "$VIEW_PID" 2>/dev/null && kill -0 "$OTHER_PID" 2>/dev/null \
    || { echo "[fail] 测试 ttyd 未启动"; exit 1; }

tmux new-session -d -s "$SESSION" -c "$WORK" "sleep 1000"
tmux has-session -t "$SESSION" 2>/dev/null || { echo "[fail] 测试 tmux 未启动"; exit 1; }

CRON_FILE=$TMP/crontab
cat > "$CRON_FILE" <<EOF
# unrelated job
1 2 3 4 5 /bin/true
# ZCode 网页终端保活：ttyd + 孤儿会话收割（1 分钟内自愈）
* * * * * $ROOT/scripts/ttyd-watchdog.sh >/dev/null 2>&1
EOF

CRON_FILE="$CRON_FILE" PORTABLE_AGENT_VAR="$VAR" PORTABLE_AGENT_PORT="$MP" \
PORTABLE_AGENT_VIEW=1 PORTABLE_AGENT_VIEW_PORT="$VP" \
PORTABLE_AGENT_SESSION="$SESSION" PORTABLE_AGENT_WORKDIR="$WORK" \
PORTABLE_AGENT_UPLOAD=0 \
TTYD_BIN="$ROOT/bin/ttyd" TTYD_INDEX_HTML="$ROOT/web/ttyd-index.html" \
    "$ROOT/deploy/uninstall.sh" >/dev/null

check "本实例主 ttyd 被停止" '! kill -0 "$MAIN_PID" 2>/dev/null'
check "本实例观察 ttyd 被停止" '! kill -0 "$VIEW_PID" 2>/dev/null'
check "其它实例未被误杀" 'kill -0 "$OTHER_PID" 2>/dev/null'
check "本实例 tmux 被回收" '! tmux has-session -t "$SESSION" 2>/dev/null'
check "watchdog cron 行被移除" '! grep -q "ttyd-watchdog.sh" "$CRON_FILE"'
check "无关 cron 行保留" 'grep -q "/bin/true" "$CRON_FILE"'

echo
[ "$FAIL" -eq 0 ] && echo "uninstall 单元测试通过" || { echo "$FAIL 项失败"; exit 1; }
