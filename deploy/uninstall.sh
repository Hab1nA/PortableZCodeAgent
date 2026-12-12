#!/bin/bash
# 卸载 PortableZCodeAgent：移除 crontab 行、接管 watcher、ttyd（主 + 观察）
# 和本功能的 tmux 会话。默认保留项目文件与日志；--purge 额外删除 var/ 运行态。
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/config.sh
source "$ROOT/scripts/config.sh"

PURGE=0
[ "${1:-}" = "--purge" ] && PURGE=1

say() { echo "[uninstall] $*"; }

CRON_FILE=${CRON_FILE:-$HOME/.crontab}
if [ -f "$CRON_FILE" ]; then
    mkdir -p "$VAR_DIR"
    cp -a "$CRON_FILE" "$VAR_DIR/backup-$(date +%Y%m%d-%H%M%S)-crontab"
    TMP=$(mktemp)
    grep -v -E 'ttyd-watchdog\.sh|ZCode 网页终端保活' "$CRON_FILE" > "$TMP" || true
    # 原地覆盖，保持 inode 不变（supercronic -inotify 依赖它）
    cat "$TMP" > "$CRON_FILE"
    chmod 600 "$CRON_FILE"
    rm -f "$TMP"
    say "已从 $CRON_FILE 移除 watchdog 行"
fi

# 先停 watcher，避免它在我们清理 ttyd 时又触发接管。
for p in $(takeover_watcher_pids); do
    kill -TERM "$p" 2>/dev/null && say "已停止 takeover watcher (pid $p)"
done
rm -f "$TAKEOVER_PID" "$TAKEOVER_LOCK"

for p in $(upload_server_pids); do
    kill -TERM "$p" 2>/dev/null && say "已停止 upload server (pid $p)"
done
rm -f "$UPLOAD_PID" "$UPLOAD_PID.lock"

if tmux has-session -t "$SESSION" 2>/dev/null; then
    pane_pid=$(tmux display-message -p -t "$SESSION" '#{pane_pid}' 2>/dev/null)
    pgid=""
    if [ -n "$pane_pid" ]; then
        pgid=$(ps -o pgid= -p "$pane_pid" 2>/dev/null | tr -d ' ')
    fi
    tmux kill-session -t "$SESSION" 2>/dev/null || true
    if [ -n "$pgid" ] && [ "$pgid" = "$pane_pid" ]; then
        kill -TERM -- "-$pgid" 2>/dev/null || true
    elif [ -n "$pane_pid" ]; then
        pkill -TERM -P "$pane_pid" 2>/dev/null || true
        kill -TERM "$pane_pid" 2>/dev/null || true
    fi
    say "已回收 tmux 会话 $SESSION"
fi

# 主实例和只读观察实例按端口定位；再按 PORTABLE_AGENT_VAR 或 -I 路径确认是
# 本实例，避免同机多实例/测试时误杀。
pids=$(ttyd_pids_for_port "$PORT")
[ "$VIEW_PORT" != "$PORT" ] && pids="$pids $(ttyd_pids_for_port "$VIEW_PORT")"
for p in $pids; do
    if ttyd_owns_var "$p" "$VAR_DIR"; then
        kill -TERM "$p" 2>/dev/null && say "已停止 ttyd (pid $p)"
    elif tr '\0' '\n' < "/proc/$p/cmdline" 2>/dev/null | grep -Fqx "$INDEX_HTML"; then
        # 旧版本启动的 ttyd 环境里没有 PORTABLE_AGENT_VAR，用 -I 页面路径兜底。
        kill -TERM "$p" 2>/dev/null && say "已停止 ttyd (pid $p, legacy)"
    else
        say "跳过 pid $p（属于其它实例）"
    fi
done

rm -f "$STATE" "$PGID_FILE" "$LOCK"
if [ "$PURGE" = 1 ]; then
    rm -rf "$VAR_DIR"
    say "已删除 $VAR_DIR"
else
    say "运行态保留在 $VAR_DIR（--purge 可删除）"
fi
