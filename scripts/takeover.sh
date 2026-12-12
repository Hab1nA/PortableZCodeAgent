#!/bin/bash
# 强制接管：释放主 ttyd 的 -m 1 槽位，让新设备能连上。
#
# 只重启主 ttyd；tmux 会话、agent runtime、只读观察实例都不动。
# 由 takeover-watch.py 在页面请求 /__pa_takeover_<token> 后调用。
set -u
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

log() { echo "[$(date '+%F %T')] $*" >> "$TAKEOVER_LOG"; }

# 串行化：多个页面同时点“接管”时只跑一次。
if command -v flock >/dev/null 2>&1; then
    exec 8>"$TAKEOVER_LOCK"
    flock -n 8 || { log "another takeover is already running"; exit 0; }
fi

MODE=${1:-restart}
case "$MODE" in
    restart|detach-only) ;;
    *) echo "usage: $0 [restart|detach-only]" >&2; exit 2 ;;
esac

log "takeover requested (mode=$MODE session=$SESSION port=$PORT)"

if [ "$MODE" = detach-only ]; then
    tmux detach-client -s "$SESSION" 2>/dev/null || true
    log "detached clients only"
    exit 0
fi

# 1) 结束主 ttyd。ttyd 会给它的子进程（tmux attach）发 SIGHUP；
#    tmux 客户端 detach，但 tmux server / pane / agent 继续运行。
for _try in 1 2 3 4 5 6 7 8 9 10; do
    pids=$(ttyd_pids_for_port "$PORT")
    [ -z "$pids" ] && break
    for _p in $pids; do
        # 先结束 ttyd 的子进程（tmux attach），确保旧客户端 detach。
        for _c in $(pgrep -P "$_p" 2>/dev/null); do
            kill -TERM "$_c" 2>/dev/null || true
        done
        kill -TERM "$_p" 2>/dev/null || true
    done
    sleep 0.2
done
pids=$(ttyd_pids_for_port "$PORT")
if [ -n "$pids" ]; then
    log "ttyd did not exit after TERM; sending KILL (pids=$pids)"
    for _p in $pids; do
        for _c in $(pgrep -P "$_p" 2>/dev/null); do
            kill -KILL "$_c" 2>/dev/null || true
        done
        kill -KILL "$_p" 2>/dev/null || true
    done
    sleep 0.2
fi
unset _try _p _c pids

# 2) 让 watchdog 立即把主 ttyd 拉起来。watchdog 可能正被 cron 占用
#    flock（通常 <1s），所以短重试而不是直接报错。
started=0
for _try in $(seq 1 40); do
    "$ROOT/scripts/ttyd-watchdog.sh" >/dev/null 2>&1 || true
    if [ -n "$(ttyd_pids_for_port "$PORT")" ]; then
        started=1
        break
    fi
    sleep 0.25
done
unset _try

if [ "$started" = 1 ]; then
    log "takeover complete; ttyd restarted on $BIND:$PORT"
    exit 0
fi

log "takeover failed: no ttyd on $BIND:$PORT after restart attempts"
exit 1
