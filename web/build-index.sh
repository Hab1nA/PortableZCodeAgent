#!/bin/bash
# 拼装 ttyd 页面：vendor 的官方页面 + 定制补丁，并注入本机 takeover token。
# 生成物 web/ttyd-index.html 由 ttyd -I 直接加载；补丁文件保持逐字节原样。
# 生成物含本机 token，已在 .gitignore 中排除，不要提交。
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
# 复用运行配置，保证页面里的 token 路径、上传端口与 watchdog 完全一致。
# shellcheck source=../scripts/config.sh
source "$ROOT/scripts/config.sh"
export PORTABLE_AGENT_PORT="$PORT"
export PORTABLE_AGENT_UPLOAD="$UPLOAD_ENABLED"
export PORTABLE_AGENT_UPLOAD_PORT="$UPLOAD_PORT"
export PORTABLE_AGENT_UPLOAD_MAX="$UPLOAD_MAX"
export PORTABLE_AGENT_CONTROL_TOKEN_FILE="$CONTROL_TOKEN_FILE"
OUT=${1:-$HERE/ttyd-index.html}

python3 - "$HERE" "$OUT" "$ROOT" <<'PY'
import html
import os
import sys
from pathlib import Path

here = Path(sys.argv[1])
out_path = Path(sys.argv[2])
root = Path(sys.argv[3])

base = (here / "vendor/ttyd-index.base.html").read_text(encoding="utf-8")
head = (here / "patches/head-websocket-probe.html").read_text(encoding="utf-8")
tail = "".join(
    (here / part).read_text(encoding="utf-8")
    for part in (
        "patches/tail-mobile-ui.html",
        "patches/tail-scroll.html",
        "patches/tail-textview.html",
        "patches/tail-osc52.html",
        "patches/tail-upload.html",
        "patches/tail-notify.html",
    )
)

charset = '<meta charset="UTF-8">'
body_end = "</body></html>"
if base.count(charset) != 1:
    sys.exit(f"base: expected exactly one {charset!r}")
if base.count(body_end) != 1:
    sys.exit(f"base: expected exactly one {body_end!r}")

# token 来源：环境变量优先，其次 var/.control-token（install.sh 生成）。
token = os.environ.get("PORTABLE_AGENT_CONTROL_TOKEN", "").strip()
token_file = Path(os.environ.get("PORTABLE_AGENT_CONTROL_TOKEN_FILE", root / "var/.control-token"))
if not token:
    try:
        token = token_file.read_text(encoding="utf-8").splitlines()[0].strip()
    except (OSError, IndexError):
        token = ""

meta = ""
if token:
    meta = f'<meta name="pa-control-token" content="{html.escape(token, quote=True)}">'
meta += f'<meta name="pa-main-port" content="{html.escape(os.environ.get("PORTABLE_AGENT_PORT", "8901"), quote=True)}">'

upload_enabled = os.environ.get("PORTABLE_AGENT_UPLOAD", "1").strip().lower()
if upload_enabled not in ("0", "false", "no", "off"):
    upload_port = os.environ.get("PORTABLE_AGENT_UPLOAD_PORT", "8903").strip() or "8903"
    upload_max = os.environ.get("PORTABLE_AGENT_UPLOAD_MAX", "26214400").strip() or "26214400"
    meta += f'<meta name="pa-upload-port" content="{html.escape(upload_port, quote=True)}">'
    meta += f'<meta name="pa-upload-max" content="{html.escape(upload_max, quote=True)}">'

out = base.replace(charset, charset + meta + head, 1)
out = out.replace(body_end, tail + body_end, 1)
out_path.write_text(out, encoding="utf-8")
print(f"wrote {out_path} ({len(out)} chars, takeover={'on' if token else 'off'}, upload={'on' if 'pa-upload-port' in meta else 'off'})")
PY
