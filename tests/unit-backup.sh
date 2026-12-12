#!/bin/bash
# 单元测试：deploy/backup.sh 能在线备份 SQLite，并按选项排除凭据。
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pa-backup-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAIL=0
check() { if eval "$2"; then echo "[ ok ] $1"; else echo "[fail] $1"; FAIL=$((FAIL + 1)); fi; }

ZC=$TMP/.zcode
mkdir -p "$ZC/cli/db" "$ZC/skills/demo" "$ZC/v2" "$TMP/var" "$TMP/out"
printf 'setting\n' > "$ZC/cli/setting.json"
printf 'credentials\n' > "$ZC/v2/credentials.json"
printf 'skill\n' > "$ZC/skills/demo/SKILL.md"
python3 - "$ZC/cli/db/db.sqlite" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("create table t (v text)")
db.execute("insert into t values ('hello')")
db.commit()
db.close()
PY

OUT=$TMP/out/full.tar.gz OUT_DIR=$TMP/out PORTABLE_AGENT_VAR="$TMP/var" ZCODE_HOME="$ZC" \
    "$ROOT/deploy/backup.sh" >/dev/null
check "生成归档" '[ -s "$TMP/out/full.tar.gz" ]'
check "归档权限 600" '[ "$(stat -c %a "$TMP/out/full.tar.gz")" = 600 ]'
tar -tzf "$TMP/out/full.tar.gz" > "$TMP/list.txt"
check "包含会话 DB" 'grep -qx ".zcode/cli/db/db.sqlite" "$TMP/list.txt"'
check "包含 skills" 'grep -q ".zcode/skills/demo/SKILL.md" "$TMP/list.txt"'
check "包含凭据（默认）" 'grep -qx ".zcode/v2/credentials.json" "$TMP/list.txt"'

OUT=$TMP/out/nocreds.tar.gz OUT_DIR=$TMP/out PORTABLE_AGENT_VAR="$TMP/var" ZCODE_HOME="$ZC" \
    "$ROOT/deploy/backup.sh" --no-credentials >/dev/null
tar -tzf "$TMP/out/nocreds.tar.gz" > "$TMP/list2.txt"
check "--no-credentials 排除凭据" '! grep -qx ".zcode/v2/credentials.json" "$TMP/list2.txt"'

OUT=$TMP/out/sessions.tar.gz OUT_DIR=$TMP/out PORTABLE_AGENT_VAR="$TMP/var" ZCODE_HOME="$ZC" \
    "$ROOT/deploy/backup.sh" --sessions-only >/dev/null
tar -tzf "$TMP/out/sessions.tar.gz" > "$TMP/list3.txt"
check "--sessions-only 只含 DB" 'grep -q "\\.zcode/cli/db/db.sqlite" "$TMP/list3.txt" && ! grep -Eq "setting.json|skills|credentials" "$TMP/list3.txt"'

mkdir -p "$TMP/extract"
tar -xzf "$TMP/out/sessions.tar.gz" -C "$TMP/extract"
val=$(python3 - "$TMP/extract/.zcode/cli/db/db.sqlite" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
print(db.execute("select v from t").fetchone()[0])
db.close()
PY
)
check "备份 DB 可读且内容一致" '[ "$val" = hello ]'

echo
[ "$FAIL" -eq 0 ] && echo "backup 单元测试通过" || { echo "$FAIL 项失败"; exit 1; }
