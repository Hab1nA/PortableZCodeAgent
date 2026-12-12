#!/bin/bash
# ttyd 网页终端保活：supercronic 每分钟调用。
# [t]tyd 括号写法防 pgrep 匹配到调用方命令行。
#
# 本脚本只管理 Tailscale 设备经 ttyd 连接的 ZCode TUI 会话（tmux 名默认 "zcode"）。
# 硬性设计约束：
#   1. 单实例：主实例每端口一个 ttyd；tmux 会话默认一个；重连复用同一套
#      进程，绝不新起进程链；桌面端 ZCode server 拉起的其它会话不归本
#      脚本管理，也绝不按进程名全机扫杀。
#   2. 无设备连接且会话不活跃满 GRACE_MIN 分钟（默认 1440，即 24 小时）即回收。
#      “活跃”= TUI 仍在输出（tmux window_activity 前进）：agent 生成回答、
#      跑工具时 fullscreen TUI 的计时/状态会持续重绘，即使浏览器已断开也不
#      计入空闲，避免把正在干活的会话回收掉；TUI 完全静止后才开始计时。
#   3. 可选的只读观察实例（默认 8902）：第二台设备看进度，不能输入。
#   4. 强制接管 watcher：页面请求特殊路径，ttyd 写日志，watcher 校验 token
#      后重启主 ttyd，释放 -m 1 的占用槽位；tmux 会话和 agent 不受影响。
set -u
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

grace="${ZCODE_GRACE_MIN:-1440}"
case "$grace" in
    ''|*[!0-9]*) grace=1440 ;;
esac
LOG_MAX_BYTES=${PORTABLE_AGENT_LOG_MAX:-2097152}
case "$LOG_MAX_BYTES" in
    ''|*[!0-9]*) LOG_MAX_BYTES=2097152 ;;
esac

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

# 日志原地截断（ttyd 用 O_APPEND 持有 fd，rename 会让它继续写旧 inode）。
rotate_log() {
    [ -f "$LOG" ] || return 0
    local size
    size=$(wc -c < "$LOG" 2>/dev/null || echo 0)
    [ "$size" -gt "$LOG_MAX_BYTES" ] || return 0
    cp -f "$LOG" "$LOG.1" 2>/dev/null || true
    : > "$LOG"
}

# 进程组只在同一 boot 内可信：重启后 PID/PGID 会重新分配，不能拿旧文件
# 去杀一个恰好复用了该 PGID 的新进程组。
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || hostname 2>/dev/null || echo unknown)

# 防止并发执行（supercronic 与手动调用重叠）导致重复拉起 ttyd / 重复回收
if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK"
    flock -n 9 || exit 0
fi

rotate_log

# 只按进程组杀，不按进程名扫全机
kill_group() {
    local pgid="$1"
    [ -n "$pgid" ] || return 0
    pgrep -g "$pgid" >/dev/null 2>&1 && kill -TERM -- "-$pgid" 2>/dev/null
}

record_pgid() {
    local pane_pid="$1" pgid
    [ -n "$pane_pid" ] || return 0
    pgid=$(ps -o pgid= -p "$pane_pid" 2>/dev/null | tr -d ' ')
    [ -n "$pgid" ] && printf '%s %s\n' "$BOOT_ID" "$pgid" > "$PGID_FILE"
}

# 回收 tmux 会话：先记住 pane 的 PGID，kill-session 后再补刀整组，
# 保证 zcode-app-cli / zcode-cli / MCP 子进程不残留。
reap_session() {
    local reason="$1" pane_pid pgid=""
    pane_pid=$(tmux display-message -p -t "$SESSION" '#{pane_pid}' 2>/dev/null)
    if [ -n "$pane_pid" ]; then
        pgid=$(ps -o pgid= -p "$pane_pid" 2>/dev/null | tr -d ' ')
        record_pgid "$pane_pid"
    fi
    tmux kill-session -t "$SESSION" 2>/dev/null
    [ -n "$pgid" ] && kill_group "$pgid"
    rm -f "$STATE"
    log "reaped tmux session $SESSION ($reason)"
}

# tmux 会话已不存在时，清理上次异常退出可能留下的本会话进程组。
# PGID 在组内还有进程时不会被系统复用，boot_id 匹配即可确认是本机的旧
# 进程组，因此可以整组清理（组里可能包含不含 "zcode" 字样的 agent shell）。
cleanup_orphan_group() {
    [ -f "$PGID_FILE" ] || return 0
    local boot pgid pids
    read -r boot pgid < "$PGID_FILE" 2>/dev/null || true
    rm -f "$PGID_FILE"
    [ -n "${pgid:-}" ] || return 0
    [ "${boot:-}" = "$BOOT_ID" ] || return 0
    pids=$(pgrep -g "$pgid" 2>/dev/null) || return 0
    [ -n "$pids" ] || return 0
    kill_group "$pgid"
    log "reaped orphan process group $pgid"
}

# 会话已存在、但 PGID_FILE 还记录着上一个会话的进程组（例如 tmux server
# 异常退出后很快重建了新会话）：同 boot 内该 PGID 还有进程就仍是旧组，
# 整组清掉，避免上一轮 runtime/MCP 残留。
cleanup_stale_group() {
    local current="$1" boot old pids
    [ -n "$current" ] && [ -f "$PGID_FILE" ] || return 0
    read -r boot old < "$PGID_FILE" 2>/dev/null || true
    [ -n "${old:-}" ] || return 0
    [ "$old" = "$current" ] && return 0
    [ "${boot:-}" = "$BOOT_ID" ] || return 0
    pids=$(pgrep -g "$old" 2>/dev/null) || return 0
    [ -n "$pids" ] || return 0
    kill_group "$old"
    log "reaped stale process group $old"
}

# ---- 管理 tmux 会话（无论 ttyd 是否在，闲置回收规则都要生效） ----
if tmux has-session -t "$SESSION" 2>/dev/null; then
    # 钩子兜底（launcher 已设置；tmux server 重建后这里补上）
    set_zcode_hooks

    pane_pid=$(tmux display-message -p -t "$SESSION" '#{pane_pid}' 2>/dev/null)
    pane_pgid=$(ps -o pgid= -p "$pane_pid" 2>/dev/null | tr -d ' ')
    cleanup_stale_group "$pane_pgid"
    record_pgid "$pane_pid"

    # 新会话不复用上一次会话遗留的断开计时
    created=$(tmux display-message -p -t "$SESSION" '#{session_created}' 2>/dev/null)
    if [ -f "$STATE" ] && [ -n "$created" ]; then
        since_old=$(cat "$STATE" 2>/dev/null || echo 0)
        case "$since_old" in ''|*[!0-9]*) since_old=0 ;; esac
        [ "$created" -gt "$since_old" ] && rm -f "$STATE"
    fi

    att=$(tmux display-message -p -t "$SESSION" '#{session_attached}' 2>/dev/null)
    now=$(date +%s)
    if [ "${att:-0}" -gt 0 ]; then
        rm -f "$STATE"
    else
        # 无客户端附着：从钩子记录的断开时刻（或首次观察到 att=0）开始计时
        [ -f "$STATE" ] || date +%s > "$STATE"
        since=$(cat "$STATE" 2>/dev/null)
        case "$since" in ''|*[!0-9]*) since=$now ;; esac

        # 活跃判定：TUI 最近一次输出（tmux window_activity）晚于计时起点，
        # 说明 agent 仍在工作/重绘——把计时起点推到最近一次输出。这样即使
        # 浏览器已断开，长回答、长工具调用也不会在 GRACE_MIN 内被误杀；TUI
        # 完全静止超过 GRACE_MIN 才回收。window_activity 不可用时退回纯连接计时。
        wact=$(tmux display-message -p -t "$SESSION" '#{window_activity}' 2>/dev/null)
        case "$wact" in ''|*[!0-9]*) wact= ;; esac
        if [ -n "$wact" ] && [ "$wact" -gt "$since" ]; then
            since=$wact
            printf '%s\n' "$since" > "$STATE"
        fi

        if [ $((now - since)) -ge $((grace * 60)) ]; then
            reap_session "no client and no output for $((now - since))s"
        fi
    fi
else
    rm -f "$STATE"
    cleanup_orphan_group
fi

# ---- 启动辅助 ----
# 把与部署相关的环境显式传给 ttyd 子进程。watchdog 由 cron 用极简环境启动，
# 测试/多实例部署又依赖这些覆盖值；不传的话 launcher 会回落到默认端口/会话。
child_env=(
    HOME="${HOME:-/home/$(id -un)}"
    USER="${USER:-$(id -un)}"
    LOGNAME="${LOGNAME:-${USER:-$(id -un)}}"
    SHELL=/bin/bash
    PATH="$AGENT_PATH"
    LANG="${LANG:-zh_CN.UTF-8}"
    LANGUAGE="${LANGUAGE:-zh_CN:zh}"
    TERM=xterm-256color
    NODE_BIN="$NODE_BIN"
    ZCODE_NODE="$NODE_BIN"
    ZCODE_TUI_MODE="$TUI_MODE"
    PORTABLE_AGENT_VAR="$VAR_DIR"
)
for _var in PORTABLE_AGENT_PORT PORTABLE_AGENT_BIND \
            PORTABLE_AGENT_SESSION PORTABLE_AGENT_WORKDIR \
            PORTABLE_AGENT_VIEW PORTABLE_AGENT_VIEW_PORT \
            PORTABLE_AGENT_CONTROL_TOKEN_FILE \
            TTYD_BIN TTYD_INDEX_HTML; do
    [ -n "${!_var:-}" ] && child_env+=("$_var=${!_var}")
done
unset _var

ensure_control_token || log "warning: cannot create takeover token (python3 missing?)"

readiness_ok() {
    [ -x "$TTYD_BIN" ] && [ -f "$INDEX_HTML" ] && [ -x "$LAUNCHER" ]
}

start_ttyd() {
    local port="$1" mode="$2" logmsg="$3"
    if ! readiness_ok; then
        log "missing ttyd/index/launcher, skip $mode (TTYD_BIN=$TTYD_BIN INDEX=$INDEX_HTML)"
        return 1
    fi
    if [ -z "$NODE_BIN" ] || [ ! -x "$NODE_BIN" ]; then
        log "node not found, skip $mode (NODE_BIN=${NODE_BIN:-未设置})"
        return 1
    fi
    local args=(-i "$BIND" -p "$port" -O -t fontSize=16 -w "$WORKDIR"
                -I "$INDEX_HTML")
    if [ "$mode" = main ]; then
        args+=(-m 1 -W)
    else
        args+=(-m 4)
    fi
    local cmd_args=("$LAUNCHER")
    [ "$mode" = view ] && cmd_args+=("--read-only")
    setsid nohup env -i "${child_env[@]}" \
        "$TTYD_BIN" "${args[@]}" "${cmd_args[@]}" >> "$LOG" 2>&1 9>&- &
    log "started $logmsg on $BIND:$port (node=$NODE_BIN $("$NODE_BIN" -v 2>/dev/null || echo unknown))"
    return 0
}

# ---- 主实例 ----
if [ -z "$(ttyd_pids_for_port "$PORT")" ]; then
    start_ttyd "$PORT" main "ttyd"
fi

# ---- 只读观察实例 ----
if [ "$VIEW_ENABLED" = 1 ]; then
    if [ -z "$(ttyd_pids_for_port "$VIEW_PORT")" ]; then
        start_ttyd "$VIEW_PORT" view "read-only viewer"
    fi
else
    for _p in $(ttyd_pids_for_port "$VIEW_PORT"); do
        if ttyd_owns_var "$_p" "$VAR_DIR"; then
            kill -TERM "$_p" 2>/dev/null && log "stopped read-only viewer pid $_p (disabled)"
        else
            log "skip viewer pid $_p from a different VAR_DIR"
        fi
    done
    unset _p
fi

# ---- 文件上传实例 ----
# 页面把文件 base64 POST 到 loopback 的 upload-server，保存到 WORKDIR/.pa-inbox。
if [ "$UPLOAD_ENABLED" = 1 ]; then
    if [ -z "$(upload_server_pids)" ]; then
        if [ -n "$PYTHON_BIN" ] && [ -x "$PYTHON_BIN" ]; then
            setsid nohup env -i \
                HOME="${HOME:-/home/$(id -un)}" \
                USER="${USER:-$(id -un)}" \
                PATH="$AGENT_PATH" \
                LANG=C.UTF-8 \
                PA_ROOT="$ROOT" \
                PA_VAR="$VAR_DIR" \
                PA_TOKEN_FILE="$CONTROL_TOKEN_FILE" \
                PA_UPLOAD_DIR="$UPLOAD_DIR" \
                PA_WORKDIR="$WORKDIR" \
                PA_PAGE_PORT="$PORT" \
                PA_BIND="$BIND" \
                PA_UPLOAD_PORT="$UPLOAD_PORT" \
                PA_UPLOAD_MAX="$UPLOAD_MAX" \
                PA_PID_FILE="$UPLOAD_PID" \
                "$PYTHON_BIN" "$ROOT/scripts/upload-server.py" >> "$UPLOAD_LOG" 2>&1 9>&- &
            log "started upload server on $BIND:$UPLOAD_PORT (dir=$UPLOAD_DIR)"
        else
            log "python3 missing, skip upload server"
        fi
    fi
else
    for _p in $(upload_server_pids); do
        kill -TERM "$_p" 2>/dev/null && log "stopped upload server pid $_p (disabled)"
    done
    unset _p
fi

# ---- 强制接管 watcher ----
# 页面请求 /__pa_takeover_<token>；ttyd 以 404 记录路径，watcher 解析日志。
# watcher 不监听额外端口，因此不需要改 tailscaled 的入站转发规则。
start_takeover_watcher() {
    [ -n "$(takeover_watcher_pids)" ] && return 0
    if [ ! -s "$CONTROL_TOKEN_FILE" ]; then
        log "takeover token missing, skip watcher"
        return 0
    fi
    if [ -z "$PYTHON_BIN" ] || [ ! -x "$PYTHON_BIN" ]; then
        log "python3 missing, skip takeover watcher"
        return 0
    fi
    rm -f "$TAKEOVER_PID"
    setsid nohup env -i \
        HOME="${HOME:-/home/$(id -un)}" \
        USER="${USER:-$(id -un)}" \
        LOGNAME="${LOGNAME:-${USER:-$(id -un)}}" \
        PATH="$AGENT_PATH" \
        LANG=C.UTF-8 \
        PA_ROOT="$ROOT" \
        PA_VAR="$VAR_DIR" \
        PA_TTYD_LOG="$LOG" \
        PA_TOKEN_FILE="$CONTROL_TOKEN_FILE" \
        PA_SESSION="$SESSION" \
        PA_TAKEOVER_LOG="$TAKEOVER_LOG" \
        PA_PID_FILE="$TAKEOVER_PID" \
        PA_LOCK_FILE="$TAKEOVER_LOCK" \
        PA_TAKEOVER_SCRIPT="$ROOT/scripts/takeover.sh" \
        PA_TTYD_PORT="$PORT" \
        PORTABLE_AGENT_VAR="$VAR_DIR" \
        PORTABLE_AGENT_PORT="$PORT" \
        PORTABLE_AGENT_SESSION="$SESSION" \
        PORTABLE_AGENT_WORKDIR="$WORKDIR" \
        PORTABLE_AGENT_VIEW="$VIEW_ENABLED" \
        PORTABLE_AGENT_VIEW_PORT="$VIEW_PORT" \
        PORTABLE_AGENT_CONTROL_TOKEN_FILE="$CONTROL_TOKEN_FILE" \
        TTYD_BIN="$TTYD_BIN" \
        TTYD_INDEX_HTML="$INDEX_HTML" \
        "$PYTHON_BIN" "$ROOT/scripts/takeover-watch.py" >> "$TAKEOVER_LOG" 2>&1 9>&- &
    log "started takeover watcher"
}
start_takeover_watcher
