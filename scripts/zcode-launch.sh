#!/bin/bash
# zcode TUI 启动器（由 ttyd 按需 spawn，连接才有此进程，断开后保留在 tmux）。
# 官方 CLI 的 @zcode/tui 构建产物在所有官方分发渠道均缺失（2026-12 已知 bug：
# npm zcode-app-cli、Desktop deb、server release 三处的 tui 都是未构建源码），
# 故用第三方 zcode-app-cli（kingsword09/zcode-cli，pi-tui）——依赖完整，
# 共享 ~/.zcode 登录态与 ZCode agent runtime。
#
# 用 tmux 保活：浏览器切后台/断连（ttyd 会对子进程发 SIGHUP）时不杀会话，
# 重连自动 attach 原会话（含滚动历史）。无客户端且 TUI 无输出超过
# ZCODE_GRACE_MIN 分钟（默认 1440，即 24 小时）由 ttyd-watchdog.sh 回收。
# tmux 状态栏关闭：默认绿色状态栏会多出一行，终端里完全不需要。
#
# 用法：
#   zcode-launch.sh               主入口（可写）
#   zcode-launch.sh --read-only   只读观察入口（第二设备看进度，不能输入）
set -u
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

MODE=write
case "${1:-}" in
    ""|--write) ;;
    --read-only|-r) MODE=read ;;
    *) echo "zcode-launch: 未知参数 $1" >&2; sleep 2; exit 2 ;;
esac

# ttyd 由 cron/watchdog 从 / 启动；把 launcher 自己也切到工作目录，
# 保证 tmux 客户端 cwd、错误信息和 TUI 的起始目录一致。
cd "$WORKDIR" 2>/dev/null || true

# 用 tmux 钩子精确记录最后一个客户端离开的时刻：
# 每次 attach 清除计时，每次 detach 写入时间戳；watchdog 只做兜底轮询。
set_hooks() {
    set_zcode_hooks
}

attach_session() {
    if [ "$MODE" = read ]; then
        exec tmux attach -r -t "$SESSION"
    else
        exec tmux attach -t "$SESSION"
    fi
}

fail() {
    # ttyd 会在页面里显示 stderr；停 5 秒再退出，避免一闪而过。
    echo "zcode-launch: $*" >&2
    sleep 5
    exit 1
}

node_desc=$([ -x "$NODE_BIN" ] && "$NODE_BIN" -v 2>/dev/null || echo "未知")
[ -n "$NODE_BIN" ] && [ -x "$NODE_BIN" ] || fail "node 不存在（NODE_BIN=${NODE_BIN:-未设置}）"
node_is_supported "$NODE_BIN" || fail \
    "Node.js 版本过旧（$NODE_BIN $node_desc，需要 >= ${NODE_MIN_MAJOR}.${NODE_MIN_MINOR}；zcode runtime 需要 node:sqlite）"
[ -f "$APP_ENTRY" ] || fail "zcode-app-cli 入口不存在（APP_ENTRY=$APP_ENTRY）"

# 显式告诉 zcode-app-cli 用哪个 node 启动 vendor runtime；否则它使用
# process.execPath，可能落在系统自带的 Node 20 上。
export ZCODE_NODE=$NODE_BIN

if tmux has-session -t "$SESSION" 2>/dev/null; then
    set_hooks
    tmux set-option -t "$SESSION" status off 2>/dev/null
    # tmux 自身保持 mouse off：页面在 capture 阶段直接注入 SGR wheel。
    # 对已开启鼠标模式的 TUI，tmux 在 off 下仍会正常转发（已实测）；
    # 保持 off 可避免 tmux 自己的复制/选择逻辑介入鼠标语义。
    tmux set-option -t "$SESSION" mouse off 2>/dev/null
    attach_session
fi

printf -v cmd '%q %q' "$NODE_BIN" "$APP_ENTRY"
# tmux server 的环境来自首次启动它的进程（可能很旧/很干净），新建 pane
# 不一定继承当前 shell 的 PATH。这里给 TUI 显式传一份可用的 PATH 和
# ZCODE_NODE，保证 agent 的 bash 工具也能找到正确版本的 node。
printf -v pane_env 'PATH=%q ZCODE_NODE=%q ZCODE_TUI_MODE=%q' "$AGENT_PATH" "$NODE_BIN" "$TUI_MODE"
# 若 tmux server（或 launcher 自己）曾从某个 ZCode 会话里启动，环境会带上
# ZCODE_SESSION_ID / ZCODE_DATA_BASE_DIR 等变量，新 pane 会原样继承，
# 导致 TUI 挂到桌面 server 而不是本 tmux 进程组（回收不干净）。这里把
# server 全局环境与当前环境中的 ZCODE_* 全部剔除；ZCODE_NODE 由下面显式
# 覆盖，PATH 也显式给出。
unset_args=
zcode_names=$(
    { tmux show-environment -g 2>/dev/null | sed 's/^-\?\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/'
      compgen -e
    } | grep -x 'ZCODE_[A-Za-z0-9_]*' | grep -vx 'ZCODE_NODE' | sort -u
)
for _name in $zcode_names; do
    unset_args="$unset_args -u $_name"
done
unset _name

# -c "$WORKDIR"：新 pane 的起始目录。不能依赖 tmux server 的 cwd（cron
# 启动的 ttyd 在 /），否则 agent 的相对路径、git 检测、@ 文件补全和
# /resume（按 cwd 找最近会话）都会从根目录开始。
tmux new-session -d -s "$SESSION" -c "$WORKDIR" "env$unset_args $pane_env $cmd" \
  && set_hooks \
  && tmux set-option -t "$SESSION" status off \
  && tmux set-option -t "$SESSION" mouse off \
  && attach_session
