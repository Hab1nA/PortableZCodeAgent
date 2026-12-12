#!/bin/bash
# 跑全部测试。任何一项失败都会以非 0 退出，并打印汇总。
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0
FAIL=0
FAILED=()

run() {
    local name="$1"; shift
    echo
    echo "==================== $name ===================="
    if "$@"; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        FAILED+=("$name")
    fi
}

run "config 单元测试" "$ROOT/tests/unit-config.sh"
run "backup 单元测试" "$ROOT/tests/unit-backup.sh"
run "upload 单元测试" "$ROOT/tests/unit-upload.sh"
run "uninstall 单元测试" "$ROOT/tests/unit-uninstall.sh"
run "部署自检" "$ROOT/scripts/selftest.sh"
run "接管集成测试" "$ROOT/tests/integration-takeover.sh"
run "TUI/只读集成测试" "$ROOT/tests/integration-tui.sh"
run "页面测试（Firefox 移动/桌面）" "$ROOT/tests/run-page-tests.sh"

echo
echo "==================== 汇总 ===================="
echo "通过: $PASS 项，失败: $FAIL 项"
if [ "$FAIL" -gt 0 ]; then
    printf '失败项: %s\n' "${FAILED[*]}"
    exit 1
fi
