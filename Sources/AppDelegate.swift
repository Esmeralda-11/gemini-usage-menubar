import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - Menu Bar Icon + Glanceable Percentage Renderer

enum MenuBarIconFactory {
    @MainActor
    static func makeSparkleIcon(tint: NSColor? = nil) -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let isTemplate = (tint == nil)
        let image = NSImage(size: size, flipped: false) { _ in
            (tint ?? NSColor.labelColor).setFill()

            let cx: CGFloat = 7.4
            let cy: CGFloat = 7.6
            let outerR: CGFloat = 6.2
            let ctrl: CGFloat = 1.45

            let mainPath = NSBezierPath()
            mainPath.move(to: NSPoint(x: cx, y: cy + outerR))
            mainPath.curve(to: NSPoint(x: cx + outerR, y: cy), controlPoint1: NSPoint(x: cx + ctrl, y: cy + ctrl), controlPoint2: NSPoint(x: cx + ctrl, y: cy + ctrl))
            mainPath.curve(to: NSPoint(x: cx, y: cy - outerR), controlPoint1: NSPoint(x: cx + ctrl, y: cy - ctrl), controlPoint2: NSPoint(x: cx + ctrl, y: cy - ctrl))
            mainPath.curve(to: NSPoint(x: cx - outerR, y: cy), controlPoint1: NSPoint(x: cx - ctrl, y: cy - ctrl), controlPoint2: NSPoint(x: cx - ctrl, y: cy - ctrl))
            mainPath.curve(to: NSPoint(x: cx, y: cy + outerR), controlPoint1: NSPoint(x: cx - ctrl, y: cy + ctrl), controlPoint2: NSPoint(x: cx - ctrl, y: cy + ctrl))
            mainPath.close()
            mainPath.fill()

            let sx: CGFloat = 12.8
            let sy: CGFloat = 12.8
            let sr: CGFloat = 2.3
            let sc: CGFloat = 0.55

            let smallPath = NSBezierPath()
            smallPath.move(to: NSPoint(x: sx, y: sy + sr))
            smallPath.curve(to: NSPoint(x: sx + sr, y: sy), controlPoint1: NSPoint(x: sx + sc, y: sy + sc), controlPoint2: NSPoint(x: sx + sc, y: sy + sc))
            smallPath.curve(to: NSPoint(x: sx, y: sy - sr), controlPoint1: NSPoint(x: sx + sc, y: sy - sc), controlPoint2: NSPoint(x: sx + sc, y: sy - sc))
            smallPath.curve(to: NSPoint(x: sx - sr, y: sy), controlPoint1: NSPoint(x: sx - sc, y: sy - sc), controlPoint2: NSPoint(x: sx - sc, y: sy - sc))
            smallPath.curve(to: NSPoint(x: sx, y: sy + sr), controlPoint1: NSPoint(x: sx - sc, y: sy + sc), controlPoint2: NSPoint(x: sx - sc, y: sy + sc))
            smallPath.close()
            smallPath.fill()
            return true
        }
        image.isTemplate = isTemplate
        return image
    }

    @MainActor
    static func makePercentTitle(_ numberText: String, suffix: String, color: NSColor?) -> NSAttributedString {
        let numFont = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .medium)
        let sufFont = NSFont.systemFont(ofSize: 10.0, weight: .medium)
        let result = NSMutableAttributedString()

        var numAttrs: [NSAttributedString.Key: Any] = [.font: numFont]
        var sufAttrs: [NSAttributedString.Key: Any] = [.font: sufFont, .baselineOffset: 0.3]
        if let color {
            numAttrs[.foregroundColor] = color
            sufAttrs[.foregroundColor] = color
        }

        result.append(NSAttributedString(string: " \(numberText)", attributes: numAttrs))
        if !suffix.isEmpty {
            result.append(NSAttributedString(string: suffix, attributes: sufAttrs))
        }
        return result
    }
}

// MARK: - Honest Menu Title Formatters (Testable Pure Helpers)

enum ProfileMenuEntry: Equatable, Sendable {
    case item(dir: String, title: String, isChecked: Bool)
    case separator
}

enum MenuTitleFormatter {
    static let autoRefreshPresets: [(minutes: Int, title: String)] = [
        (5, "5 分钟"),
        (10, "10 分钟（默认）"),
        (15, "15 分钟"),
        (30, "30 分钟"),
        (0, "仅手动"),
    ]

    static func profileStatusLabel(_ profile: ChromeProfileInfo, disambiguateDir: Bool = false) -> String {
        let baseName = (disambiguateDir && profile.displayName != profile.dir)
            ? "\(profile.displayName) (\(profile.dir))"
            : profile.displayName
        switch profile.status {
        case .connected:
            return "\(baseName)（已连接）"
        case .chromeClosed:
            return "\(baseName)（未打开）"
        case .extensionMissing:
            return "\(baseName)（未安装扩展）"
        }
    }

    static func buildProfileMenuEntries(
        profiles: [ChromeProfileInfo],
        activeProfileDir: String
    ) -> [ProfileMenuEntry] {
        var nameCounts: [String: Int] = [:]
        for p in profiles {
            nameCounts[p.displayName, default: 0] += 1
        }
        let ready = profiles.filter { $0.status == .connected || $0.status == .chromeClosed }
        let missing = profiles.filter { $0.status == .extensionMissing }

        var entries: [ProfileMenuEntry] = []
        for profile in ready {
            let dup = (nameCounts[profile.displayName] ?? 0) > 1
            entries.append(.item(
                dir: profile.dir,
                title: profileStatusLabel(profile, disambiguateDir: dup),
                isChecked: profile.dir == activeProfileDir
            ))
        }
        if !ready.isEmpty && !missing.isEmpty {
            entries.append(.separator)
        }
        for profile in missing {
            let dup = (nameCounts[profile.displayName] ?? 0) > 1
            entries.append(.item(
                dir: profile.dir,
                title: profileStatusLabel(profile, disambiguateDir: dup),
                isChecked: profile.dir == activeProfileDir
            ))
        }
        return entries
    }
}

// MARK: - App Delegate (Pure Native Transient NSPopover, Zero Background Polling)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let viewModel = UsageViewModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        LaunchAtLoginHelper.repairPathIfMoved()
        installHiddenEditMenu()

        let hosting = NSHostingController(
            rootView: PopoverContentView(
                viewModel: viewModel,
                onOpenSettingsMenu: { [weak self] anchorView in
                    self?.showSettingsMenu(anchorView: anchorView)
                },
                onOpenAutoRefreshMenu: { [weak self] anchorView in
                    self?.showAutoRefreshMenu(anchorView: anchorView)
                },
                onOpenProfileMenu: { [weak self] anchorView in
                    self?.showProfileSwitchMenu(anchorView: anchorView)
                }
            )
        )
        hosting.sizingOptions = [.preferredContentSize]

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = hosting
        popover.delegate = self

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }

        viewModel.onMenuBarNeedsUpdate = { [weak self] in
            self?.refreshMenuBarAppearance()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        refreshMenuBarAppearance()
    }

    /// Updates UI clock and reloads local snapshot cache ONLY — NEVER triggers refresh on wake.
    @objc private func handleSystemDidWake() {
        viewModel.handleSystemDidWake()
        refreshMenuBarAppearance()
    }

    private func refreshMenuBarAppearance() {
        guard let button = statusItem.button else { return }
        let snap = viewModel.snapshot
        let cfg = viewModel.config
        let now = viewModel.nowMs
        let showPercent = (cfg.menuBarStyle == "sparkle_percent")

        let tightest = snap.tightestItem(at: now)
        let allExpired = !snap.items.isEmpty && snap.items.allSatisfy { $0.isExpired(at: now) }
        let anyExpired = snap.anyExpired(at: now)

        let semanticColor: NSColor? = {
            guard let tightest, !allExpired else { return nil }
            let rem = tightest.remainingPercent
            if rem <= 15 {
                return NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                        ? NSColor(calibratedRed: 0.94, green: 0.39, blue: 0.37, alpha: 1.0)
                        : NSColor(calibratedRed: 0.79, green: 0.23, blue: 0.21, alpha: 1.0)
                }
            }
            if rem <= 35 {
                return NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                        ? NSColor(calibratedRed: 0.94, green: 0.71, blue: 0.33, alpha: 1.0)
                        : NSColor(calibratedRed: 0.76, green: 0.47, blue: 0.06, alpha: 1.0)
                }
            }
            return nil
        }()

        button.image = MenuBarIconFactory.makeSparkleIcon(tint: semanticColor)

        if showPercent {
            if allExpired {
                button.attributedTitle = MenuBarIconFactory.makePercentTitle("···", suffix: "", color: nil)
            } else if let tightest {
                let pct = tightest.displayPercent(metricMode: cfg.metricMode)
                button.attributedTitle = MenuBarIconFactory.makePercentTitle("\(pct)", suffix: "%", color: semanticColor)
            } else {
                button.attributedTitle = NSAttributedString(string: "")
            }
        } else {
            button.attributedTitle = NSAttributedString(string: "")
        }

        if viewModel.isRefreshing {
            button.alphaValue = 0.62
        } else if !viewModel.bridgeConnected && !snap.hasData {
            button.alphaValue = 0.48
        } else if !viewModel.bridgeConnected || allExpired {
            button.alphaValue = 0.68
        } else if anyExpired {
            button.alphaValue = 0.75
        } else {
            button.alphaValue = 1.0
        }

        let profileTag = viewModel.shouldShowActiveProfileChip ? "「\(viewModel.activeProfileDisplayName)」 · " : ""
        let stateHint = viewModel.bridgeConnected ? viewModel.relativeUpdatedText : viewModel.footerStatusText
        button.toolTip = "Gemini 用量（\(profileTag)\(stateHint) · 左键查看 · 右键设置）"
    }

    private func installHiddenEditMenu() {
        let mainMenu = NSMenu()
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }
        let isRight = event.type == .rightMouseDown || event.modifierFlags.contains(.control)
        if isRight {
            if popover.isShown { popover.performClose(nil) }
            showSettingsMenu(anchorView: sender)
        } else {
            togglePopover()
        }
    }

    private func openPopoverIfNeeded(triggerAutoRefresh: Bool) {
        guard let button = statusItem.button else { return }
        if !popover.isShown {
            viewModel.startTicking()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            if triggerAutoRefresh {
                viewModel.requestRefreshIfAllowed(manual: false)
            }
        }
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        openPopoverIfNeeded(triggerAutoRefresh: true)
    }

    func popoverDidClose(_ notification: Notification) {
        viewModel.notifyPopoverDidClose()
        viewModel.stopTicking()
        refreshMenuBarAppearance()
    }

    // MARK: - Settings & Chrome Profile Menus

    private func buildAutoRefreshSubmenu(currentMinutes: Int) -> NSMenu {
        let autoRefreshSubmenu = NSMenu()
        var matchedAutoPreset = false
        for preset in MenuTitleFormatter.autoRefreshPresets {
            let item = NSMenuItem(title: preset.title, action: #selector(selectAutoRefreshPreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.minutes
            if currentMinutes == preset.minutes {
                item.state = .on
                matchedAutoPreset = true
            }
            autoRefreshSubmenu.addItem(item)
        }
        autoRefreshSubmenu.addItem(.separator())
        let customAutoItem = NSMenuItem(
            title: matchedAutoPreset ? "自定义…" : "自定义（\(currentMinutes) 分钟）…",
            action: #selector(editCustomAutoRefreshMinutes),
            keyEquivalent: ""
        )
        customAutoItem.target = self
        if !matchedAutoPreset {
            customAutoItem.state = .on
        }
        autoRefreshSubmenu.addItem(customAutoItem)
        return autoRefreshSubmenu
    }

    private func buildProfileSwitchSubmenu() -> NSMenu {
        let profileMenu = NSMenu()
        let entries = MenuTitleFormatter.buildProfileMenuEntries(
            profiles: viewModel.profiles,
            activeProfileDir: viewModel.config.activeProfileDir
        )

        if entries.isEmpty {
            let emptyItem = NSMenuItem(title: "未检测到 Chrome 账号配置", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            profileMenu.addItem(emptyItem)
        } else {
            for entry in entries {
                switch entry {
                case .separator:
                    profileMenu.addItem(.separator())
                case let .item(dir, title, isChecked):
                    let item = NSMenuItem(title: title, action: #selector(selectChromeProfile(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = dir
                    item.state = isChecked ? .on : .off
                    profileMenu.addItem(item)
                }
            }
        }
        profileMenu.addItem(.separator())
        let renameItem = NSMenuItem(title: "重命名当前账号…", action: #selector(renameActiveChromeProfile), keyEquivalent: "")
        renameItem.target = self
        profileMenu.addItem(renameItem)
        let addItem = NSMenuItem(title: "添加 Chrome 账号…", action: #selector(addCustomChromeProfile), keyEquivalent: "")
        addItem.target = self
        profileMenu.addItem(addItem)
        return profileMenu
    }

    private func showAutoRefreshMenu(anchorView: NSView) {
        let menu = buildAutoRefreshSubmenu(currentMinutes: viewModel.config.autoRefreshMinutes)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 6), in: anchorView)
    }

    private func showProfileSwitchMenu(anchorView: NSView) {
        viewModel.reloadFromDisk()
        let menu = buildProfileSwitchSubmenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 6), in: anchorView)
    }

    private func showSettingsMenu(anchorView: NSView) {
        viewModel.reloadFromDisk()
        let menu = NSMenu()
        let cfg = viewModel.config

        let barPctItem = NSMenuItem(title: "菜单栏显示百分比", action: #selector(toggleMenuBarPercent), keyEquivalent: "")
        barPctItem.target = self
        barPctItem.state = (cfg.menuBarStyle == "sparkle_percent") ? .on : .off
        menu.addItem(barPctItem)

        let metricMenuItem = NSMenuItem(title: "额度显示口径", action: nil, keyEquivalent: "")
        let metricSubmenu = NSMenu()
        let remainItem = NSMenuItem(title: "显示剩余额度", action: #selector(selectMetricRemaining), keyEquivalent: "")
        remainItem.target = self
        remainItem.state = (cfg.metricMode != "used") ? .on : .off
        let usedItem = NSMenuItem(title: "显示已用额度", action: #selector(selectMetricUsed), keyEquivalent: "")
        usedItem.target = self
        usedItem.state = (cfg.metricMode == "used") ? .on : .off
        metricSubmenu.addItem(remainItem)
        metricSubmenu.addItem(usedItem)
        metricMenuItem.submenu = metricSubmenu
        menu.addItem(metricMenuItem)

        let autoRefreshMenuItem = NSMenuItem(title: "开窗自动刷新", action: nil, keyEquivalent: "")
        autoRefreshMenuItem.submenu = buildAutoRefreshSubmenu(currentMinutes: cfg.autoRefreshMinutes)
        menu.addItem(autoRefreshMenuItem)

        let rulesItem = NSMenuItem(title: "同步规则与说明", action: #selector(openSyncRulesSheet), keyEquivalent: "")
        rulesItem.target = self
        menu.addItem(rulesItem)

        menu.addItem(.separator())

        let profileMenuItem = NSMenuItem(title: "切换 Chrome 账号", action: nil, keyEquivalent: "")
        profileMenuItem.submenu = buildProfileSwitchSubmenu()
        menu.addItem(profileMenuItem)

        let openPageItem = NSMenuItem(title: "在 Chrome 打开用量页", action: #selector(openUsagePageInChrome), keyEquivalent: "")
        openPageItem.target = self
        menu.addItem(openPageItem)

        menu.addItem(.separator())

        if !LaunchAtLoginHelper.isInStandardApplicationsFolder {
            let installItem = NSMenuItem(title: "移入「应用程序」并开启自启", action: #selector(installAndEnableLogin), keyEquivalent: "")
            installItem.target = self
            menu.addItem(installItem)
        } else {
            let loginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
            loginItem.target = self
            loginItem.state = LaunchAtLoginHelper.isEnabled ? .on : .off
            menu.addItem(loginItem)
        }

        let extItem = NSMenuItem(title: "打开扩展目录", action: #selector(openExtensionFolder), keyEquivalent: "")
        extItem.target = self
        menu.addItem(extItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 6), in: anchorView)
    }

    @objc private func openSyncRulesSheet() {
        openPopoverIfNeeded(triggerAutoRefresh: false)
        viewModel.requestShowRulesSheet()
    }

    @objc private func toggleMenuBarPercent() {
        viewModel.toggleMenuBarStyle()
    }

    @objc private func selectMetricRemaining() {
        if viewModel.config.metricMode != "remaining" {
            viewModel.toggleMetricMode()
        }
    }

    @objc private func selectMetricUsed() {
        if viewModel.config.metricMode != "used" {
            viewModel.toggleMetricMode()
        }
    }

    @objc private func selectAutoRefreshPreset(_ sender: NSMenuItem) {
        viewModel.setAutoRefreshMinutes(sender.tag)
    }

    @objc private func selectChromeProfile(_ sender: NSMenuItem) {
        guard let dir = sender.representedObject as? String else { return }
        viewModel.selectProfile(dir)
    }

    @objc private func renameActiveChromeProfile() {
        if popover.isShown { popover.performClose(nil) }
        NSApp.activate(ignoringOtherApps: true)
        let activeDir = viewModel.config.activeProfileDir
        let alert = NSAlert()
        alert.messageText = "重命名当前账号（\(activeDir)）"
        alert.informativeText = "输入更易辨认的显示名称（留空可恢复 Chrome 自动识别名称）："
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "恢复默认")
        alert.addButton(withTitle: "取消")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = viewModel.activeProfileDisplayName
        field.placeholderString = "例如：主号 / 工作账号"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            viewModel.renameActiveProfile(displayName: field.stringValue)
        } else if resp == .alertSecondButtonReturn {
            viewModel.renameActiveProfile(displayName: "")
        }
    }

    @objc private func addCustomChromeProfile() {
        if popover.isShown { popover.performClose(nil) }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "添加 Chrome 账号配置"
        alert.informativeText = "在目标 Chrome 窗口访问 chrome://version 可查看「个人资料路径」末尾目录名（如 Default、Profile 2）："
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        let dirField = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        dirField.placeholderString = "配置目录名（例如 Profile 2）"
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        nameField.placeholderString = "显示名称（选填，例如 工作账号）"
        container.addSubview(dirField)
        container.addSubview(nameField)
        alert.accessoryView = container
        alert.window.initialFirstResponder = dirField

        if alert.runModal() == .alertFirstButtonReturn {
            let dir = dirField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if BridgePaths.safeProfileKey(dir) != nil {
                viewModel.addCustomProfile(dir: dir, displayName: name.isEmpty ? dir : name)
            } else {
                let err = NSAlert()
                err.alertStyle = .warning
                err.messageText = "配置目录名格式不正确"
                err.informativeText = "请输入合法的 Chrome 配置目录名（如 Default 或 Profile 2，不可包含路径斜杠）。"
                err.addButton(withTitle: "好")
                err.runModal()
            }
        }
    }

    @objc private func editCustomAutoRefreshMinutes() {
        if popover.isShown { popover.performClose(nil) }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "自定义开窗自动刷新间隔"
        alert.informativeText = "请输入 1 ~ 1440 之间的整数分钟（仅在你点开卡片且距上次已满该分钟数时才刷新，关窗期间零后台轮询）："
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "恢复默认")
        alert.addButton(withTitle: "取消")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = viewModel.config.autoRefreshMinutes > 0 ? "\(viewModel.config.autoRefreshMinutes)" : "10"
        field.placeholderString = "1 ~ 1440"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let minutes = Int(trimmed), (1...1440).contains(minutes) {
                viewModel.setAutoRefreshMinutes(minutes)
            } else {
                let err = NSAlert()
                err.alertStyle = .warning
                err.messageText = "分钟数格式不正确"
                err.informativeText = "请输入 1 到 1440 之间的整数分钟（例如 10 或 45）。"
                err.addButton(withTitle: "好")
                err.runModal()
            }
        } else if response == .alertSecondButtonReturn {
            viewModel.setAutoRefreshMinutes(SharedConfig.default.autoRefreshMinutes)
        }
    }

    @objc private func openUsagePageInChrome() {
        viewModel.openActiveProfileUsageInChrome()
    }

    @objc private func openExtensionFolder() {
        viewModel.openExtensionFolder()
    }

    @objc private func installAndEnableLogin() {
        if popover.isShown { popover.performClose(nil) }
        do {
            let destBundle = try LaunchAtLoginHelper.installToApplicationsAndEnableLogin()
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", "sleep 0.5 && exec /usr/bin/open -g \"$1\"", "_", destBundle.path]
            try proc.run()
            NSApp.terminate(nil)
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let err = NSAlert()
            err.alertStyle = .warning
            err.messageText = "安装到「应用程序」失败"
            err.informativeText = error.localizedDescription
            err.addButton(withTitle: "好")
            err.runModal()
        }
    }

    @objc private func toggleLaunchAtLogin() {
        try? LaunchAtLoginHelper.setEnabled(!LaunchAtLoginHelper.isEnabled)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - CLI & Application Entry Coordinator

@MainActor
enum AppEntryPoint {
    private static var retainedDelegate: AppDelegate?

    static func main() {
        Darwin.signal(SIGPIPE, SIG_IGN)

        let args = CommandLine.arguments
        if args.contains("--self-test") {
            runSwiftSelfTests()
            exit(0)
        }
        if let idx = args.firstIndex(of: "--render-preview"), idx + 1 < args.count {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            do {
                try OffscreenPreviewRenderer.renderAll(to: args[idx + 1])
                exit(0)
            } catch {
                fputs("RENDER_PREVIEW_ERROR: \(error)\n", stderr)
                exit(1)
            }
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
