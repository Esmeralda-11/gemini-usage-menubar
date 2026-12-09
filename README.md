# Gemini 用量菜单栏（Gemini Usage MenuBar · v4.4.0）

一款运行在 macOS 菜单栏的原生毛玻璃额度卡片，配合极简只读的浏览器扩展桥接，在本地安静展示 Gemini 网页版当前用量余量与重置时刻。

## 核心特性

- **基于 Chrome 配置的多账号隔离**：以每个独立的 Chrome 浏览器配置（Profile）作为天然隔离的登录容器，始终打开当前关联的 Chrome 配置并读取标准用量页 `https://gemini.google.com/usage`；单配置环境自动完成绑定，多配置环境支持一次性本地令牌绑定、菜单栏重命名与扩展弹窗一键切换。按配置独立落盘快照文件 `~/.gemini-usage/snapshots/<safeKey>.json` 与分配置刷新锁，自动遵循 Chrome 默认名标记优先展示账号昵称（同时支持零邮箱脱敏与自定义备注名），绝不读取或落盘任何邮箱地址与账号内部标识。
- **关窗零后台轮询、按需触发刷新**：后台保活定时器仅维持本地原生消息通道连接，绝不在后台静默轮询或定时抓取网页。在菜单栏右上角「…」菜单中可配置开窗刷新间隔（`5 / 10（默认）/ 15 / 30 分钟 / 仅手动刷新` 或自定义分钟数）；未满间隔点开时直接秒读当前配置的本地快照，跨过重置时刻后按需确认一次，点击刷新按钮可随时手动同步（含 60 秒防连点冷却）。
- **原生毛玻璃卡片与诚实底栏状态**：基于苹果原生弹出面板 `NSPopover` 构建，点击卡片外部即自动收起，不弹独立窗口，也不占用全局快捷键。缓存正常时以绿点显示 `X 分钟前同步`；偶发超时或本次未取到新快照时不弹刺眼告警框，改以灰点如实提示 `X 分钟前 · 本次未更新`。
- **三层页面解析兜底**：共享页面解析器 `chrome-bridge/parser.js` 先识别页面标准进度条（兼容隐藏无障碍属性与开放影子文档树 `Shadow DOM`），未命中时回退至排除侧边栏干扰的结构化文本匹配；解析超时仅向本地启动诊断日志 `~/.gemini-usage/host-boot.log` 记录一行纯数字结构计数。

## 为什么采用「只读浏览器配置桥接 + 冷却保护」

1. **官方暂无个人版实时额度开放接口**：Google 目前未向个人订阅账号提供公开的 Gemini 网页额度查询接口，用量百分比与重置时刻仅渲染在登录后的标准用量页 `https://gemini.google.com/usage`。
2. **独立 Chrome 配置比同窗口多号更稳健**：同一浏览器窗口内混登多账号时，序号路径会随登录顺序漂移；按 Chrome 配置隔离每个账号，始终访问标准用量页即可精准命中对应登录态。
3. **高频抓取会触发官方风控限流**：短时间内密集打开或刷新用量页，容易触发网页端「出了点问题」临时限流拦截。本项目仅在点开卡片或手动点击同步时按需提取页面数字，并启用开窗间隔缓存与 60 秒手动冷却（上游限流时自动退避 180 秒）。

## 3 步快速开始

### 前置条件

- 系统版本：macOS 14.0（Sonoma）及以上（支持苹果自研芯片架构 `arm64` 与英特尔芯片架构 `x86_64`）
- 编译工具：Swift 6.0+ 编译器（Xcode 16+ Command Line Tools，可执行 `xcode-select --install` 或通过系统软件更新升级）
- 运行环境：JavaScript 运行时 Node.js 18 及以上
- 浏览器：Google Chrome（支持单配置与多配置多账号）

### 安装步骤

1. **编译应用并注册本地桥接宿主**：在仓库根目录执行一键构建脚本 `./build.sh`，自动按本机架构编译 Swift 6 菜单栏应用包 `GeminiUsageMenuBar.app`（应用包标识 `com.esmeralda.gemini-usage-menubar`），并调用桥接注册脚本 `./register-bridge.sh` 部署原生消息宿主 `com.esmeralda.gemini_usage_bridge`。
   ```sh
   ./build.sh
   ```
2. **在目标 Chrome 配置中加载只读扩展**：在需要查看额度的 Chrome 配置窗口打开扩展管理页面 `chrome://extensions`，开启右上角「开发者模式」，将仓库内的浏览器扩展目录 `chrome-bridge` 拖入页面（扩展清单 `chrome-bridge/manifest.json` 版本 `4.4.0`，内置公开公钥固定扩展标识 `nnicicidikekpkldgibphoolhpaaegjg`，仅声明本地存储权限 `storage` 与原生消息通道权限，绝不申请身份邮箱权限）。
3. **启动菜单栏卡片**：确保对应 Chrome 配置已登录 Gemini 网页版，启动菜单栏应用包 `GeminiUsageMenuBar.app`。若本机安装了多个 Chrome 配置，可在菜单栏或扩展弹窗中选择并关联对应配置，每次打开用量页或同步额度均会精准唤醒匹配的 Chrome 配置。
   ```sh
   open ./GeminiUsageMenuBar.app
   ```

## 隐私与安全说明

- **零邮箱与零凭证采集**：本地桥接进程仅只读发现 Chrome 配置目录名称与自定义显示名（跳过访客临时配置），绝不读取、返回、落盘或记录任何邮箱字段、账号内部标识、会话 Cookie 或聊天正文。
- **纯本地存储与严格权限隔离**：配置文件 `~/.gemini-usage/config.json`（配置结构版本 `schemaVersion: 5`）、按配置隔离的快照目录 `~/.gemini-usage/snapshots/`、宿主状态目录 `~/.gemini-usage/hosts/` 与本地通信套接字均仅保存在当前用户主目录下，目录权限为 `0700`，快照与配置文件权限严格为 `0600`。
- **零第三方服务器**：扩展与菜单栏应用仅通过浏览器标准原生消息通道（Native Messaging 标准输入输出流）与本机受限目录套接字通信，不开设任何网络监听端口，也不连接任何第三方服务器。

## 本地测试与卸载方式

### 本地自检与单元测试

运行语法检查、Swift 内置自检与全量回归测试命令 `node tests/run-tests.mjs`（覆盖真实页面结构解析、多配置零邮箱发现、Chrome 默认名识别、分配置快照与刷新锁隔离、防抢占绑定、macOS 应用数据保护缓存回退及配置平滑迁移 `T01..T22`）：

```sh
node --check bridge/bridge-host.mjs chrome-bridge/background.js chrome-bridge/content.js chrome-bridge/parser.js chrome-bridge/popup.js tests/run-tests.mjs
node tests/run-tests.mjs
./GeminiUsageMenuBar.app/Contents/MacOS/GeminiUsageMenuBar --self-test
```

如需单独重新注册原生消息宿主：

```sh
./register-bridge.sh
```

### 完整卸载步骤

1. 退出菜单栏应用，并在各 Chrome 配置的扩展管理页面 `chrome://extensions` 中移除「Gemini 额度静默桥」。
2. 清理开机自启代理配置、浏览器原生消息宿主清单、本地运行数据目录 `~/.gemini-usage/` 与编译产物 `GeminiUsageMenuBar.app`：

```sh
pkill -x GeminiUsageMenuBar 2>/dev/null || true
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.esmeralda.gemini-usage-menubar.plist" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.esmeralda.gemini-usage-menubar.plist"
rm -f "$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.esmeralda.gemini_usage_bridge.json"
rm -rf "$HOME/.gemini-usage" ./GeminiUsageMenuBar.app
```

## 开源许可

本项目基于 MIT 开源许可协议发布，详见许可证文件 `LICENSE`。
