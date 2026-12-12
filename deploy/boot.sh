#!/bin/bash
# 开机自启入口：确保 supercronic 在跑，并立即执行一次 watchdog。
#
# 本脚本由设备的 boot hook 调用（Android/Magisk/Termux:Boot/自定义 init），
# 不是由 crontab 调用。可以重复执行。
#
# 用法：
#   deploy/boot.sh
#   SUPERCRONIC_BIN=/usr/local/bin/supercronic deploy/boot.sh
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/config.sh
source "$ROOT/scripts/config.sh"

say() { echo "[boot] $*"; }

CRON_FILE=${CRON_FILE:-$HOME/.crontab}
SUPERCRONIC_BIN=${SUPERCRONIC_BIN:-$(command -v supercronic 2>/dev/null || echo /usr/local/bin/supercronic)}
SC_LOG=${SUPERCRONIC_LOG:-$HOME/logs/supercronic.log}

if pgrep -f '[s]upercronic' >/dev/null 2>&1; then
    say "supercronic 已在运行"
else
    if [ ! -x "$SUPERCRONIC_BIN" ]; then
        say "警告: 找不到 supercronic（$SUPERCRONIC_BIN），定时保活不会生效"
    elif [ ! -f "$CRON_FILE" ]; then
        say "警告: crontab 不存在（$CRON_FILE），请先运行 deploy/install.sh"
    else
        mkdir -p "$(dirname "$SC_LOG")"
        setsid nohup "$SUPERCRONIC_BIN" -inotify -passthrough-logs "$CRON_FILE" \
            >> "$SC_LOG" 2>&1 &
        say "已启动 supercronic: $SUPERCRONIC_BIN"
    fi
fi

# 立即拉起 ttyd / watcher，不用等下一分钟。
"$ROOT/scripts/ttyd-watchdog.sh"
if [ "$VIEW_ENABLED" = 1 ]; then
    say "watchdog 已执行；主实例端口 $PORT，只读观察端口 $VIEW_PORT"
else
    say "watchdog 已执行；主实例端口 $PORT，只读观察已禁用"
fi
