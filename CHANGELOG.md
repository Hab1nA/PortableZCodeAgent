# Changelog

## v1.0.0 — 2026-12-13

首个开源版本 `PortableZCodeAgent`。

### 修复

- 修复 `var/.node-bin` 快速路径从未生效的问题：此前把记录文件本身当作可执行
  文件检查，且会把 `NODE_BIN` 设成文件路径；换机时自定义 Node 路径可能无法被
  cron/watchdog 识别。
- 新 tmux 会话不再以 `/` 为工作目录：launcher 显式传 `tmux new-session -c`,
  新增 `PORTABLE_AGENT_WORKDIR`（默认 `$HOME`），修复相对路径、git 检测、
  `@` 文件补全和 `/resume` 的目录作用域。
- 启用 tmux `focus-events on`，让 TUI 的“失焦才通知”和硬件光标可见性正确。
- `uninstall.sh` 按端口定位 ttyd，避免误杀其它实例；`restart.sh` 同样按端口。
- 测试/多实例场景下按 `PORTABLE_AGENT_VAR` 区分 ttyd，避免测试实例误杀生产
  观察实例。

### 新增

- **强制接管**：页面占用遮罩增加“强制接管”按钮；通过
  `/__pa_takeover_<token>` + ttyd 访问日志 + `takeover-watch.py` 校验 token 后
  重启主 ttyd，释放 `-m 1` 槽位，tmux/agent 不受影响。token 由
  `install.sh` 生成，构建页面时注入。
- **只读观察实例**：默认 `8902`，`tmux attach -r`，不启用 `-W`；新增
  `PORTABLE_AGENT_VIEW` / `PORTABLE_AGENT_VIEW_PORT`。
- **文件/图片上传**：页面“文件”入口 → loopback upload-server（默认 8903）→
  `<WORKDIR>/.pa-inbox`，路径自动插入 TUI 输入框；token 同接管，校验 Origin、
  大小上限，文件 0600，日志脱敏。只读观察页隐藏入口。
- **OSC 52 复制**：页面注册 OSC 52 handler，让 TUI `/copy` 在浏览器里弹出
  文本视图，复用“复制全部”。
- **完成通知**：BEL → `navigator.vibrate` + 标题闪烁。
- **自动重连**：`online` / `visibilitychange` 时按需重载；占用他人会话不自动刷。
- `scripts/selftest.sh`：部署自检（Node/token/页面/HTTP/tmux/观察/watcher/
  cron/WS/-m 1/-O）。
- `tests/`：config/backup/upload 单元测试、接管集成测试、真实 TUI/只读集成测试、
  Playwright 移动/桌面页面测试（含文件上传）、`tests/run-all.sh`。
- `deploy/boot.sh`：开机启动 supercronic + 立即 watchdog。
- `deploy/pack.sh`：带 node_modules 的离线包。
- `deploy/backup.sh`：`~/.zcode` 会话/配置/skills 备份，SQLite 在线备份，
  可选凭据/plugins。
- `LICENSE`（MIT）、`CHANGELOG.md`、`VERSION`、三份第三方许可证。
- `scripts/ws-probe.mjs`：支持 Origin 的原生 WebSocket 探针。

### 变更

- `web/ttyd-index.html` 改为构建产物并加入 `.gitignore`（含本机 token）；
  `install.sh`/`restart.sh` 会重新生成。
- `app/node_modules` 不进入 git；README 改为 `npm ci` 或 `deploy/pack.sh` 离线包。
- README 全面重写：架构、配置、接管、观察、备份、开机、测试、安全边界、
  已知限制。
- 明确不引入 TLS/PWA：ttyd 1.7.7 在 TLS + HTTP/2 下 `-O` 的 origin 检查失效；
  保持 tailnet 内 HTTP，复制用文本视图/OSC 52。

### 已知限制

- agent runtime 随 tmux 会话走，设备重启/24h 回收会终止进行中的任务；会话可用
  `/sessions` 恢复。
- 只读观察不能输入/滚动。
- `/paste-image` 依赖宿主 `wl-paste`/`xclip`，Android chroot 通常不可用；
  手机传图用页面“文件”上传到 `.pa-inbox`。
- `bin/ttyd` 与 `app/node_modules` 为 arm64 产物；换架构需重建。
