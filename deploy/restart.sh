#!/bin/bash
# 重启本项目自己的 ttyd（主实例 + 只读观察实例）并刷新页面。
# 用于页面/参数/脚本修改后让改动生效；tmux 会话和 agent 不受影响。
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/config.sh
source "$ROOT/scripts/config.sh"

ensure_control_token >/dev/null 2>&1 || true
"$ROOT/web/build-index.sh" || {
    echo "[restart] 页面构建失败，请查看 web/build-index.sh" >&2
    exit 1
}

# 让 watchdog 用新代码重启 watcher（watcher 自己会重新读 token）。
for p in $(takeover_watcher_pids); do
    kill -TERM "$p" 2>/dev/null || true
done
# 上传服务也重启，加载新代码/新目录配置。
for p in $(upload_server_pids); do
    kill -TERM "$p" 2>/dev/null || true
done

killed=0
for p in $(ttyd_pids_for_port "$PORT") $(ttyd_pids_for_port "$VIEW_PORT"); do
    kill -TERM "$p" 2>/dev/null && killed=$((killed + 1))
done
[ "$killed" -gt 0 ] && echo "[restart] 已停止 $killed 个 ttyd"
sleep 1
"$ROOT/scripts/ttyd-watchdog.sh"
sleep 1
if [ -n "$(ttyd_pids_for_port "$PORT")" ]; then
    echo "[restart] ttyd 已重新启动 ($BIND:$PORT)"
else
    echo "[restart] ttyd 未启动，请查看 $LOG"
fi
if [ "$VIEW_ENABLED" = 1 ]; then
    if [ -n "$(ttyd_pids_for_port "$VIEW_PORT")" ]; then
        echo "[restart] 只读观察已重新启动 ($BIND:$VIEW_PORT)"
    else
        echo "[restart] 只读观察未启动，请查看 $LOG"
    fi
fi
