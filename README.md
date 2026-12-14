# Gemini 用量菜单栏（Gemini Usage MenuBar · v5.2.0）

运行在 macOS 菜单栏的原生毛玻璃额度卡片，配合极简只读的浏览器扩展桥接，在本地安静展示 Gemini 网页版当前用量余量与重置时刻。

## v5.2.0 核心特性

- **极简克制的新版本检测与诚实反馈（零后台偷刷）**：完全不设后台轮询定时器；仅在主动点开菜单栏弹窗时按需执行一次静默异步检测（成功后冷却 24 小时，失败时短退避 1 小时且绝不弹窗打扰），并在状态栏右键菜单提供「检查更新…」手动即时检测。默认优先读取免 API 配额限流的 GitHub 官方版本源 `releases.atom`（同时覆盖正式 Release 与纯版本 Tag，支持条件请求头 `If-None-Match` 304 缓存续命），异常时自动回退至接口 `releases/latest` 与 `tags`，并严格校验跳转地址白名单；本地更新状态文件 `~/.gemini-usage/update-state.json` 以权限 `0600` 原子落盘，发现未忽略的新版本时展示单行温和内联提示（支持一键跳转或按版本忽略），检查失败时如实说明原因并提供手动打开版本发布页兜底入口。
- **纯 Swift 6 纯净生产单体（零 Node.js、开发自检彻底解耦）**：菜单栏应用包 `GeminiUsageMenuBar.app` 与原生消息宿主进程均由纯 Swift 6 编译生成，零第三方运行时依赖；自检测试套件文件 `Sources/SelfTests.swift` 与编译条件开关 `DEV_TOOLS` 仅在开发自检模式下参与临时编译，正式应用包与宿主二进制保持 100% 纯净。
- **Swift 单一归一化真相源与浏览器隐私防火墙**：浏览器解析脚本 `chrome-bridge/parser.js` 仅保留首道邮箱脱敏函数 `redactEmail()` 与轻量完全重复条去重，确保邮箱绝不跨出原生消息通道；窗口类型推断、多天重置打分、短周期纠偏、中文标签标准化与排序统一收归核心模型文件 `Sources/Core.swift` 的归一化方法 `QuotaItem.normalizeItems`。
- **精简握手协议与温和扩展版本提醒**：原生宿主状态信封收敛为扩展实际读取的最小字段集合，并通过扩展版本字段 `extVersion` 与语义版本号比较检测版本漂移；当已连接扩展版本低于应用主版本号 `CFBundleShortVersionString` 时，仅展示单行温和内联刷新提示，与新版本提示条视觉统一、互不挤压，不阻断额度展示。
- **基于 Chrome 配置的多账号隔离**：以每个独立的 Chrome 浏览器配置（Profile）作为天然隔离容器，按配置独立落盘快照文件 `~/.gemini-usage/snapshots/<safeKey>.json` 与分配置刷新锁；单配置自动关联，多配置支持一次性本地哈希令牌绑定与菜单栏一键切换，绝不申请身份邮箱权限，也不读取或导出任何邮箱地址、会话凭证与聊天内容。
- **关窗零后台轮询与宽容冷启动梯度**：后台心跳周期放宽至 60 秒（配合 180 秒三倍存活冗余阈值），关窗期间绝不定时抓取网页；按需静默同步支持复用后台标签页 15 秒、新建后台标签页 17 秒、宿主在途超时 22 秒与本地套接字读取超时 25 秒的严格递增时间梯度（含 60 秒冷却与上游限流 180 秒退避保护），绝不干扰前台浏览。

## 3 步快速安装与升级

### 前置条件

- 系统环境：macOS 14.0（Sonoma）及以上（支持苹果自研芯片架构 `arm64` 与英特尔芯片架构 `x86_64`）
- 编译工具：Swift 6.0+ 编译器（Xcode 16+ Command Line Tools，可执行安装命令 `xcode-select --install`）
- 浏览器：Google Chrome（无需安装 Node.js）

### 全新安装步骤

1. **编译纯净应用并注册原生宿主**：在仓库根目录执行构建脚本 `./build.sh`，自动编译纯 Swift 6 正式版菜单栏应用包 `GeminiUsageMenuBar.app` 并向 Google Chrome 注册原生消息宿主 `com.esmeralda.gemini_usage_bridge`。
   ```sh
   ./build.sh
   ```
2. **加载只读浏览器扩展**：在目标 Google Chrome 配置窗口打开扩展管理页 `chrome://extensions`，开启右上角「开发者模式」，将仓库内的扩展桥接目录 `chrome-bridge` 拖入页面（固定扩展标识 `nnicicidikekpkldgibphoolhpaaegjg`）。
3. **启动菜单栏应用**：确认对应 Chrome 配置已登录 Gemini 网页版用量页，启动菜单栏应用即可查看额度并在多配置间切换。
   ```sh
   open ./GeminiUsageMenuBar.app
   ```

### 已安装用户升级步骤

1. **拉取最新代码并重新编译**：获取仓库最新正式版本代码后，先退出旧版菜单栏应用，再运行构建脚本 `./build.sh` 更新应用包与原生消息宿主（若此前已将应用移入系统「应用程序」目录，可在启动新版本后通过右键菜单重新同步覆盖，或手动将新编译的 `GeminiUsageMenuBar.app` 拖入「应用程序」替换）。
   ```sh
   git pull --ff-only
   pkill -x GeminiUsageMenuBar 2>/dev/null || true
   ./build.sh
   open ./GeminiUsageMenuBar.app
   ```
2. **刷新 Chrome 扩展**：在已安装扩展的 Google Chrome 配置窗口打开扩展管理页 `chrome://extensions`，点击「Gemini 额度静默桥」卡片右下角的刷新按钮 `↻`，即可消除扩展旧版提示并同步至 `v5.2.0`。

## 本地自检与卸载

### 开发自检、离屏预览与可选解析器单元测试

正式应用包默认不含自检与离屏预览代码；执行构建脚本自检参数 `./build.sh --test` 可在临时构建目录 `.build/` 编译带开发工具宏 `DEV_TOOLS` 的测试二进制并运行全套纯 Swift 自检（结束后自动清理，不污染正式应用包 `GeminiUsageMenuBar.app`），亦可通过预览渲染参数 `--render-preview` 输出双倍视网膜离屏预览图。若本机装有 Node.js，可额外运行页面解析器回归测试脚本 `tests/parser-tests.mjs`（覆盖 `T01..T17` 真实页面提取与隐私安全边界）：

```sh
./build.sh --test
./build.sh --render-preview /tmp/gemini-usage-previews
node tests/parser-tests.mjs
```

### 完整卸载（仅清理 Google Chrome 与本地状态）

1. 退出菜单栏应用，并在 Google Chrome 扩展管理页 `chrome://extensions` 中移除「Gemini 额度静默桥」。
2. 清理登录自启清单、Google Chrome 原生消息宿主清单、本地状态目录 `~/.gemini-usage/` 与应用包 `GeminiUsageMenuBar.app`：

```sh
pkill -x GeminiUsageMenuBar 2>/dev/null || true
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.esmeralda.gemini-usage-menubar.plist" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.esmeralda.gemini-usage-menubar.plist"
rm -f "$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.esmeralda.gemini_usage_bridge.json"
rm -rf "$HOME/.gemini-usage" ./GeminiUsageMenuBar.app
```

## 开源许可

基于 MIT 开源许可协议发布，详见许可证文件 `LICENSE`。
