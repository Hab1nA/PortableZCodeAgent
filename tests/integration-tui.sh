#!/bin/bash
# 集成测试：真实 launcher + ttyd + tmux + TUI。
# 验证：新会话 cwd = WORKDIR；TUI 进程在 pane 内；--read-only 以只读客户端 attach。
# 使用独立 session/port/var，不碰生产 "zcode" 会话。
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$ROOT/tests/tmp/tui-$$
VAR=$TMP/var
WORK=$TMP/work
SESSION=pa-tui-test
INDEX=$ROOT/web/ttyd-index.html
mkdir -p "$VAR" "$WORK"
chmod 700 "$TMP"
LOG=$VAR/ttyd.log

MAIN_PID=
VIEW_PID=
MAIN_WS=
VIEW_WS=

cleanup() {
    [ -n "$MAIN_WS" ] && kill "$MAIN_WS" 2>/dev/null || true
    [ -n "$VIEW_WS" ] && kill "$VIEW_WS" 2>/dev/null || true
    if tmux has-session -t "$SESSION" 2>/dev/null; then
        pane_pid=$(tmux display-message -p -t "$SESSION" '#{pane_pid}' 2>/dev/null || true)
        pgid=$(ps -o pgid= -p "$pane_pid" 2>/dev/null | tr -d ' ' || true)
        tmux kill-session -t "$SESSION" 2>/dev/null || true
        [ -n "$pgid" ] && kill -TERM -- "-$pgid" 2>/dev/null || true
    fi
    for p in $(PORTABLE_AGENT_VAR="$VAR" PORTABLE_AGENT_PORT="${TP:-0}" \
                PORTABLE_AGENT_SESSION="$SESSION" PORTABLE_AGENT_VIEW=0 \
                TTYD_BIN="$ROOT/bin/ttyd" bash -c 'source "$1"; ttyd_pids_for_port "$2"' \
                _ "$ROOT/scripts/config.sh" "$TP" 2>/dev/null); do
        kill "$p" 2>/dev/null || true
    done
    [ -n "$MAIN_PID" ] && kill "$MAIN_PID" 2>/dev/null || true
    [ -n "$VIEW_PID" ] && kill "$VIEW_PID" 2>/dev/null || true
    # 测试 launcher 覆盖了 tmux 全局钩子；恢复生产默认（zcode）。
    env -u PORTABLE_AGENT_SESSION -u PORTABLE_AGENT_VAR -u PORTABLE_AGENT_PORT \
        -u PORTABLE_AGENT_WORKDIR -u PORTABLE_AGENT_VIEW \
        bash -c 'source "$1"; set_zcode_hooks' _ "$ROOT/scripts/config.sh" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "[tui-test] FAIL: $*" >&2
    echo '--- ttyd.log ---' >&2
    tail -40 "$LOG" 2>/dev/null >&2 || true
    exit 1
}

command -v node >/dev/null 2>&1 || fail "node 不可用"
[ -f "$INDEX" ] || fail "缺少 $INDEX（先运行 web/build-index.sh）"
[ -x "$ROOT/scripts/zcode-launch.sh" ] || fail "launcher 不可执行"

TP=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
VP=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')

echo "[tui-test] 启动主 ttyd :$TP（真实 launcher）"
PORTABLE_AGENT_VAR="$VAR" PORTABLE_AGENT_PORT="$TP" \
PORTABLE_AGENT_SESSION="$SESSION" PORTABLE_AGENT_WORKDIR="$WORK" \
PORTABLE_AGENT_VIEW=0 \
    "$ROOT/bin/ttyd" -i 127.0.0.1 -p "$TP" -m 1 -W -O -t fontSize=16 \
    -w "$WORK" -I "$INDEX" "$ROOT/scripts/zcode-launch.sh" >> "$LOG" 2>&1 &
MAIN_PID=$!

ready=0
for _ in $(seq 1 60); do
    if curl -fsS -o /dev/null "http://127.0.0.1:$TP/" 2>/dev/null; then ready=1; break; fi
    sleep 0.1
done
[ "$ready" = 1 ] || fail "主 ttyd 未启动"

WS_TOKEN=$(curl -fsS "http://127.0.0.1:$TP/token" 2>/dev/null | \
    python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])' 2>/dev/null || true)
node "$ROOT/scripts/ws-probe.mjs" "ws://127.0.0.1:$TP/ws" "$WS_TOKEN" hold \
    "http://127.0.0.1:$TP" > "$TMP/main-ws.out" 2>&1 &
MAIN_WS=$!
for _ in $(seq 1 40); do
    grep -q '^OPEN' "$TMP/main-ws.out" 2>/dev/null && break
    sleep 0.1
done
grep -q '^OPEN' "$TMP/main-ws.out" || fail "主 WS 未连接"

for _ in $(seq 1 150); do
    tmux has-session -t "$SESSION" 2>/dev/null && break
    sleep 0.1
done
tmux has-session -t "$SESSION" 2>/dev/null || fail "launcher 没有创建 tmux 会话"

pane_path=$(tmux display-message -p -t "$SESSION" '#{pane_current_path}' 2>/dev/null || true)
[ "$pane_path" = "$WORK" ] || fail "pane cwd=$pane_path，期望 $WORK"
pane_cmd=$(tmux display-message -p -t "$SESSION" '#{pane_current_command}' 2>/dev/null || true)
case "$pane_cmd" in
    node|zcode-cli) ;;
    *) fail "pane command=$pane_cmd，期望 node/zcode-cli" ;;
esac
pane_pid=$(tmux display-message -p -t "$SESSION" '#{pane_pid}' 2>/dev/null || true)
[ -n "$pane_pid" ] && kill -0 "$pane_pid" 2>/dev/null || fail "pane 进程不存在"
echo "[tui-test] 主会话 cwd=$pane_path cmd=$pane_cmd pid=$pane_pid"

echo "[tui-test] 启动只读 ttyd :$VP"
PORTABLE_AGENT_VAR="$VAR" PORTABLE_AGENT_PORT="$VP" \
PORTABLE_AGENT_SESSION="$SESSION" PORTABLE_AGENT_WORKDIR="$WORK" \
PORTABLE_AGENT_VIEW=0 \
    "$ROOT/bin/ttyd" -i 127.0.0.1 -p "$VP" -m 4 -O -t fontSize=16 \
    -w "$WORK" -I "$INDEX" "$ROOT/scripts/zcode-launch.sh" --read-only >> "$LOG" 2>&1 &
VIEW_PID=$!

ready=0
for _ in $(seq 1 60); do
    if curl -fsS -o /dev/null "http://127.0.0.1:$VP/" 2>/dev/null; then ready=1; break; fi
    sleep 0.1
done
[ "$ready" = 1 ] || fail "只读 ttyd 未启动"

VIEW_TOKEN=$(curl -fsS "http://127.0.0.1:$VP/token" 2>/dev/null | \
    python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])' 2>/dev/null || true)
node "$ROOT/scripts/ws-probe.mjs" "ws://127.0.0.1:$VP/ws" "$VIEW_TOKEN" hold \
    "http://127.0.0.1:$VP" > "$TMP/view-ws.out" 2>&1 &
VIEW_WS=$!
for _ in $(seq 1 40); do
    grep -q '^OPEN' "$TMP/view-ws.out" 2>/dev/null && break
    sleep 0.1
done
grep -q '^OPEN' "$TMP/view-ws.out" || fail "只读 WS 未连接"

readonly_seen=0
for _ in $(seq 1 100); do
    clients=$(tmux list-clients -t "$SESSION" -F '#{client_readonly}' 2>/dev/null || true)
    if printf '%s\n' "$clients" | grep -qx '1'; then readonly_seen=1; break; fi
    sleep 0.1
done
[ "$readonly_seen" = 1 ] || fail "没有看到只读 tmux 客户端: ${clients:-<none>}"

echo "[tui-test] PASS: 主 cwd 正确，只读 attach 生效"
exit 0
