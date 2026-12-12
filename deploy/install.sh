#!/bin/bash
# PortableZCodeAgent 安装/更新：检查依赖 → 补 npm 依赖 → 生成页面/token →
# 写 crontab → 启动 watchdog（主实例 + 只读观察 + 接管 watcher）。
# 可重复执行：crontab 中本功能的行会被替换而不是重复追加。
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/config.sh
source "$ROOT/scripts/config.sh"

say() { echo "[install] $*"; }
die() { echo "[install] 错误: $*" >&2; exit 1; }

for c in bash tmux flock setsid pgrep pkill ps date tr grep sed sort cat rm cp wc tail readlink python3 seq; do
    command -v "$c" >/dev/null 2>&1 || die "缺少命令: $c"
done

[ -x "$NODE_BIN" ] || die "node 不可用（NODE_BIN=$NODE_BIN）"
"$NODE_BIN" -e '
const [a, b] = process.versions.node.split(".").map(Number);
if (a < 22 || (a === 22 && b < 19)) {
  console.error(`需要 Node.js >= 22.19，当前 ${process.versions.node}`);
  process.exit(1);
}
' || die "Node.js 版本不满足要求"

if [ ! -f "$APP_ENTRY" ]; then
    command -v npm >/dev/null 2>&1 || die "缺少 app/node_modules 且找不到 npm"
    say "安装 npm 依赖（npm ci）…"
    (cd "$ROOT/app" && npm ci --omit=dev)
fi
[ -f "$APP_ENTRY" ] || die "zcode-app-cli 入口不存在: $APP_ENTRY"

# 记录解析结果：watchdog 由 supercronic 用极简 PATH 调起，下次仍能找到
# 同一份满足版本要求的 Node（/usr/bin/node 可能只有 20）。
mkdir -p "$VAR_DIR"
printf '%s\n' "$NODE_BIN" > "$VAR_DIR/.node-bin"
say "Node: $NODE_BIN ($("$NODE_BIN" -v 2>/dev/null || echo unknown))"
say "工作目录: $WORKDIR"
[ -d "$WORKDIR" ] || die "PORTABLE_AGENT_WORKDIR 不存在: $WORKDIR"

# takeover token：页面构建时注入；token 只存本机 var/，不入库。
ensure_control_token || say "警告: 无法生成 takeover token（python3 不可用），强制接管将不可用"

chmod +x "$ROOT/bin/ttyd" "$ROOT/scripts/"*.sh "$ROOT/scripts/takeover-watch.py" \
    "$ROOT/web/build-index.sh"
say "拼装 ttyd 页面…"
"$ROOT/web/build-index.sh"

CRON_FILE=${CRON_FILE:-$HOME/.crontab}
mkdir -p "$VAR_DIR"
if [ -f "$CRON_FILE" ]; then
    cp -a "$CRON_FILE" "$VAR_DIR/backup-$(date +%Y%m%d-%H%M%S)-crontab"
fi
touch "$CRON_FILE"
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
# 替换旧版（任意路径）的 ttyd-watchdog 行和注释，保留其余任务
grep -v -E 'ttyd-watchdog\.sh|ZCode 网页终端保活' "$CRON_FILE" > "$TMP" || true
# 确保末尾有换行，但不再额外插入空行（重复安装不会累积空行）
[ -s "$TMP" ] && [ -n "$(tail -c 1 "$TMP")" ] && echo >> "$TMP"
cat >> "$TMP" <<EOF
# ZCode 网页终端保活：ttyd + 孤儿会话收割（1 分钟内自愈）
* * * * * $ROOT/scripts/ttyd-watchdog.sh >/dev/null 2>&1
EOF
# 原地覆盖，保持 inode 不变：supercronic -inotify 对“文件被重命名替换”会 fatal
cat "$TMP" > "$CRON_FILE"
chmod 600 "$CRON_FILE"
say "已更新 $CRON_FILE"

if ! pgrep -f '[s]upercronic' >/dev/null 2>&1; then
    say "警告: 未检测到 supercronic；crontab 不会自动执行，需先启动它。"
    say "      可运行 deploy/boot.sh，或参见 README 的“开机自启”一节。"
fi

"$ROOT/scripts/ttyd-watchdog.sh"
for _ in {1..20}; do
    [ -n "$(ttyd_pids_for_port "$PORT")" ] && break
    sleep 0.25
done

if [ -n "$(ttyd_pids_for_port "$PORT")" ]; then
    say "ttyd 正在监听 $BIND:$PORT"
else
    say "ttyd 未运行，请查看 $LOG"
fi
if [ "$VIEW_ENABLED" = 1 ]; then
    for _ in {1..20}; do
        [ -n "$(ttyd_pids_for_port "$VIEW_PORT")" ] && break
        sleep 0.25
    done
    if [ -n "$(ttyd_pids_for_port "$VIEW_PORT")" ]; then
        say "只读观察实例正在监听 $BIND:$VIEW_PORT"
    else
        say "只读观察实例未运行，请查看 $LOG"
    fi
fi
if [ "$UPLOAD_ENABLED" = 1 ]; then
    for _ in {1..20}; do
        [ -n "$(upload_server_pids)" ] && break
        sleep 0.25
    done
    if [ -n "$(upload_server_pids)" ]; then
        say "文件上传服务正在监听 $BIND:$UPLOAD_PORT（保存到 $UPLOAD_DIR）"
    else
        say "文件上传服务未运行，请查看 $UPLOAD_LOG"
    fi
fi

IP=$(tailscale ip -4 2>/dev/null | head -n1 || true)
say "完成。访问: http://${IP:-<tailnet-ip>}:$PORT/"
[ "$VIEW_ENABLED" = 1 ] && say "只读观察: http://${IP:-<tailnet-ip>}:$VIEW_PORT/"
say "自检: ./scripts/selftest.sh"
say "日志: $LOG"
