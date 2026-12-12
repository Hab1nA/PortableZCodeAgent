#!/bin/bash
# 单元测试：config.sh 的路径/端口/token 解析。
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pa-config-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAIL=0
unset NODE_BIN
check() { if eval "$2"; then echo "[ ok ] $1"; else echo "[fail] $1"; FAIL=$((FAIL + 1)); fi; }

NODE_REAL=$(command -v node)
ln -s "$NODE_REAL" "$TMP/custom-node"
printf '%s\n' "$TMP/custom-node" > "$TMP/.node-bin"

got=$(PORTABLE_AGENT_VAR="$TMP" bash -c 'source "$1"; printf "%s" "$NODE_BIN"' _ "$ROOT/scripts/config.sh")
check "读取 .node-bin 记录的自定义 node 路径" '[ "$got" = "$TMP/custom-node" ]'

printf '/definitely/not/node\n' > "$TMP/.node-bin"
got2=$(PORTABLE_AGENT_VAR="$TMP" bash -c 'source "$1"; printf "%s" "$NODE_BIN"' _ "$ROOT/scripts/config.sh")
check "坏 .node-bin 回落到可用 node" '[ -n "$got2" ] && [ -x "$got2" ] && [ "$got2" != /definitely/not/node ]'

got3=$(PORTABLE_AGENT_WORKDIR=/definitely/not/dir PORTABLE_AGENT_VAR="$TMP" \
    bash -c 'source "$1"; printf "%s" "$WORKDIR"' _ "$ROOT/scripts/config.sh")
check "不存在的 WORKDIR 回落到 HOME" '[ "$got3" = "$HOME" ]'

got4=$(PORTABLE_AGENT_PORT=19000 PORTABLE_AGENT_VIEW_PORT=19000 PORTABLE_AGENT_VAR="$TMP" \
    bash -c 'source "$1"; printf "%s" "$VIEW_ENABLED"' _ "$ROOT/scripts/config.sh")
check "VIEW_PORT == PORT 时禁用观察实例" '[ "$got4" = 0 ]'

rm -f "$TMP/.control-token"
PORTABLE_AGENT_VAR="$TMP" bash -c 'source "$1"; ensure_control_token' _ "$ROOT/scripts/config.sh"
tok=$(head -n1 "$TMP/.control-token" 2>/dev/null || true)
mode=$(stat -c '%a' "$TMP/.control-token" 2>/dev/null || echo '?')
check "ensure_control_token 生成 64 hex" 'printf "%s" "$tok" | grep -Eq "^[0-9a-f]{64}$"'
check "token 权限 600" '[ "$mode" = 600 ]'

echo
[ "$FAIL" -eq 0 ] && echo "config 单元测试通过" || { echo "$FAIL 项失败"; exit 1; }
