#!/bin/bash
# 备份 ~/.zcode 中真正需要恢复的数据：会话数据库、配置、skills/agents。
# 默认不备份 700MB 的 server/releases、93MB 的 plugins 和缓存目录。
#
# 用法：
#   deploy/backup.sh                      # 会话 + 配置 + skills（含登录凭据）
#   deploy/backup.sh --no-credentials     # 不含凭据（更安全）
#   deploy/backup.sh --sessions-only      # 只备份会话数据库
#   deploy/backup.sh --with-plugins       # 额外备份 cli/plugins
#   deploy/backup.sh --output /path/x.tgz
#
# 恢复：停止 ttyd/tmux 后把归档解到 $HOME（归档内是 ./.zcode/... 路径）。
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/config.sh
source "$ROOT/scripts/config.sh"

ZCODE_HOME=${ZCODE_HOME:-$HOME/.zcode}
OUT_DIR=${OUT_DIR:-$VAR_DIR/backup}
STAMP=$(date +%Y%m%d-%H%M%S)
OUT=${OUT:-$OUT_DIR/zcode-backup-$STAMP.tar.gz}
WITH_CREDS=1
SESSIONS_ONLY=0
WITH_PLUGINS=0

while [ $# -gt 0 ]; do
    case "$1" in
        --no-credentials) WITH_CREDS=0 ;;
        --sessions-only) SESSIONS_ONLY=1 ;;
        --with-plugins) WITH_PLUGINS=1 ;;
        --output) shift; OUT=$1 ;;
        -h|--help)
            sed -n '2,18p' "$0"
            exit 0
            ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

[ -d "$ZCODE_HOME" ] || { echo "[backup] $ZCODE_HOME 不存在" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")" "$OUT_DIR"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
DEST=$TMP/.zcode
mkdir -p "$DEST"

copy_item() {
    local rel="$1"
    local src="$ZCODE_HOME/$rel"
    [ -e "$src" ] || return 0
    mkdir -p "$DEST/$(dirname "$rel")"
    cp -a "$src" "$DEST/$rel"
}

backup_sqlite() {
    local rel="$1"
    local src="$ZCODE_HOME/$rel"
    [ -f "$src" ] || return 0
    mkdir -p "$DEST/$(dirname "$rel")"
    # 用 SQLite 在线备份 API，避免直接拷贝 WAL 中的活跃数据库导致不一致。
    "$PYTHON_BIN" - "$src" "$DEST/$rel" <<'PY'
import sqlite3
import sys
src = sqlite3.connect(sys.argv[1])
dst = sqlite3.connect(sys.argv[2])
with dst:
    src.backup(dst)
dst.close()
src.close()
PY
}

backup_sqlite "cli/db/db.sqlite"
if [ "$SESSIONS_ONLY" = 0 ]; then
    for rel in \
        cli/config.json \
        cli/setting.json \
        cli/version.json \
        v2/setting.json \
        v2/provider_config.json \
        v2/telemetry-state.json; do
        copy_item "$rel"
    done
    if [ "$WITH_CREDS" = 1 ]; then
        copy_item "v2/credentials.json"
        copy_item "v2/credential-secret"
    fi
    copy_item "skills"
    copy_item "cli/agents"
    copy_item "cli/memories"
fi
if [ "$WITH_PLUGINS" = 1 ]; then
    copy_item "cli/plugins"
fi

tar -czf "$OUT" -C "$TMP" .zcode
chmod 600 "$OUT"
echo "[backup] 完成: $OUT ($(du -h "$OUT" | cut -f1))"
echo "[backup] 包含: $(tar -tzf "$OUT" | grep -c '^\.zcode/' || true) 个条目"
[ "$WITH_CREDS" = 1 ] && echo "[backup] 注意: 归档含登录凭据，请妥善保管（chmod 600）"
