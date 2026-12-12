#!/bin/bash
# 打离线部署包：包含源码、bin/ttyd 和 app/node_modules，换机时无需联网。
# 不包含 var/、.zcode/、生成页面（目标机 install.sh 会用本机 token 重新生成）。
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/config.sh
source "$ROOT/scripts/config.sh"

VERSION=${VERSION:-$(cat "$ROOT/VERSION" 2>/dev/null || echo "dev")}
OUT_DIR=${OUT_DIR:-$ROOT/dist}
NAME="PortableZCodeAgent-${VERSION}-offline.tar.gz"
mkdir -p "$OUT_DIR"

if [ ! -d "$ROOT/app/node_modules" ]; then
    echo "[pack] 警告: app/node_modules 不存在，离线包将不含依赖；目标机需要 npm ci" >&2
fi

echo "[pack] 生成 $OUT_DIR/$NAME …"
tar -czf "$OUT_DIR/$NAME" \
    -C "$ROOT" \
    --exclude='./.git' \
    --exclude='./var' \
    --exclude='./.zcode' \
    --exclude='./dist' \
    --exclude='./tests/tmp' \
    --exclude='./web/ttyd-index.html' \
    --exclude='*.log' \
    .

echo "[pack] 完成: $OUT_DIR/$NAME ($(du -h "$OUT_DIR/$NAME" | cut -f1))"
echo "[pack] 目标机解压后运行 ./deploy/install.sh"
