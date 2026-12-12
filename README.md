# PortableZCodeAgent

**把 ZCode TUI 变成一个跨设备、断线不丢、常驻可接管的 Web 会话。**

在 tailnet 内的手机、平板、电脑浏览器打开一个地址，就能得到一个持久化的
ZCode TUI agent；切后台、换网络、关页面都不会杀掉会话。默认单写者，第二台
设备可以一键强制接管；另有只读观察端口，适合“桌面在跑、手机看进度”。

> 运行宿主是 Linux arm64（示例为 Android + Debian chroot），浏览器端不需要
> 安装任何东西。ttyd 只监听 loopback，访问边界是 Tailscale tailnet。

## 特性

- **常驻会话**：ttyd → tmux → zcode-app-cli TUI。断线只结束临时 attach 客户端，
  tmux 里的 agent 继续跑；重连复用同一会话和滚动历史。
- **单写者 + 强制接管**：默认 `-m 1`。第二台设备看到占用提示时可以点“强制接管”，
  只重启 ttyd 网关，不杀 tmux / agent。接管请求走 ttyd 访问日志 + 本地 token，
  不需要额外监听端口。
- **只读观察**：第二个端口（默认 8902）用 `tmux attach -r` 只读观察，不占用
  主入口的单客户端槽位，也不会向 agent 发送输入。
- **移动端可用**：虚拟按键条（Esc/方向键/选择/文件）、软键盘 visualViewport
  适配、触屏/滚轮滚动、屏幕文本视图（原生选择复制）、“复制全部”。
- **文件/图片上传**：手机“文件”按钮或桌面“文件”入口，选择后上传到
  `<WORKDIR>/.pa-inbox`，路径自动插入 TUI 输入框；默认上限 25MB。适合把手机
  截图、PDF、日志交给 agent。
- **`/copy` 可用**：页面注册 OSC 52 handler，把 TUI 的 `/copy` 内容落到文本视图，
  点一次即可复制（HTTP 非安全上下文下也能走 `execCommand` 回退）。
- **完成通知**：TUI 在终端失焦时发 BEL，页面触发手机振动 + 标题闪烁。
- **自动重连**：网络恢复/回到前台时，如果之前成功连过且连接已断，自动重载一次。
- **空闲回收**：无客户端且 TUI 无输出满 24 小时回收；agent 正在输出/跑工具时
  不计入空闲，不会误杀长任务。
- **自愈**：supercronic 每分钟跑 watchdog，缺 ttyd、缺只读实例、缺接管 watcher
  都会自动拉起；日志原地轮转。
- **部署工具**：安装/重启/卸载、离线打包、`~/.zcode` 备份、开机自启入口、
  自检与完整测试套件。

## 架构

```
tailnet 设备浏览器
        │  http://<host>:8901/      （主入口，可写，-m 1）
        │  http://<host>:8902/      （只读观察，可选）
        ▼
tailscaled（userspace 入站代理，只转发到本机 loopback）
        ▼
ttyd 1.7.7（静态 arm64，127.0.0.1:8901 / 8902，-O 同源检查）
        │  每次 WebSocket 连接 spawn 一个临时客户端进程
        ▼
scripts/zcode-launch.sh [--read-only]
        ▼
tmux 会话 "zcode"（常驻，断线只杀临时 attach 客户端）
        ▼
node app/node_modules/zcode-app-cli/bin/zcode.js
        ▼
~/.zcode 登录态 + ZCode agent runtime

watchdog（supercronic 每分钟）
  ├─ 主 ttyd 8901 / 只读 ttyd 8902
  ├─ upload-server.py 127.0.0.1:8903（文件上传，token 同接管）
  ├─ 空闲回收 tmux 会话及整组子进程
  └─ takeover-watch.py 监听 var/ttyd.log 中的 /__pa_takeover_<token>
```

官方 CLI 的 `@zcode/tui` 构建产物在 2026-12 的各官方渠道均缺失，因此 TUI 使用
第三方 [zcode-app-cli](https://github.com/kingsword09/zcode-cli)（pi-tui），共享
`~/.zcode` 登录态。它是本项目的运行时依赖，不是 ZCode 官方组件。

## 目录

| 路径 | 作用 |
|---|---|
| `bin/ttyd` | ttyd 1.7.7 静态 arm64 二进制（MIT，来源见 `THIRD_PARTY.md`） |
| `app/` | zcode-app-cli 的 npm 工程（`package-lock.json` 锁定版本） |
| `scripts/config.sh` | 共用路径/端口/Node/token 配置，支持环境变量覆盖 |
| `scripts/zcode-launch.sh` | 连接入口：复用/创建 tmux 会话并 attach；`--read-only` 观察 |
| `scripts/ttyd-watchdog.sh` | 保活、空闲回收、进程组清理、主/观察实例、watcher |
| `scripts/takeover-watch.py` | 从 ttyd 访问日志识别接管请求并校验 token |
| `scripts/takeover.sh` | 重启主 ttyd 释放 `-m 1` 槽位（tmux 不动） |
| `scripts/upload-server.py` | loopback 文件上传服务（保存到 `.pa-inbox`） |
| `scripts/ws-probe.mjs` | 原生 WebSocket 探针（自检/测试用，支持 Origin） |
| `scripts/selftest.sh` | 部署自检：配置、HTTP、页面补丁、tmux、观察、上传、WS、Origin |
| `web/vendor/ttyd-index.base.html` | ttyd 官方页面（vendor） |
| `web/patches/head-websocket-probe.html` | WebSocket 状态探针（占用提示用） |
| `web/patches/tail-mobile-ui.html` | 虚拟按键条、软键盘布局、输入修正、占用遮罩、接管按钮 |
| `web/patches/tail-scroll.html` | 桌面滚轮 + 触屏纵滑 → SGR 滚轮事件 |
| `web/patches/tail-textview.html` | 屏幕文本视图（原生选择/复制） |
| `web/patches/tail-osc52.html` | OSC 52 → 文本视图（让 TUI `/copy` 可用） |
| `web/patches/tail-upload.html` | 手机/桌面文件上传按钮 + 状态提示 + 路径插入 |
| `web/patches/tail-notify.html` | BEL 振动/标题闪烁 + 自动重连 |
| `web/build-index.sh` | base + 补丁 + 本机 takeover token 拼成页面 |
| `web/ttyd-index.html` | 构建产物（**不入库**，含本机 token） |
| `deploy/install.sh` | 安装/更新：依赖、npm ci、token、页面、crontab、启动 |
| `deploy/restart.sh` | 重建页面并重启主/观察 ttyd + upload server；tmux 不受影响 |
| `deploy/uninstall.sh` | 移除 cron/ttyd/watcher/upload/tmux；`--purge` 删运行态 |
| `deploy/boot.sh` | 开机入口：启动 supercronic + 立即跑 watchdog |
| `deploy/pack.sh` | 打离线 tar 包（含 node_modules，目标机无需联网） |
| `deploy/backup.sh` | 备份 `~/.zcode` 会话 DB/配置/skills（默认含凭据） |
| `tests/` | 单元/集成/Playwright 页面测试，`tests/run-all.sh` |
| `var/` | 运行态：日志、断开计时、PGID、锁、token、接管/上传日志（不入库） |

## 依赖

运行宿主：

- Linux arm64（`bin/ttyd` 与 `app/node_modules` 里的原生模块是 arm64 产物；
  换 x86 主机需要重新 `npm ci` 并替换 ttyd）
- `bash`、`tmux`（3.5+ 已验证）、`flock`、`python3`、`curl`（自检用）
- Node.js **≥ 22.19**（zcode-app-cli 的 vendor runtime 依赖 `node:sqlite`）
- `supercronic`（用于每分钟保活；没有它也能手动跑 watchdog，但不会自愈）

安装：

```bash
git clone https://github.com/Hab1nA/PortableZCodeAgent.git
cd PortableZCodeAgent
./deploy/install.sh
```

`install.sh` 会：

1. 检查依赖和 Node 版本；`app/node_modules` 缺失时执行 `npm ci --omit=dev`。
2. 生成/复用 `var/.control-token`（强制接管 token）。
3. 用 `web/build-index.sh` 生成页面（注入 token）。
4. 备份并更新 `~/.crontab`，写入
   `* * * * * <项目根>/scripts/ttyd-watchdog.sh >/dev/null 2>&1`
   （supercronic 带 `-inotify`，保存即生效）。
5. 立即运行 watchdog，拉起主 ttyd、只读观察实例、接管 watcher 和 upload server。

若使用离线包：

```bash
./deploy/pack.sh                       # 生成 dist/PortableZCodeAgent-<ver>-offline.tar.gz
# 拷到目标机解压后
./deploy/install.sh
```

`app/node_modules` 不再提交到 git，仓库保持源码级大小；离线包用于无网络换机。

## 使用

### 主入口 / 只读观察

- 主入口：`http://<tailnet-ip 或 MagicDNS 名>:8901/`
- 只读观察：`http://<tailnet-ip 或 MagicDNS 名>:8902/`（默认启用；
  `PORTABLE_AGENT_VIEW=0` 可关闭）

ttyd 只绑定 `127.0.0.1`，依赖 tailscaled 的 userspace 入站代理把 tailnet
连接转给 loopback。**不要**改成 `0.0.0.0`，也不要用 Tailscale Funnel 发布这些端口。

### 单设备与强制接管

默认 `-m 1`：第二台设备打开时看到“终端会话暂不可用”，可以：

- 在另一台设备关闭页面后点“重新连接”；或
- 点“**强制接管**”。接管只重启主 ttyd，释放 WebSocket 槽位；tmux 会话、
  正在跑的 agent、只读观察实例都不受影响。旧设备会看到连接断开。

接管实现：页面请求 `/__pa_takeover_<token>`（ttyd 对未知路径返回 404 但会写入
访问日志）→ `takeover-watch.py` 校验 `var/.control-token` → `takeover.sh`
重启主 ttyd。token 由 `install.sh` 生成（64 hex，0600），构建页面时注入 meta；
**`web/ttyd-index.html` 是含 token 的构建产物，不要提交**。浏览器第三方页面
无法读取该 token，也无法伪造带 token 的路径。

### 移动端操作

- 顶部按键条：`Esc`、方向键、`选择`（导出屏幕文本）。
  TUI 有活动轮次时 `Esc` 可中断/取消；`Ctrl+C` 在手机软键盘上不便按，
  但 Esc 已覆盖主要取消场景。
- 文本视图：长按/拖选交给系统菜单；`复制全部` 优先 Clipboard API，
  HTTP 下回退 `textarea + execCommand`。视图只含**当前屏幕可见内容**；
  更早的信息先用滚动补丁滚进屏幕。
- 复制 TUI 的整段回答：用 TUI 的 `/copy`，页面会弹“剪贴板内容”视图，
  点“复制全部”。
- 滚动：触屏单指下滑看更早、上滑看更晚；桌面滚轮/trackpad 直接滚。
  页面把滚动翻译成 SGR 滚轮事件，TUI 必须运行在 `fullscreen` 模式。
- 完成通知：TUI 在终端失焦时发 BEL，页面振动 + 标题闪烁（Android Chrome 支持
  Vibration API；iOS 无该 API，只能看标题）。
- 自动重连：网络恢复或回到前台时，若之前成功连过且当前连接已断，自动重载一次；
  占用他人会话（从未连上）不会自动刷。

### 文件 / 图片上传

- 手机：顶部按键条“文件”；桌面：右上角“文件”。
- 选择文件后，页面读取并 POST 到 loopback 的 upload server，保存到
  `$PORTABLE_AGENT_UPLOAD_DIR`（默认 `<WORKDIR>/.pa-inbox`），然后把相对路径
  自动插入 TUI 输入框；补一句提示词即可让 agent 读取。
- 默认上限 25MB（`PORTABLE_AGENT_UPLOAD_MAX`）；文件名会清洗，文件权限 0600。
- 只读观察端口（8902）不显示上传入口；上传服务只监听 loopback，远程访问走
  与 ttyd 相同的 tailscaled 入站代理。
- 这不是 TUI 的 `/paste-image`：`/paste-image` 仍依赖宿主 `wl-paste`/`xclip`。
  上传后的路径可以直接给 agent 的 Read/工具使用；需要“图片附件”语义时，
  在 TUI 里引用该文件路径。

### 会话恢复

- 当前 TUI 里用 `/new` 新开会话，`/sessions` 浏览跨目录的桌面/CLI 会话，
  `/resume` 恢复当前目录最近的会话。
- tmux 会话被 24 小时空闲回收、或设备重启后，下一次连接会新建 TUI；旧对话仍在
  `~/.zcode` 的会话数据库里，用 `/sessions` 恢复。
- 新会话的起始目录由 `PORTABLE_AGENT_WORKDIR` 控制（默认 `$HOME`）。

### 空闲回收

无客户端且 TUI 无输出满 `ZCODE_GRACE_MIN` 分钟（默认 1440，即 24 小时）后，
watchdog 回收 tmux 会话及其整组子进程。判定使用 tmux `window_activity`：
agent 正在生成回答/跑工具时 TUI 持续重绘，即使浏览器已断开也不计时；TUI 完全
静止后才开始倒计时。只读观察客户端也算“有连接”。

## 配置（环境变量）

| 变量 | 默认 | 说明 |
|---|---|---|
| `PORTABLE_AGENT_PORT` | `8901` | 主 ttyd 端口 |
| `PORTABLE_AGENT_BIND` | `127.0.0.1` | 监听地址；**不要改成 0.0.0.0** |
| `PORTABLE_AGENT_VAR` | `<项目根>/var` | 日志/状态/锁/token 目录 |
| `PORTABLE_AGENT_SESSION` | `zcode` | tmux 会话名（测试可隔离） |
| `PORTABLE_AGENT_WORKDIR` | `$HOME` | 新会话起始目录 |
| `PORTABLE_AGENT_VIEW` | `1` | 是否启动只读观察实例 |
| `PORTABLE_AGENT_VIEW_PORT` | `8902` | 只读观察端口；与主端口相同时自动禁用 |
| `PORTABLE_AGENT_UPLOAD` | `1` | 是否启动文件上传服务 |
| `PORTABLE_AGENT_UPLOAD_PORT` | `8903` | 上传服务端口；与主/观察端口冲突时自动禁用 |
| `PORTABLE_AGENT_UPLOAD_DIR` | `<WORKDIR>/.pa-inbox` | 上传文件保存目录 |
| `PORTABLE_AGENT_UPLOAD_MAX` | `26214400` | 单文件上限（字节，默认 25MB） |
| `PORTABLE_AGENT_CONTROL_TOKEN_FILE` | `<var>/.control-token` | 接管/上传共用的 token 路径 |
| `PORTABLE_AGENT_LAUNCHER` | `scripts/zcode-launch.sh` | 高级/测试用：替换启动器 |
| `ZCODE_GRACE_MIN` | `1440` | 无客户端且无输出多少分钟后回收 |
| `ZCODE_TUI_MODE` | `fullscreen` | TUI 模式；滚动功能依赖 fullscreen |
| `PORTABLE_AGENT_LOG_MAX` | `2097152` | `ttyd.log` 超过该字节数时原地轮转（保留 `.1`） |
| `NODE_BIN` | 自动探测 | 显式指定 node；结果记录在 `var/.node-bin` |
| `TTYD_BIN` | `<项目根>/bin/ttyd` | ttyd 路径 |
| `TTYD_INDEX_HTML` | `<项目根>/web/ttyd-index.html` | 页面路径 |

变量必须对 **watchdog（supercronic 子进程）** 可见才生效。可以写在 crontab 行里：

```cron
* * * * * env PORTABLE_AGENT_PORT=8903 PORTABLE_AGENT_VIEW_PORT=8904 \
  /path/to/PortableZCodeAgent/scripts/ttyd-watchdog.sh >/dev/null 2>&1
```

或直接改 `scripts/config.sh` 的默认值。测试还支持 `PORTABLE_AGENT_LAUNCHER`、
`CRON_FILE`、`ZCODE_HOME` 等覆盖。

## 运维

### 自检

```bash
./scripts/selftest.sh
```

检查 Node/.node-bin、token 权限、主 ttyd 单实例、页面补丁与 token、tmux cwd/
mouse/focus、只读实例、接管 watcher、上传服务/health、crontab、supercronic，
并在临时端口起一个 `/bin/cat` ttyd 验证 WebSocket 握手、`-m 1` 拒绝第二客户端、
`-O` 拒绝跨源。不触碰主会话。

### 全部测试

```bash
./tests/run-all.sh
```

包含：

- `tests/unit-config.sh`：`.node-bin` 快速路径、WORKDIR 回落、token 生成。
- `tests/unit-backup.sh`：SQLite 在线备份、凭据开关、归档内容。
- `tests/unit-upload.sh`：upload token/Origin/大小限制/文件权限/日志脱敏。
- `tests/unit-uninstall.sh`：卸载只清理本实例（端口 + VAR），保留无关 crontab。
- `scripts/selftest.sh`：部署自检。
- `tests/integration-takeover.sh`：隔离端口验证无效 token 被忽略、有效 token
  触发接管、旧 ttyd 被替换、新 ttyd 起来、旧 WS 断开。
- `tests/integration-tui.sh`：真实 launcher + ttyd + tmux + TUI，验证新会话
  cwd = WORKDIR、`--read-only` 以只读客户端 attach。
- `tests/run-page-tests.sh` + `tests/page.test.cjs`：Playwright Firefox 移动视口
  （390×844，touch）和桌面视口；验证终端连接、OSC 52 文本视图、移动按键条、
  BEL 振动、文件上传/落盘/路径插入、强制接管按钮 URL、桌面文本/上传按钮、
  自动重连。

浏览器测试使用 Playwright 缓存中的 Firefox，不需要系统安装 Chromium。
第一次跑页面测试前安装对应浏览器（只影响测试环境）：

```bash
node app/node_modules/playwright-core/cli.js install firefox
```

本机没有 Android SDK/KVM，未运行 Android 模拟器；移动端行为用 Playwright
的移动视口/touch 模拟 + 真实 ttyd/TUI 集成覆盖。若你有 Android 设备，直接
打开主入口做一次真机冒烟即可。

### 重启 / 卸载

```bash
./deploy/restart.sh          # 重建页面 + 重启主/观察 ttyd + upload；tmux 不受影响
./deploy/uninstall.sh        # 移除 cron + 停 ttyd/watcher/upload + 回收 tmux，保留文件
./deploy/uninstall.sh --purge  # 额外删除 var/
```

`install.sh`/`uninstall.sh` 对 `~/.crontab` 采用**原地覆盖**（保持 inode），
因为 `supercronic -inotify` 在文件被 rename 替换时会 fatal 退出。若用编辑器或
`install` 替换了 crontab 文件，需要重启一次 supercronic。

### 开机自启

设备重启后需要有人启动 supercronic 和 chroot 服务。把 `deploy/boot.sh` 挂到
你的 boot hook（Magisk `service.d`、Termux:Boot、自定义 init 等）：

```bash
#!/system/bin/sh
# 示例：进入 chroot 后执行
/home/xkz/workspaces/PortableZCodeAgent/deploy/boot.sh
```

`boot.sh` 幂等：supercronic 已在跑就跳过，然后立即执行一次 watchdog。
如果使用 systemd 的普通 Linux 主机，可写成：

```ini
[Unit]
Description=PortableZCodeAgent
After=network-online.target
[Service]
User=youruser
ExecStart=/path/to/PortableZCodeAgent/deploy/boot.sh
Restart=always
[Install]
WantedBy=multi-user.target
```

（`boot.sh` 只负责启动 supercronic + watchdog；ttyd 由 watchdog 以 `setsid`
拉起，不依赖 systemd 的进程树。）

### 备份与恢复

`~/.zcode` 里有登录态、会话数据库（`cli/db/db.sqlite`）、skills/agents 等；
设备丢失或重刷后就没了。

```bash
./deploy/backup.sh                    # 默认：会话 DB + 配置 + skills + 凭据
./deploy/backup.sh --no-credentials   # 不含凭据
./deploy/backup.sh --sessions-only    # 只备份会话 DB
./deploy/backup.sh --with-plugins     # 额外备份 cli/plugins（~93MB）
./deploy/backup.sh --output /path/x.tar.gz
```

默认输出到 `var/backup/zcode-backup-<时间>.tar.gz`（0600）。SQLite 用在线
backup API，避免直接拷 WAL 导致不一致。归档内路径是 `.zcode/...`；恢复时先
停 ttyd/tmux，再解到 `$HOME`。

### 离线打包

```bash
./deploy/pack.sh
# dist/PortableZCodeAgent-<version>-offline.tar.gz
```

包含源码、`bin/ttyd`、`app/node_modules`；不包含 `var/`、`.zcode/`、生成页面
（目标机 `install.sh` 会用本机 token 重新生成）。

## 页面维护

移动端补丁是独立文件，不要直接改生成出来的大文件（约 740KB）：

```bash
# 编辑 web/patches/*.html 后
./web/build-index.sh
./deploy/restart.sh      # 页面是 ttyd 启动时读入的
```

`build-index.sh` 从 `var/.control-token` 读取 token 注入页面；没有 token 时
接管按钮自动隐藏（页面仍可用）。**生成物 `web/ttyd-index.html` 不要提交**，
已在 `.gitignore` 中排除。

补丁要点：

- `head-websocket-probe.html`：在 ttyd 客户端之前包裹 `WebSocket`，记录
  `/ws` 的 `opened/gotData/closed/error`，供占用提示和自动重连判断。
- `tail-mobile-ui.html`：触屏顶部按键条；`visualViewport` 键盘判据与终端重排；
  xterm textarea/组合输入补丁（修正移动端丢字/一按两遍）；`-m 1` 占用遮罩；
  接管按钮。
- `tail-scroll.html`：桌面滚轮（兼容 deltaMode）和触屏单指纵滑 → SGR 滚轮，
  1:1 像素步进；tap、长按、横向、多指、Ctrl/Shift+滚轮不拦截。
- `tail-textview.html`：从 xterm buffer 导出当前可见屏幕，按 `isWrapped` 拼回
  逻辑行；原生选择 + `复制全部`（Clipboard API / `execCommand` 回退）。
- `tail-osc52.html`：注册 OSC 52 handler，解码 base64 后复用文本视图。
- `tail-notify.html`：`onBell` → `navigator.vibrate` + 标题闪烁；
  `online`/`visibilitychange` → 按需自动重连。

## 安全边界

- **无鉴权、可写终端**（`-W`）：拿到主入口等于拿到宿主用户 shell 与 ZCode agent
  权限（包括 `~/.zcode` 凭据）。边界只有两层：绑定 `127.0.0.1` + tailnet 可达
  范围。建议在 Tailscale ACL 里把 8901/8902 限定到自己的设备/tag。
- ttyd 以 `-O` 运行，只接受与页面同源的 WebSocket，挡掉 tailnet 内浏览器打开的
  第三方网页借跨站 WebSocket 连终端。
- 主入口 `-m 1`；只读观察口不启用 `-W` 且 launcher 用 `tmux attach -r`，
  即使有人连上也不能输入。
- 强制接管 token 只存本机 `var/.control-token`（0600），页面构建时注入；
  生成页不入库。第三方网页无法读取页面内容（同源策略），也无法伪造 token。
- 文件上传服务同样使用该 token，额外校验 Origin 端口、大小上限和文件名；
  文件以 0600 写入 `$UPLOAD_DIR`，日志不记录 token/查询串。
- 不要把 `PORTABLE_AGENT_BIND` 改成 `0.0.0.0`，不要用 Tailscale Funnel 发布
  8901/8902/8903，不要把 `web/ttyd-index.html` 提交到公开仓库。

### 关于 HTTPS / PWA

本项目有意保持 **tailnet 内 HTTP**。ttyd 1.7.7 在 TLS + HTTP/2 下
`check_host_origin` 读不到 `:authority`（只读 `Host`），会导致 `-O` 误杀
WebSocket；实测 `wss://` 被 “refuse to serve WS client from different origin”
拒绝。绕过它要么关闭 `-O`（削弱跨站防护），要么自己重编 ttyd。
现有文本视图/OSC 52 已覆盖复制需求，因此不为此引入 TLS/PWA。若未来要上
HTTPS，建议在支持 HTTP/1.1 前置代理（或重新构建修好的 ttyd）之后再启用。

## 已知限制

- agent runtime 随 tmux 会话走；设备重启或 24h 空闲回收会终止正在跑的任务。
  会话记录在 `~/.zcode` 里，重连后用 `/sessions` 恢复。
- 只读观察实例不能输入，也不能滚动 TUI 信息流（滚动依赖 SGR 输入事件）；
  它适合看当前进度。
- `/paste-image`（TUI 读系统剪贴板图片）在 Linux 需要 `wl-paste`/`xclip`，
  Android chroot 里通常没有；需要传图时用页面“文件”上传到 `.pa-inbox`，
  或在 TUI 里引用自己的 NAS/copyparty 路径。
- `bin/ttyd` 和 `app/node_modules` 是 arm64 产物；换 x86/其他架构需重新构建/
  `npm ci`。
- TUI 的 `/copy` 依赖页面 OSC 52 补丁；如果直接用 ttyd 官方页面，复制请用
  文本视图。
- `zcode-app-cli` 是第三方非官方 TUI，依赖 `~/.zcode` 登录态与 runtime；
  升级前先跑 `./tests/run-all.sh`。

## 排障

- 页面打不开：`pgrep -af ttyd`、`tail -50 var/ttyd.log`、`ss -tlnp | grep 8901`；
  确认 tailscaled 在跑且设备在同一 tailnet。
- 提示会话被占用：关闭另一台设备页面后点“重新连接”，或点“强制接管”。
  接管失败时看 `var/takeover.log` 和 `var/.takeover-watch.pid`。
- 连接后立刻退出：先看 `~/.zcode/cli/tui-runtime.log`。若出现
  `No such built-in module: node:sqlite` 或 `Node.js v20`，说明 TUI 用到了过旧的
  node；检查 `var/.node-bin` 与 `NODE_BIN`，或删掉缓存让 watchdog 重新探测。
- 会话在约 1 天后消失：24 小时是“无客户端且 TUI 无输出”的预期回收；
  若 agent 正在工作仍被回收，检查
  `tmux display-message -p -t zcode '#{window_activity}'` 是否随工作输出前进。
- 新会话 cwd 不对：检查 `PORTABLE_AGENT_WORKDIR`；旧 tmux 会话不会自动改 cwd，
  回收/重启会话后生效。`scripts/selftest.sh` 会对旧会话给出 warn。
- 滚不动：确认页面是 `web/ttyd-index.html`（含 tail-scroll 补丁）、TUI 运行在
  fullscreen 模式、`tmux show-options -t zcode -v mouse` 为 `off`。
- 选不中/复制不了：确认页面已重启（触屏顶部有“选择”、桌面右上角有“文本”）。
  点开文本视图后长按/拖选，或点“复制全部”。“复制全部”需要一次真实点击。
- `/copy` 没反应：检查页面是否加载了 `tail-osc52` 补丁，且 ttyd 页面是
  `web/build-index.sh` 生成的；直接用官方页面没有 OSC 52 handler。
- 只读观察打不开：确认 `PORTABLE_AGENT_VIEW=1`、`PORTABLE_AGENT_VIEW_PORT` 与
  主端口不同，且 tailscaled 把该端口也转发到 loopback；`selftest.sh` 会检查。
- 上传失败：先 `curl http://127.0.0.1:8903/health`，检查 `var/upload.log`；
  确认 `PORTABLE_AGENT_UPLOAD=1`、页面里的 `pa-upload-port` 与实际端口一致
  （改端口后要 `./deploy/restart.sh`），以及文件不超过 `PORTABLE_AGENT_UPLOAD_MAX`。
  只读观察页（8902）会隐藏上传入口。
- token 不一致：运行 `./deploy/restart.sh` 重新构建页面并重启 ttyd；
  token 文件在 `var/.control-token`（不要删除后不重建页面）。

## 第三方与许可

本项目代码以 MIT 许可发布（见 `LICENSE`）。运行时/页面包含的第三方组件、
版本和许可证见 `THIRD_PARTY.md` 与 `LICENSES/`。`zcode-app-cli` 是
[kingsword09/zcode-cli](https://github.com/kingsword09/zcode-cli) 的第三方产物，
与 ZCode 官方无隶属关系；使用前请遵守其许可证与 ZCode 服务条款。
