#!/bin/bash
# PortableZCodeAgent 共用配置：由其余脚本 source。
# 所有路径从本文件位置推导，可用环境变量覆盖，便于换机部署。
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

VAR_DIR=${PORTABLE_AGENT_VAR:-$ROOT/var}
PORT=${PORTABLE_AGENT_PORT:-8901}
BIND=${PORTABLE_AGENT_BIND:-127.0.0.1}

TTYD_BIN=${TTYD_BIN:-$ROOT/bin/ttyd}
INDEX_HTML=${TTYD_INDEX_HTML:-$ROOT/web/ttyd-index.html}
LAUNCHER=${PORTABLE_AGENT_LAUNCHER:-$ROOT/scripts/zcode-launch.sh}
APP_ENTRY=$ROOT/app/node_modules/zcode-app-cli/bin/zcode.js
PYTHON_BIN=${PYTHON_BIN:-$(command -v python3 2>/dev/null || echo /usr/bin/python3)}

# tmux 会话名。测试时可用 PORTABLE_AGENT_SESSION 隔离，不要在生产上随意改。
SESSION=${PORTABLE_AGENT_SESSION:-zcode}

# 新会话的起始目录。不能依赖 ttyd/watchdog 的 cwd（cron 从 / 启动），
# 否则 agent 的相对路径、git 检测、@ 文件补全和 /resume 都会从 / 开始。
WORKDIR=${PORTABLE_AGENT_WORKDIR:-$HOME}
if [ -z "$WORKDIR" ] || [ ! -d "$WORKDIR" ]; then
    WORKDIR=$HOME
fi

LOG=$VAR_DIR/ttyd.log
STATE=$VAR_DIR/.ttyd-zcode-detached-since
PGID_FILE=$VAR_DIR/.ttyd-zcode-pgid
LOCK=$VAR_DIR/.ttyd-watchdog.lock

# 只读观察实例（第二设备看进度，不能输入）。不占用主端口。
VIEW_ENABLED=${PORTABLE_AGENT_VIEW:-1}
VIEW_PORT=${PORTABLE_AGENT_VIEW_PORT:-8902}
case "$VIEW_PORT" in
    ''|*[!0-9]*) VIEW_PORT=8902 ;;
esac
[ "$VIEW_PORT" = "$PORT" ] && VIEW_ENABLED=0

# 强制接管：页面请求 /__pa_takeover_<token>，ttyd 会把路径写进日志，
# takeover-watch.py 监听日志并在校验 token 后重启 ttyd（tmux 会话不动）。
CONTROL_TOKEN_FILE=${PORTABLE_AGENT_CONTROL_TOKEN_FILE:-$VAR_DIR/.control-token}
TAKEOVER_LOG=$VAR_DIR/takeover.log
TAKEOVER_PID=$VAR_DIR/.takeover-watch.pid
TAKEOVER_LOCK=$VAR_DIR/.takeover.lock

# 手机/桌面文件上传：独立 loopback 端口，token 与接管相同；保存到
# WORKDIR/.pa-inbox（可用 PORTABLE_AGENT_UPLOAD_DIR 覆盖）。
UPLOAD_ENABLED=${PORTABLE_AGENT_UPLOAD:-1}
UPLOAD_PORT=${PORTABLE_AGENT_UPLOAD_PORT:-8903}
case "$UPLOAD_PORT" in
    ''|*[!0-9]*) UPLOAD_PORT=8903 ;;
esac
[ "$UPLOAD_PORT" = "$PORT" ] && UPLOAD_ENABLED=0
[ "$UPLOAD_PORT" = "$VIEW_PORT" ] && UPLOAD_ENABLED=0
UPLOAD_DIR=${PORTABLE_AGENT_UPLOAD_DIR:-$WORKDIR/.pa-inbox}
UPLOAD_MAX=${PORTABLE_AGENT_UPLOAD_MAX:-26214400}
case "$UPLOAD_MAX" in
    ''|*[!0-9]*) UPLOAD_MAX=26214400 ;;
esac
UPLOAD_PID=$VAR_DIR/.upload-server.pid
UPLOAD_LOG=$VAR_DIR/upload.log

# TUI 必须是 fullscreen 模式：regular 模式下 TUI 不使用鼠标、也没有自己的
# ScrollView，页面注入的 SGR 滚轮会被直接忽略（tmux 又占用了外层 alternate
# screen，xterm 原生 scrollback 同样不可用）。fullscreen 模式才有内部
# ScrollView + 鼠标上报，滚轮/触屏补丁才能真正滚动信息流。
TUI_MODE=${ZCODE_TUI_MODE:-fullscreen}
case "$TUI_MODE" in
    regular|fullscreen) ;;
    *) TUI_MODE=fullscreen ;;
esac

mkdir -p "$VAR_DIR"

# ---- Node.js 解析 ----
# zcode-app-cli 的 vendor runtime 依赖 node:sqlite（Node.js >= 22.19）。
# 不能只用 command -v node：supercronic 的 PATH 常常是 /usr/bin:/bin，
# 会解析到系统自带的 Node 20，TUI 启动几秒后就会因
# "No such built-in module: node:sqlite" 退出。
NODE_MIN_MAJOR=22
NODE_MIN_MINOR=19

node_is_supported() {
    [ -n "${1:-}" ] && [ -x "$1" ] || return 1
    "$1" -e '
const [major, minor] = process.versions.node.split(".").map(Number);
const minMajor = Number(process.argv[1]);
const minMinor = Number(process.argv[2]);
process.exit(major > minMajor || (major === minMajor && minor >= minMinor) ? 0 : 1);
' "$NODE_MIN_MAJOR" "$NODE_MIN_MINOR" >/dev/null 2>&1
}

if [ -n "${NODE_BIN:-}" ]; then
    # 显式指定优先；版本是否满足由 launcher/install 报错，不静默改写。
    :
elif [ -s "$VAR_DIR/.node-bin" ] \
    && node_is_supported "$(head -n1 "$VAR_DIR/.node-bin" 2>/dev/null)"; then
    # install.sh 记录的路径（换 node 后若失效会自动回落到下面的扫描）。
    # 注意：.node-bin 里存的是 node 的路径文本，不是可执行文件本身。
    NODE_BIN=$(head -n1 "$VAR_DIR/.node-bin")
else
    NODE_BIN=
    for _cand in \
        "$(command -v node 2>/dev/null || true)" \
        /usr/local/bin/node \
        /usr/bin/node \
        /opt/homebrew/bin/node \
        "$HOME/.local/bin/node" \
        "$HOME/bin/node" \
        "$HOME/.volta/bin/node" \
        "$HOME"/.nvm/versions/node/*/bin/node \
        "$HOME"/.local/share/fnm/node-versions/*/installation/bin/node; do
        if node_is_supported "$_cand"; then
            NODE_BIN=$_cand
            break
        fi
    done
    # 找不到满足版本要求的 node 时保留第一个可执行项，让上层给出明确报错
    [ -n "$NODE_BIN" ] || NODE_BIN=$(command -v node 2>/dev/null || true)
    [ -n "$NODE_BIN" ] || NODE_BIN=/usr/local/bin/node
fi
unset _cand

# ttyd/tmux/TUI/agent shell 使用的 PATH：Node 所在目录最优先，再补系统与
# 常见用户工具目录。tmux server 的环境可能来自很久以前，因此创建会话时
# 会显式传入这个 PATH。
AGENT_PATH=$(dirname "${NODE_BIN:-/usr/local/bin/node}")
for _dir in /usr/local/bin /usr/bin /bin /usr/local/games /usr/games \
            "$HOME/.local/bin" "$HOME/bin" "$HOME/.cargo/bin"; do
    case ":$AGENT_PATH:" in
        *":$_dir:"*) ;;
        *) [ -d "$_dir" ] && AGENT_PATH="$AGENT_PATH:$_dir" ;;
    esac
done
unset _dir

# 空闲计时钩子：只跟踪 zcode 会话本身。
# tmux 的 client-attached/client-detached 是全局钩子；旧版实现让设备上
# 其它 tmux 会话的 attach/detach 也会清空/重置计时文件，从而推迟回收。
# 这里用 if-shell 把作用域限定到 session_name == zcode，并借重复设置覆盖
# 旧版本留下的无保护钩子。
set_zcode_hooks() {
    command -v tmux >/dev/null 2>&1 || return 0
    local rm_cmd det_cmd
    printf -v rm_cmd 'rm -f %q' "$STATE"
    printf -v det_cmd 'date +%%s > %q' "$STATE"
    tmux set-hook -g client-attached \
        "if-shell -F '#{==:#{session_name},$SESSION}' 'run-shell \"$rm_cmd\"'" 2>/dev/null
    tmux set-hook -g client-detached \
        "if-shell -F '#{==:#{session_name},$SESSION}' 'run-shell \"$det_cmd\"'" 2>/dev/null
    # TUI 通过 DEC focus reporting 判断“用户是否正在看”。tmux 默认不转发
    # 焦点事件，会导致完成通知在用户盯着屏幕时也触发、硬件光标显示不准。
    tmux set-option -g focus-events on 2>/dev/null
    # 观察实例是只读 attach；不要让它的尺寸把主客户端挤小。
    tmux set-option -t "$SESSION" window-size largest 2>/dev/null
    tmux set-option -t "$SESSION" destroy-unattached off 2>/dev/null
}

# 列出可执行文件指向本项目 bin/ttyd 的进程。
# 不按命令行匹配：agent 的 shell 命令、编辑器等命令行里出现 ttyd 参数时
# 不会误判成“已有 ttyd 在跑”而跳过启动。
ttyd_pids() {
    local real p exe
    real=$(readlink -f "$TTYD_BIN" 2>/dev/null || echo "$TTYD_BIN")
    for p in $(pgrep -x ttyd 2>/dev/null); do
        exe=$(readlink "/proc/$p/exe" 2>/dev/null || true)
        case "$exe" in
            "$real"|"$real (deleted)") echo "$p" ;;
        esac
    done
}

# 只列出监听指定端口的本项目 ttyd。主实例和只读观察实例共用同一个二进制，
# 单实例判断必须按端口区分，不能把“观察实例在跑”误当成主实例。
ttyd_pids_for_port() {
    local want="$1" real p exe arg prev
    [ -n "$want" ] || return 0
    real=$(readlink -f "$TTYD_BIN" 2>/dev/null || echo "$TTYD_BIN")
    for p in $(pgrep -x ttyd 2>/dev/null); do
        exe=$(readlink "/proc/$p/exe" 2>/dev/null || true)
        case "$exe" in
            "$real"|"$real (deleted)") ;;
            *) continue ;;
        esac
        prev=
        while IFS= read -r -d '' arg; do
            case "$prev" in
                -p|--port) [ "$arg" = "$want" ] && { echo "$p"; break; } ;;
            esac
            case "$arg" in
                "-p$want"|"--port=$want") echo "$p"; break ;;
            esac
            prev=$arg
        done < "/proc/$p/cmdline" 2>/dev/null
    done
}

# 判断某个 ttyd 是否属于本 VAR_DIR 实例。多实例/测试同机运行时，
# 不能只按端口或二进制路径杀进程。旧版本启动的进程环境里没有
# PORTABLE_AGENT_VAR，返回 1（调用方自行决定是否按 cmdline 兜底）。
ttyd_owns_var() {
    local p="$1" var="$2"
    [ -n "$p" ] && [ -r "/proc/$p/environ" ] || return 1
    tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -qx "PORTABLE_AGENT_VAR=$var"
}

# ---- takeover token / watcher ----
# token 只在安装/重启时生成；页面构建时注入。不要把它提交到仓库。
ensure_control_token() {
    mkdir -p "$VAR_DIR"
    [ -s "$CONTROL_TOKEN_FILE" ] && return 0
    [ -n "$PYTHON_BIN" ] && [ -x "$PYTHON_BIN" ] || return 1
    local token
    token=$("$PYTHON_BIN" -c 'import secrets; print(secrets.token_hex(32))' 2>/dev/null) || return 1
    [ -n "$token" ] || return 1
    (umask 077; printf '%s\n' "$token" > "$CONTROL_TOKEN_FILE")
    chmod 600 "$CONTROL_TOKEN_FILE" 2>/dev/null || true
}

control_token() {
    head -n1 "$CONTROL_TOKEN_FILE" 2>/dev/null | tr -d '[:space:]'
}

pid_alive() {
    [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null
}

takeover_watcher_pids() {
    local p
    p=$(cat "$TAKEOVER_PID" 2>/dev/null || true)
    if pid_alive "$p"; then
        if tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'takeover-watch.py'; then
            echo "$p"
        fi
    fi
}

upload_server_pids() {
    local p
    p=$(cat "$UPLOAD_PID" 2>/dev/null || true)
    if pid_alive "$p"; then
        if tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'upload-server.py'; then
            echo "$p"
        fi
    fi
}
