# 第三方组件与来源

本项目以 MIT 许可发布（见根目录 `LICENSE`）。运行时把必要的第三方产物一起
收拢，便于离线部署；以下是来源与许可说明。

## ttyd

- 版本：`ttyd 1.7.7-40e79c7`（libwebsockets 4.3.3，静态 arm64 可执行文件）
- 上游：https://github.com/tsl0922/ttyd
- 许可证：MIT，全文见 `LICENSES/ttyd-LICENSE.txt`
- 位置：`bin/ttyd`
- 说明：该二进制是迁移前设备上已有的构建产物（`ttyd --version` 输出
  1.7.7-40e79c7）。换到非 arm64 设备时需替换为对应架构的构建。
- 已知问题：ttyd 1.7.7 在 TLS + HTTP/2 下 `-O`（check-origin）读不到
  `:authority`，会误杀 WebSocket；因此本项目不直接启用 ttyd TLS，保持
  tailnet 内 HTTP。详见 README「关于 HTTPS / PWA」。

## xterm.js

- 位置：打包在 `web/vendor/ttyd-index.base.html`（ttyd 官方前端 bundle）
- 许可证：MIT，全文见 `LICENSES/xterm-LICENSE.txt`
- 上游：https://github.com/xtermjs/xterm.js
- 说明：ttyd 官方页面内还包含 xterm-addon-* 等 bundle；版权归各自上游，
  随 ttyd/xterm.js 分发。

## zcode-app-cli

- 版本：`4.2.0-53`（`app/package-lock.json` 锁定）
- 上游：https://github.com/kingsword09/zcode-cli
- 许可证：MIT，全文见 `LICENSES/zcode-app-cli-LICENSE.txt`
- 位置：`app/node_modules/zcode-app-cli/`（**不提交到 git**；`npm ci` 或
  `deploy/pack.sh` 离线包提供）
- 说明：非官方 ZCode TUI，共享 `~/.zcode` 登录态与 agent runtime；与 ZCode
  官方无隶属关系。升级前先跑 `./tests/run-all.sh`。

## 其他 npm 依赖

`app/node_modules/` 中的 `@earendil-works/pi-tui`、`@napi-rs/keyring`、
`playwright-core`、`marked`、`marked-cjk-friendly`、`get-east-asian-width`
等均为各自包内的开源依赖，许可证随包保留。`app/node_modules` 不进入 git
仓库；需要离线时用 `deploy/pack.sh`。

## 系统依赖（未随仓库附带）

- `tmux`（ISC）
- Node.js ≥ 22.19（MIT）
- `supercronic`（MIT，用于每分钟调度 watchdog）
- Python 3（页面构建、接管 watcher、备份、测试）
- `curl`（自检用）
- `flock`、`ps`、`pgrep` 等 util-linux/procps 工具（随发行版）

## 测试工具（不随运行时发布）

- Playwright（Apache-2.0）与 Firefox（MPL-2.0），用于 `tests/run-page-tests.sh`
  的移动视口/桌面视口页面测试。它们只存在于开发/测试环境，不是运行依赖。

## ttyd 页面

`web/vendor/ttyd-index.base.html` 是 ttyd 1.7.7 自带的前端页面（内含 xterm.js
等 bundled 资源），其版权与许可证归属 ttyd/xterm.js 上游；`web/patches/` 下的
补丁是本项目为移动端、滚动、复制、通知、接管场景添加的代码，按 MIT 发布。
生成物 `web/ttyd-index.html` 含本机 takeover token，不提交到仓库。
