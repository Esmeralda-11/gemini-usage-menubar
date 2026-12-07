# Gemini 用量菜单栏（Gemini Usage MenuBar · v4.3.1）

一款运行在 macOS 菜单栏的原生毛玻璃额度卡片，配合极简只读的浏览器扩展桥接，在本地安静展示 Gemini 网页版当前用量余量与重置时刻。

## 核心特性

- **原生毛玻璃菜单栏卡片**：基于苹果原生弹出面板 `NSPopover` 构建，点击卡片外部即自动收起，不弹独立浏览器窗口，也不占用全局快捷键；界面区分当前窗口余量主焦点与每周余量参照，辅以克制的环形冷却提示。
- **开窗自动刷新与手动刷新分离**：在右上角「…」菜单中可配置 `5 / 10（默认）/ 15 / 30 分钟 / 仅手动刷新` 或自定义分钟数；未满间隔点开时直接秒读本地缓存，跨过重置时刻后自动确认一次，点击右上角刷新按钮可随时手动更新（含 60 秒防连点冷却）。
- **诚实底栏状态与内置同步规则页**：缓存正常时以绿点显示 `X 分钟前同步`；偶发超时或本次未取到新快照时不弹刺眼告警框，改以灰点如实提示 `X 分钟前 · 本次未更新`。展开菜单中的「同步规则与说明」可在原卡片内查看当前刷新节奏与冷却策略。
- **三层页面解析兜底**：共享页面解析器 `chrome-bridge/parser.js` 先识别页面标准进度条（兼容隐藏无障碍属性与开放影子文档树 `Shadow DOM`），未命中时回退至排除侧边栏干扰的结构化文本匹配；解析超时仅向本地启动诊断日志 `~/.gemini-usage/host-boot.log` 记录一行纯数字结构计数。
- **零后台常驻轮询、零密码凭证导出**：合上菜单栏卡片期间不发起无意义的网页轮询，不读取、不解密也不外传任何浏览器会话令牌或账号密码。

## 为什么采用「只读浏览器桥接 + 冷却保护」

1. **官方暂无个人版实时额度开放接口**：Google 目前未向个人订阅账号提供公开的 Gemini 网页额度查询接口，用量百分比与重置时刻仅渲染在登录后的用量页面 `https://gemini.google.com/usage`。
2. **高频抓取会触发官方风控限流**：短时间内密集打开或刷新用量页，容易触发网页端「出了点问题」临时限流拦截。为此本项目复用用户本人已登录的浏览器标签页只读提取页面数字，并默认启用开窗间隔缓存与 60 秒手动冷却保护。

## 3 步快速开始

### 前置条件

- 系统版本：macOS 14.0（Sonoma）及以上（同时支持苹果自研芯片架构 `arm64` 与英特尔芯片架构 `x86_64`）
- 编译工具：苹果命令行开发工具 Xcode Command Line Tools（可执行安装命令 `xcode-select --install`）
- 运行环境：JavaScript 运行时 Node.js 18 及以上
- 浏览器：Google Chrome、Microsoft Edge 或 Brave

### 安装步骤

1. **编译应用并注册本地桥接宿主**：在仓库根目录执行一键构建脚本 `./build.sh`。该脚本会自动按本机芯片架构编译 Swift 6 菜单栏应用包 `GeminiUsageMenuBar.app`（应用包标识 `com.esmeralda.gemini-usage-menubar`，版本号 `4.3.1`，构建号 `44`），并调用桥接注册脚本 `./register-bridge.sh` 部署原生消息宿主 `com.esmeralda.gemini_usage_bridge` 及完成洁净环境握手自检。
   ```sh
   ./build.sh
   ```
2. **加载只读浏览器扩展**：在浏览器地址栏打开扩展管理页面 `chrome://extensions`（Edge 为扩展页面 `edge://extensions`），开启右上角「开发者模式」，将仓库内的浏览器扩展目录 `chrome-bridge` 直接拖入页面（扩展清单 `chrome-bridge/manifest.json` 内置公开公钥以固定扩展标识 `nnicicidikekpkldgibphoolhpaaegjg`，确保与本地原生消息白名单精确匹配）。
3. **启动菜单栏卡片**：确保浏览器已登录 Gemini 网页版，双击打开或通过命令行启动菜单栏应用包 `GeminiUsageMenuBar.app`，点击屏幕顶部菜单栏图标即可查看额度。
   ```sh
   open ./GeminiUsageMenuBar.app
   ```

## 隐私与安全说明

- **纯本地存储与严格权限隔离**：所有快照缓存、原生消息宿主脚本与本地通信套接字均仅保存在当前用户主目录下的本地数据目录 `~/.gemini-usage/`（其中宿主部署目录为 `~/.gemini-usage/host/`），目录权限设为仅本人可访问的 `0700`，数据与清单文件权限设为 `0600`。
- **零第三方服务器**：扩展与菜单栏应用之间仅通过浏览器标准原生消息通道（Native Messaging 标准输入输出流）与本机受限目录通信，不开设任何本地网络监听端口，也不连接任何第三方服务器。
- **最小只读采集面**：扩展站点权限严格收窄至用量页面 `https://gemini.google.com/usage*` 与 `https://gemini.google.com/u/*/usage*`，不触碰普通对话页、Cookie、请求头凭证或聊天正文。

## 本地测试与卸载方式

### 本地自检与单元测试

运行页面解析器回归测试命令 `node tests/run-tests.mjs` 与菜单栏应用内置自检参数 `--self-test`：

```sh
node tests/run-tests.mjs
./GeminiUsageMenuBar.app/Contents/MacOS/GeminiUsageMenuBar --self-test
```

如需单独重新注册原生消息宿主并执行洁净环境（清空环境变量仅保留主目录 `env -i HOME="$HOME"`）握手测试：

```sh
./register-bridge.sh
```

### 完整卸载步骤

1. 退出菜单栏应用，并在浏览器扩展管理页面 `chrome://extensions` 中移除「Gemini 额度静默桥」。
2. 清理开机自启代理 LaunchAgent 配置、各浏览器原生消息宿主清单、本地运行目录 `~/.gemini-usage/` 与编译产物 `GeminiUsageMenuBar.app`：

```sh
pkill -x GeminiUsageMenuBar 2>/dev/null || true
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.esmeralda.gemini-usage-menubar.plist" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.esmeralda.gemini-usage-menubar.plist"
rm -f "$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.esmeralda.gemini_usage_bridge.json"
rm -f "$HOME/Library/Application Support/Microsoft Edge/NativeMessagingHosts/com.esmeralda.gemini_usage_bridge.json"
rm -f "$HOME/Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts/com.esmeralda.gemini_usage_bridge.json"
rm -rf "$HOME/.gemini-usage" ./GeminiUsageMenuBar.app
```

## 开源许可

本项目基于 MIT 开源许可协议发布，详见许可证文件 `LICENSE`（版权声明 `Copyright (c) 2026 Esmeralda-11`）。
