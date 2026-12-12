#!/bin/bash
# PortableZCodeAgent 自检：部署后/改页面后跑一遍。
# 只读检查为主；唯一会启动的是临时端口上的 /bin/cat ttyd（用完即杀），
# 不会触碰主 tmux 会话和正在运行的 agent。
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=./config.sh
source "$ROOT/scripts/config.sh"

FAIL=0
WARN=0
ok()   { printf '[ ok ] %s\n' "$*"; }
warn() { printf '[warn] %s\n' "$*"; WARN=$((WARN + 1)); }
fail() { printf '[fail] %s\n' "$*"; FAIL=$((FAIL + 1)); }

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || { fail "缺少命令: $1"; return 1; }
}

need_cmd curl || true
[ -x "$PYTHON_BIN" ] || fail "python3 不可用: $PYTHON_BIN"
[ -x "$TTYD_BIN" ] || fail "ttyd 不可执行: $TTYD_BIN"
[ -f "$APP_ENTRY" ] || fail "zcode-app-cli 入口不存在: $APP_ENTRY"
[ -f "$INDEX_HTML" ] || fail "页面不存在: $INDEX_HTML（先运行 deploy/install.sh）"
[ -d "$WORKDIR" ] || fail "WORKDIR 不存在: $WORKDIR"

echo "== 配置/NODE =="
if node_is_supported "$NODE_BIN"; then
    ok "Node: $NODE_BIN ($("$NODE_BIN" -v 2>/dev/null))"
else
    fail "Node 不满足 >= ${NODE_MIN_MAJOR}.${NODE_MIN_MINOR}: ${NODE_BIN:-未设置}"
fi
if [ -f "$VAR_DIR/.node-bin" ]; then
    recorded=$(head -n1 "$VAR_DIR/.node-bin" 2>/dev/null || true)
    if node_is_supported "$recorded"; then
        ok ".node-bin 记录可用: $recorded"
    else
        fail ".node-bin 记录不可用: ${recorded:-空}（install.sh 会重写）"
    fi
fi
ok "WORKDIR: $WORKDIR"
ok "SESSION: $SESSION"

echo "== token =="
if [ -s "$CONTROL_TOKEN_FILE" ]; then
    tok=$(control_token)
    if [ "${#tok}" -ge 32 ]; then
        ok "takeover token 存在（${#tok} 字符）"
    else
        warn "takeover token 过短"
    fi
    mode=$(stat -c '%a' "$CONTROL_TOKEN_FILE" 2>/dev/null || echo '?')
    [ "$mode" = 600 ] && ok "token 权限 600" || warn "token 权限是 $mode（建议 600）"
else
    warn "takeover token 缺失；强制接管不可用（运行 deploy/install.sh）"
fi

echo "== 主 ttyd =="
main_pids=$(ttyd_pids_for_port "$PORT")
main_count=$(printf '%s\n' $main_pids | grep -c . || true)
if [ "${main_count:-0}" -eq 1 ]; then
    ok "主 ttyd 单实例 pid=$main_pids（$BIND:$PORT）"
elif [ "${main_count:-0}" -eq 0 ]; then
    fail "主 ttyd 未运行（$BIND:$PORT）"
else
    fail "主 ttyd 有多个实例: $main_pids"
fi
if curl -fsS -o /dev/null "http://127.0.0.1:$PORT/"; then
    ok "页面 HTTP 200"
else
    fail "页面 HTTP 不可用: http://127.0.0.1:$PORT/"
fi
if [ -f "$INDEX_HTML" ]; then
    for marker in 'pa-tv' 'registerOscHandler(52' 'vk-busy-takeover' '__paMaybeReconnect'; do
        if grep -qF "$marker" "$INDEX_HTML"; then
            ok "页面补丁标记: $marker"
        else
            fail "页面缺少补丁标记: $marker（重新 build-index.sh）"
        fi
    done
    if [ -s "$CONTROL_TOKEN_FILE" ]; then
        tok=$(control_token)
        if grep -qF "content=\"$tok\"" "$INDEX_HTML"; then
            ok "页面已注入 takeover token"
        else
            fail "页面 token 与 $CONTROL_TOKEN_FILE 不一致（运行 deploy/restart.sh）"
        fi
    fi
fi
tok_json=$(curl -fsS "http://127.0.0.1:$PORT/token" 2>/dev/null || true)
if printf '%s' "$tok_json" | "$PYTHON_BIN" -c 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1; then
    ok "/token 返回合法 JSON"
else
    fail "/token 返回异常: ${tok_json:0:80}"
fi

echo "== tmux 会话 =="
if tmux has-session -t "$SESSION" 2>/dev/null; then
    pane_path=$(tmux display-message -p -t "$SESSION" '#{pane_current_path}' 2>/dev/null || true)
    if [ "$pane_path" = "$WORKDIR" ]; then
        ok "会话 cwd: $pane_path"
    else
        warn "当前会话 cwd=$pane_path（旧会话；新会话会使用 $WORKDIR）"
    fi
    mouse=$(tmux show-options -t "$SESSION" -v mouse 2>/dev/null || true)
    [ "$mouse" = off ] && ok "tmux mouse off" || warn "tmux mouse=$mouse（应为 off）"
    focus=$(tmux show-options -g -v focus-events 2>/dev/null || true)
    [ "$focus" = on ] && ok "tmux focus-events on" || warn "tmux focus-events=$focus（应为 on）"
else
    warn "tmux 会话 $SESSION 尚未创建（首次连接时创建）"
fi

echo "== 只读观察实例 =="
if [ "$VIEW_ENABLED" = 1 ]; then
    view_pids=$(ttyd_pids_for_port "$VIEW_PORT")
    view_count=$(printf '%s\n' $view_pids | grep -c . || true)
    if [ "${view_count:-0}" -eq 1 ]; then
        ok "观察实例 pid=$view_pids（$BIND:$VIEW_PORT）"
        args=$(tr '\0' ' ' < "/proc/$view_pids/cmdline" 2>/dev/null || true)
        case " $args " in
            *" -W "*) fail "观察实例意外启用了 -W（应为只读）" ;;
            *) ok "观察实例未启用 -W" ;;
        esac
    else
        fail "观察实例未运行或重复（port $VIEW_PORT, pids=$view_pids）"
    fi
    if curl -fsS -o /dev/null "http://127.0.0.1:$VIEW_PORT/"; then
        ok "观察页面 HTTP 200"
    else
        fail "观察页面 HTTP 不可用: http://127.0.0.1:$VIEW_PORT/"
    fi
else
    ok "只读观察已禁用（PORTABLE_AGENT_VIEW=0）"
fi

echo "== takeover watcher =="
watcher=$(takeover_watcher_pids)
if [ -n "$watcher" ]; then
    ok "watcher pid=$watcher"
else
    fail "takeover watcher 未运行"
fi

echo "== 文件上传实例 =="
if [ "$UPLOAD_ENABLED" = 1 ]; then
    upload_pid=$(upload_server_pids)
    if [ -n "$upload_pid" ]; then
        ok "upload server pid=$upload_pid（$BIND:$UPLOAD_PORT）"
    else
        fail "upload server 未运行（$BIND:$UPLOAD_PORT）"
    fi
    if curl -fsS -o /dev/null "http://127.0.0.1:$UPLOAD_PORT/health"; then
        ok "upload /health 可用"
    else
        fail "upload /health 不可用: http://127.0.0.1:$UPLOAD_PORT/health"
    fi
    if [ -f "$INDEX_HTML" ] && grep -qF 'name="pa-upload-port"' "$INDEX_HTML"; then
        ok "页面已注入 upload 端口"
    else
        fail "页面缺少 pa-upload-port（运行 deploy/restart.sh）"
    fi
else
    ok "文件上传已禁用（PORTABLE_AGENT_UPLOAD=0 或端口冲突）"
fi

echo "== 定时任务 =="
CRON_FILE=${CRON_FILE:-$HOME/.crontab}
if [ -f "$CRON_FILE" ] && grep -qF "$ROOT/scripts/ttyd-watchdog.sh" "$CRON_FILE"; then
    ok "crontab 已包含 watchdog"
else
    fail "crontab 缺少 watchdog（运行 deploy/install.sh）"
fi
if pgrep -f '[s]upercronic' >/dev/null 2>&1; then
    ok "supercronic 正在运行"
else
    warn "supercronic 未运行；定时保活不会生效（deploy/boot.sh）"
fi

echo "== ttyd 功能探针（临时端口 /bin/cat） =="
if [ -x "$TTYD_BIN" ] && [ -f "$INDEX_HTML" ] && command -v curl >/dev/null 2>&1; then
    TMP=$(mktemp -d "${TMPDIR:-/tmp}/pa-selftest.XXXXXX")
    TEST_PID=
    cleanup() {
        [ -n "$TEST_PID" ] && kill "$TEST_PID" 2>/dev/null || true
        rm -rf "$TMP"
    }
    trap cleanup EXIT
    TP=$("$PYTHON_BIN" -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
    "$TTYD_BIN" -i 127.0.0.1 -p "$TP" -m 1 -W -O -I "$INDEX_HTML" /bin/cat \
        >> "$TMP/ttyd.log" 2>&1 &
    TEST_PID=$!
    ready=0
    for _ in $(seq 1 30); do
        if curl -fsS -o /dev/null "http://127.0.0.1:$TP/"; then ready=1; break; fi
        sleep 0.1
    done
    if [ "$ready" = 1 ]; then
        TOKEN=$("$PYTHON_BIN" -c 'import json,sys,urllib.request; print(json.load(urllib.request.urlopen(sys.argv[1]))["token"])' \
            "http://127.0.0.1:$TP/token" 2>/dev/null || true)
        if "$NODE_BIN" "$ROOT/scripts/ws-probe.mjs" "ws://127.0.0.1:$TP/ws" "$TOKEN" both \
            "http://127.0.0.1:$TP" >/dev/null 2>&1; then
            ok "WS 握手成功，-m 1 正确拒绝第二客户端"
        else
            fail "WS 握手/单客户端测试失败"
        fi
        if "$NODE_BIN" "$ROOT/scripts/ws-probe.mjs" "ws://127.0.0.1:$TP/ws" "$TOKEN" reject \
            "http://evil.example" >/dev/null 2>&1; then
            ok "-O 拒绝了跨源 WebSocket"
        else
            fail "-O 跨源 WebSocket 未被拒绝"
        fi
    else
        fail "临时 ttyd 未能在端口 $TP 启动"
    fi
    cleanup
    trap - EXIT
else
    warn "跳过 ttyd 功能探针（ttyd/index/curl 不可用）"
fi

echo
if [ "$FAIL" -gt 0 ]; then
    echo "结果: $FAIL 项失败, $WARN 项警告"
    exit 1
fi
echo "结果: 全部通过（$WARN 项警告）"
exit 0
