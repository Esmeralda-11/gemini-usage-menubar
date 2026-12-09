# Gemini 用量菜单栏（Gemini Usage MenuBar · v5.0.0）

运行在 macOS 菜单栏的原生毛玻璃额度卡片，配合极简只读的浏览器扩展桥接，在本地安静展示 Gemini 网页版当前用量余量与重置时刻。

## v5.0.0 核心特性

- **纯 Swift 6 单体架构（零 Node.js、零外部运行时）**：菜单栏应用包 `GeminiUsageMenuBar.app` 与原生消息宿主进程均由纯 Swift 6 编译生成，彻底告别 Node.js 或任何第三方运行时依赖。
- **零 Node.js 极简双层结构**：彻底移除 `bridge-host.mjs`、Shell 包装脚本与独立注册脚本，将宿主与菜单栏收归同一份纯 Swift 6 编译产物；所有账号切换与偏好设置统一收归原生 macOS 菜单栏，扩展弹窗仅保留连接状态指示灯与「检测连接」「立即同步」两枚诊断按钮。全仓按苹果官方格式规范（`swift-format` + 标准 2 空格缩进）保持高可读性，生产代码较 v4.4.0（8,810 行）净减 29% 至约 6,250 行。
- **基于 Chrome 配置的多账号隔离**：以每个独立的 Chrome 浏览器配置（Profile）作为天然隔离容器，按配置独立落盘快照文件 `~/.gemini-usage/snapshots/<safeKey>.json` 与分配置刷新锁；单配置自动关联，多配置支持一次性本地哈希令牌绑定与菜单栏一键切换，绝不申请身份邮箱权限，也不读取或导出任何邮箱地址、会话凭证与聊天内容。
- **关窗零后台轮询、按需静默同步**：后台保活定时器仅维持本地原生消息通道连接，绝不在后台定时抓取网页。点开菜单栏卡片时按所设刷新间隔（默认 10 分钟，支持仅手动刷新）秒读本地快照或静默复用非活跃后台标签页（含 60 秒冷却与上游限流 180 秒退避保护），绝不干扰正在浏览的前台标签页。

## 3 步快速安装

### 前置条件

- 系统环境：macOS 14.0（Sonoma）及以上（支持苹果自研芯片架构 `arm64` 与英特尔芯片架构 `x86_64`）
- 编译工具：Swift 6.0+ 编译器（Xcode 16+ Command Line Tools，可执行安装命令 `xcode-select --install`）
- 浏览器：Google Chrome（无需安装 Node.js）

### 安装步骤

1. **编译应用并注册原生宿主**：在仓库根目录执行构建脚本 `./build.sh`，自动编译纯 Swift 6 菜单栏应用包 `GeminiUsageMenuBar.app` 并向 Google Chrome 注册原生消息宿主 `com.esmeralda.gemini_usage_bridge`。
   ```sh
   ./build.sh
   ```
2. **加载只读浏览器扩展**：在目标 Google Chrome 配置窗口打开扩展管理页 `chrome://extensions`，开启右上角「开发者模式」，将仓库内的扩展桥接目录 `chrome-bridge` 拖入页面（固定扩展标识 `nnicicidikekpkldgibphoolhpaaegjg`）。
3. **启动菜单栏应用**：确认对应 Chrome 配置已登录 Gemini 网页版 `https://gemini.google.com/usage`，启动菜单栏应用即可查看额度并在多配置间切换。
   ```sh
   open ./GeminiUsageMenuBar.app
   ```

## 本地自检与卸载

### 自检与可选单元测试

执行纯 Swift 内置自检参数 `--self-test`（零外部依赖）；若本机装有 Node.js，也可额外运行页面解析器回归测试脚本 `tests/parser-tests.mjs`（覆盖 `T01..T17` 真实页面结构与安全边界）：

```sh
./GeminiUsageMenuBar.app/Contents/MacOS/GeminiUsageMenuBar --self-test
node tests/parser-tests.mjs
```

### 完整卸载（仅清理 Google Chrome 与本地状态）

1. 退出菜单栏应用，并在 Google Chrome 扩展管理页 `chrome://extensions` 中移除「Gemini 额度静默桥」。
2. 清理登录自启项、Google Chrome 原生消息宿主清单、本地状态目录 `~/.gemini-usage/` 与应用包 `GeminiUsageMenuBar.app`：

```sh
pkill -x GeminiUsageMenuBar 2>/dev/null || true
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.esmeralda.gemini-usage-menubar.plist" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.esmeralda.gemini-usage-menubar.plist"
rm -f "$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.esmeralda.gemini_usage_bridge.json"
rm -rf "$HOME/.gemini-usage" ./GeminiUsageMenuBar.app
```

## 开源许可

基于 MIT 开源许可协议发布，详见许可证文件 `LICENSE`。
