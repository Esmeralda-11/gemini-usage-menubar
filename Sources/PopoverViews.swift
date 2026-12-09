import AppKit
import SwiftUI

typealias ViewState<Value> = SwiftUI.State<Value>

// MARK: - Apple-Native Frosted-Glass SwiftUI Card (v4.4.0 · Sleek 300pt Baseline)

struct GeminiSparkleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let cx = w * 0.46
        let cy = h * 0.52
        let r = min(w, h) * 0.42
        let c = r * 0.24

        var p = Path()
        p.move(to: CGPoint(x: cx, y: cy - r))
        p.addCurve(to: CGPoint(x: cx + r, y: cy), control1: CGPoint(x: cx + c, y: cy - c), control2: CGPoint(x: cx + c, y: cy - c))
        p.addCurve(to: CGPoint(x: cx, y: cy + r), control1: CGPoint(x: cx + c, y: cy + c), control2: CGPoint(x: cx + c, y: cy + c))
        p.addCurve(to: CGPoint(x: cx - r, y: cy), control1: CGPoint(x: cx - c, y: cy + c), control2: CGPoint(x: cx - c, y: cy + c))
        p.addCurve(to: CGPoint(x: cx, y: cy - r), control1: CGPoint(x: cx - c, y: cy - c), control2: CGPoint(x: cx - c, y: cy - c))
        p.closeSubpath()

        let sx = w * 0.80
        let sy = h * 0.22
        let sr = min(w, h) * 0.16
        let sc = sr * 0.24
        p.move(to: CGPoint(x: sx, y: sy - sr))
        p.addCurve(to: CGPoint(x: sx + sr, y: sy), control1: CGPoint(x: sx + sc, y: sy - sc), control2: CGPoint(x: sx + sc, y: sy - sc))
        p.addCurve(to: CGPoint(x: sx, y: sy + sr), control1: CGPoint(x: sx + sc, y: sy + sc), control2: CGPoint(x: sx + sc, y: sy + sc))
        p.addCurve(to: CGPoint(x: sx - sr, y: sy), control1: CGPoint(x: sx - sc, y: sy + sc), control2: CGPoint(x: sx - sc, y: sy + sc))
        p.addCurve(to: CGPoint(x: sx, y: sy - sr), control1: CGPoint(x: sx - sc, y: sy - sc), control2: CGPoint(x: sx - sc, y: sy - sc))
        p.closeSubpath()
        return p
    }
}

struct HoverIconButton: View {
    let systemName: String
    let tooltip: String
    var disabled: Bool = false
    let action: () -> Void

    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(disabled ? .tertiary : (hovered ? .primary : .secondary))
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered && !disabled ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(tooltip)
        .onHover { hovered = $0 }
    }
}

struct CooldownRingIndicator: View {
    let progress: Double
    let isUrgentBackoff: Bool
    let tooltip: String

    @ViewState private var hovered = false

    private var ringColor: Color {
        isUrgentBackoff ? Color.orange.opacity(0.75) : Color.accentColor.opacity(0.62)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovered ? Color.primary.opacity(0.05) : Color.clear)

            Circle()
                .stroke(Color.primary.opacity(0.11), lineWidth: 1.5)
                .frame(width: 17, height: 17)

            Circle()
                .trim(from: 0, to: CGFloat(progress))
                .stroke(ringColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 17, height: 17)
                .animation(.linear(duration: 0.95), value: progress)

            Image(systemName: "arrow.clockwise")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(isUrgentBackoff ? Color.orange.opacity(0.72) : Color.secondary.opacity(0.45))
        }
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
        .help(tooltip)
        .onHover { hovered = $0 }
    }
}

struct HoverFooterLink: View {
    let title: String
    let tooltip: String
    let action: () -> Void

    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 2.5) {
                Text(title)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(hovered ? .primary : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .padding(.trailing, -6)
        .help(tooltip)
        .onHover { hovered = $0 }
    }
}

struct HoverBackButton: View {
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("返回")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(hovered ? .primary : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .padding(.leading, -7)
        .help("返回额度主视图")
        .onHover { hovered = $0 }
    }
}

struct HoverMenuTextButton: View {
    let title: String
    let tooltip: String
    let onOpenMenu: (NSView) -> Void

    @ViewState private var hovered = false
    @ViewState private var anchorView: NSView?

    var body: some View {
        Button {
            if let anchorView {
                onOpenMenu(anchorView)
            }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovered ? .primary : .secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .padding(.leading, -6)
        .background(AnchorViewResolver(anchorView: $anchorView))
        .help(tooltip)
        .onHover { hovered = $0 }
    }
}

struct ActiveProfileChipButton: View {
    let displayName: String
    let status: ChromeProfileStatus
    let onOpenMenu: (NSView) -> Void

    @ViewState private var hovered = false
    @ViewState private var anchorView: NSView?

    private var dotColor: Color {
        switch status {
        case .connected:
            return Color.green.opacity(0.85)
        case .chromeClosed:
            return Color.secondary.opacity(0.55)
        case .extensionMissing:
            return Color.orange.opacity(0.85)
        }
    }

    var body: some View {
        Button {
            if let anchorView {
                onOpenMenu(anchorView)
            }
        } label: {
            HStack(spacing: 3.5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 4.5, height: 4.5)
                Text(displayName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(hovered ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.095 : 0.055))
            )
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .background(AnchorViewResolver(anchorView: $anchorView))
        .help("当前 Chrome 账号：\(displayName)（点击可切换）")
        .onHover { hovered = $0 }
    }
}

struct ShimmerOverlay: View {
    @ViewState private var phase: CGFloat = -0.6

    var body: some View {
        GeometryReader { geo in
            LinearGradient(
                colors: [.clear, Color.white.opacity(0.28), .clear],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: geo.size.width * 0.45)
            .offset(x: phase * geo.size.width)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: false)) {
                    phase = 1.25
                }
            }
        }
        .clipped()
    }
}

struct QuotaMeterRow: View {
    let item: QuotaItem
    let metricMode: String
    let nowMs: Double
    let isRefreshing: Bool
    var isPrimary: Bool = true
    let onToggleMetric: () -> Void

    @ViewState private var metricHovered = false

    private var expired: Bool { item.isExpired(at: nowMs) }
    private var remaining: Int { item.remainingPercent }
    private var displayedPercent: Int { item.displayPercent(metricMode: metricMode) }
    private var prefixText: String { metricMode == "used" ? "已用" : "剩余" }

    private var barGradient: LinearGradient {
        if expired {
            return LinearGradient(
                colors: [Color.primary.opacity(0.20), Color.primary.opacity(0.14)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        if remaining <= 15 {
            return LinearGradient(
                colors: [Color(red: 0.96, green: 0.41, blue: 0.37), Color(red: 0.89, green: 0.27, blue: 0.27)],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else if remaining <= 35 {
            return LinearGradient(
                colors: [Color(red: 0.96, green: 0.72, blue: 0.28), Color(red: 0.91, green: 0.56, blue: 0.16)],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            return LinearGradient(
                colors: [Color(red: 0.36, green: 0.70, blue: 1.0), Color(red: 0.22, green: 0.51, blue: 0.97)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isPrimary ? 7 : 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.normalizedLabel)
                    .font(.system(size: isPrimary ? 13 : 12, weight: .medium))
                    .foregroundStyle(isPrimary ? Color.primary.opacity(0.88) : Color.secondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Button(action: onToggleMetric) {
                    HStack(alignment: .firstTextBaseline, spacing: 3.5) {
                        if expired {
                            Text("待刷新")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(.tertiary)
                            Text("—%")
                                .font(.system(size: isPrimary ? 19 : 15, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text(prefixText)
                                .font(.system(size: isPrimary ? 11 : 10.5, weight: .regular))
                                .foregroundStyle(.secondary.opacity(0.82))
                            Text("\(displayedPercent)%")
                                .font(.system(size: isPrimary ? 19.5 : 15, weight: .semibold).monospacedDigit())
                                .foregroundStyle(isPrimary ? Color.primary : Color.primary.opacity(0.90))
                                .contentTransition(.numericText())
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(metricHovered ? Color.primary.opacity(0.07) : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .padding(.trailing, -6)
                .help("点击切换「剩余 / 已用」显示口径")
                .onHover { metricHovered = $0 }
            }

            GeometryReader { geo in
                let fillFraction = expired ? 0.0 : CGFloat(displayedPercent) / 100.0
                let width = max(0, geo.size.width * fillFraction)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.095))
                    if !expired {
                        Capsule(style: .continuous)
                            .fill(barGradient)
                            .frame(width: displayedPercent > 0 ? max(isPrimary ? 6 : 5, width) : 0)
                            .animation(.spring(response: 0.38, dampingFraction: 0.92), value: displayedPercent)
                    }
                    if isRefreshing {
                        ShimmerOverlay()
                            .clipShape(Capsule(style: .continuous))
                    }
                }
            }
            .frame(height: isPrimary ? 6 : 4.5)

            let subtitle = TimeFormatterHelper.countdownText(item: item, nowMs: nowMs, isRefreshing: isRefreshing)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(expired ? Color.orange.opacity(0.88) : Color.secondary.opacity(0.76))
                    .lineLimit(1)
            }
        }
    }
}

struct InlineNoticeCallout: View {
    let text: String

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color.orange.opacity(0.90))

            Text(text)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Color.primary.opacity(0.84))
                .lineLimit(1)
                .minimumScaleFactor(0.92)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.20), lineWidth: 0.5)
        )
    }
}

/// Sleek subtle action bar shown beneath cached quota bars when the active Chrome profile is closed.
struct ClosedChromeLaunchBar: View {
    let profileName: String
    let action: () -> Void

    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)

                Text("打开「\(profileName)」Chrome")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 2)

                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.085 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(hovered ? 0.14 : 0.09), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .help("启动或唤起「\(profileName)」对应的 Google Chrome 窗口并同步最新额度")
        .onHover { hovered = $0 }
    }
}

private struct RuleRhythmRow: View {
    let label: String
    let badgeText: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.88))
                Spacer(minLength: 6)
                Text(badgeText)
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color.primary.opacity(0.92))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.065))
                    )
            }
            Text(detail)
                .font(.system(size: 10.8, weight: .regular))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct RuleStatusLegendRow: View {
    let dotColor: Color
    let leadText: String
    let detailText: String

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 5.5, height: 5.5)
                .padding(.top, 4.5)

            (Text(leadText)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color.primary.opacity(0.88))
             + Text(detailText)
                .font(.system(size: 11, weight: .regular))
                .foregroundColor(.secondary))
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct PopoverContentView: View {
    @ObservedObject var viewModel: UsageViewModel
    let onOpenSettingsMenu: (NSView) -> Void
    let onOpenAutoRefreshMenu: (NSView) -> Void
    let onOpenProfileMenu: (NSView) -> Void
    let forcedShowingRules: Bool?

    @ViewState private var statusHovered = false

    init(
        viewModel: UsageViewModel,
        initialShowingRules: Bool = false,
        onOpenSettingsMenu: @escaping (NSView) -> Void,
        onOpenAutoRefreshMenu: @escaping (NSView) -> Void = { _ in },
        onOpenProfileMenu: @escaping (NSView) -> Void = { _ in }
    ) {
        self.viewModel = viewModel
        self.forcedShowingRules = initialShowingRules ? true : nil
        self.onOpenSettingsMenu = onOpenSettingsMenu
        self.onOpenAutoRefreshMenu = onOpenAutoRefreshMenu
        self.onOpenProfileMenu = onOpenProfileMenu
    }

    private var isShowingRules: Bool {
        forcedShowingRules ?? viewModel.showingRulesSheet
    }

    var body: some View {
        VStack(spacing: 0) {
            if isShowingRules {
                rulesHeaderSection
                insetHairline
                rulesBodySection
                insetHairline
                rulesFooterSection
            } else {
                headerSection
                insetHairline
                bodySection
                insetHairline
                footerSection
            }
        }
        .frame(width: 300)
        .background(Color.clear)
        .animation(.easeInOut(duration: 0.18), value: isShowingRules)
    }

    private var insetHairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 0.5)
            .padding(.horizontal, 16)
    }

    private var softSectionDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.06))
            .frame(height: 0.5)
    }

    private var headerSection: some View {
        HStack(spacing: 4.5) {
            GeminiSparkleShape()
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.42, green: 0.76, blue: 1.0), Color(red: 0.25, green: 0.53, blue: 0.98)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 14, height: 14)
                .opacity(viewModel.isRefreshing ? 0.65 : 1.0)

            Text("Gemini 额度")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()

            if let tier = viewModel.snapshot.planTier, !tier.isEmpty {
                Text(tier)
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(0.55)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.065))
                    )
                    .fixedSize()
            }

            if viewModel.shouldShowActiveProfileChip {
                ActiveProfileChipButton(
                    displayName: viewModel.activeProfileDisplayName,
                    status: viewModel.effectiveProfileStatus,
                    onOpenMenu: onOpenProfileMenu
                )
            }

            Spacer(minLength: 2)

            HStack(spacing: 2) {
                if viewModel.isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.68)
                        .frame(width: 24, height: 24)
                } else if viewModel.cooldownRemainingSec > 0 && viewModel.bridgeConnected {
                    CooldownRingIndicator(
                        progress: viewModel.cooldownProgress,
                        isUrgentBackoff: viewModel.hasUserBlockerError && viewModel.isInErrorBackoff,
                        tooltip: viewModel.cooldownTooltip
                    )
                } else {
                    HoverIconButton(
                        systemName: "arrow.clockwise",
                        tooltip: viewModel.refreshButtonTooltip,
                        disabled: !viewModel.bridgeConnected
                    ) {
                        viewModel.requestRefreshIfAllowed(manual: true)
                    }
                }

                SettingsAnchorButton(onOpenMenu: onOpenSettingsMenu)
                    .frame(width: 24, height: 24)
            }
            .padding(.trailing, -4)
        }
        .padding(.horizontal, 16)
        .padding(.top, 13)
        .padding(.bottom, 10)
    }

    private var rulesHeaderSection: some View {
        ZStack {
            HStack {
                HoverBackButton {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        viewModel.showingRulesSheet = false
                    }
                }
                Spacer(minLength: 8)
            }

            Text("同步规则")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.top, 11)
        .padding(.bottom, 9)
    }

    private var rulesBodySection: some View {
        VStack(alignment: .leading, spacing: 10.5) {
            VStack(alignment: .leading, spacing: 7) {
                Text("当前刷新节奏")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.86))

                RuleRhythmRow(
                    label: "开窗自动刷新",
                    badgeText: viewModel.autoRefreshRuleValueText,
                    detail: "关窗零轮询：仅在点开卡片且距上次满设定分钟时才自动刷新，后台绝不定时偷刷"
                )

                RuleRhythmRow(
                    label: "手动刷新保护",
                    badgeText: "\(viewModel.config.cooldownSec) 秒冷却",
                    detail: "防连点触发官方页面限流（触发限流时自动 3 分钟保护退避）"
                )
            }

            softSectionDivider

            VStack(alignment: .leading, spacing: 5.5) {
                Text("Chrome 多账号严格隔离")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.86))

                Text("每个 Chrome 账号配置（Profile）拥有独立的本地快照与通信通道，切换账号绝不串读其他配置的数据。")
                    .font(.system(size: 10.8, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineSpacing(1.8)
                    .fixedSize(horizontal: false, vertical: true)

                Text("目标账号窗口未打开时仅展示本地缓存，绝不自动偷弹浏览器，亦不会跳转 Safari 或其他默认浏览器。")
                    .font(.system(size: 10.8, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineSpacing(1.8)
                    .fixedSize(horizontal: false, vertical: true)
            }

            softSectionDivider

            VStack(alignment: .leading, spacing: 5.5) {
                Text("状态标识说明")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.86))

                RuleStatusLegendRow(
                    dotColor: Color.green,
                    leadText: "绿点：",
                    detailText: "当前 Chrome 账号已连通，缓存有效"
                )

                RuleStatusLegendRow(
                    dotColor: Color.secondary.opacity(0.58),
                    leadText: "灰点：",
                    detailText: "该账号 Chrome 未打开或本次未更新，保留上次记录"
                )

                RuleStatusLegendRow(
                    dotColor: Color.orange.opacity(0.88),
                    leadText: "橙点：",
                    detailText: "需你操作（如登录该账号或安装扩展）"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var rulesFooterSection: some View {
        HStack(spacing: 6) {
            HoverMenuTextButton(
                title: "调整刷新间隔…",
                tooltip: "修改开窗自动刷新间隔",
                onOpenMenu: onOpenAutoRefreshMenu
            )

            Spacer(minLength: 8)

            HoverFooterLink(title: "原页", tooltip: "在当前账号 Chrome 中打开官方用量页") {
                viewModel.openActiveProfileUsageInChrome()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var quotaRowsBlock: some View {
        ForEach(Array(viewModel.snapshot.items.enumerated()), id: \.element.id) { idx, item in
            QuotaMeterRow(
                item: item,
                metricMode: viewModel.config.metricMode,
                nowMs: viewModel.nowMs,
                isRefreshing: viewModel.isRefreshing,
                isPrimary: idx == 0,
                onToggleMetric: {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.90)) {
                        viewModel.toggleMetricMode()
                    }
                }
            )
        }
    }

    @ViewBuilder
    private var summaryRowsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(viewModel.snapshot.summaryLines.enumerated()), id: \.offset) { idx, line in
                Text(line)
                    .font(.system(size: idx == 0 ? 13 : 11.5, weight: idx == 0 ? .medium : .regular))
                    .foregroundStyle(idx == 0 ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var bodySection: some View {
        let profileName = viewModel.activeProfileDisplayName

        switch viewModel.effectiveProfileStatus {
        case .extensionMissing:
            VStack(alignment: .leading, spacing: 9) {
                Text("为「\(profileName)」连接静默桥")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                VStack(alignment: .leading, spacing: 4) {
                    Text("1. 打开扩展页（地址栏 ⌘L 粘贴回车）并拖入扩展目录")
                        .font(.system(size: 10.8))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("2. 装好扩展并登录 Gemini 后，点下方一键关联")
                        .font(.system(size: 10.8))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    Button {
                        viewModel.openExtensionsOnboardingInActiveProfile()
                    } label: {
                        Text(viewModel.copiedExtensionsURL ? "已复制扩展页 ✓" : "打开扩展页")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3.5)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("自动复制 chrome://extensions 并在「\(profileName)」Chrome 窗口打开")

                    Button {
                        viewModel.openExtensionFolder()
                    } label: {
                        Text(viewModel.copiedExtensionPath ? "已复制路径 ✓" : "打开扩展目录")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3.5)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("在访达显示 chrome-bridge 文件夹，并自动复制目录路径")
                }

                Button {
                    viewModel.openActiveProfileUsageInChrome()
                } label: {
                    Text("已装好？关联并读取「\(profileName)」额度")
                        .font(.system(size: 11.2, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.86)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("在「\(profileName)」Chrome 打开官方用量页，自动完成绑定并同步")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)

        case .chromeClosed:
            if !viewModel.snapshot.items.isEmpty {
                VStack(spacing: 13) {
                    quotaRowsBlock
                    ClosedChromeLaunchBar(profileName: profileName) {
                        viewModel.openActiveProfileUsageInChrome()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            } else if !viewModel.snapshot.summaryLines.isEmpty {
                VStack(alignment: .leading, spacing: 11) {
                    summaryRowsBlock
                    ClosedChromeLaunchBar(profileName: profileName) {
                        viewModel.openActiveProfileUsageInChrome()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    Text("「\(profileName)」Chrome 未打开")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text("暂无该账号本地额度缓存。点击下方按钮打开对应 Chrome 窗口后将自动静默同步一次。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(2)

                    Button {
                        viewModel.openActiveProfileUsageInChrome()
                    } label: {
                        Text("打开「\(profileName)」Chrome")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4.5)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }

        case .connected:
            if !viewModel.snapshot.items.isEmpty {
                VStack(spacing: 14) {
                    quotaRowsBlock

                    if let notice = viewModel.inlineNoticeText {
                        InlineNoticeCallout(text: notice)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 15)
            } else if !viewModel.snapshot.summaryLines.isEmpty {
                VStack(alignment: .leading, spacing: 11) {
                    summaryRowsBlock
                    if let notice = viewModel.inlineNoticeText {
                        InlineNoticeCallout(text: notice)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            } else {
                VStack(spacing: 12) {
                    if viewModel.isRefreshing {
                        ForEach(0..<2, id: \.self) { idx in
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.09)).frame(width: 56, height: 11)
                                    Spacer()
                                    RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.09)).frame(width: idx == 0 ? 58 : 48, height: idx == 0 ? 16 : 13)
                                }
                                Capsule().fill(Color.primary.opacity(0.10)).frame(height: idx == 0 ? 6 : 4.5).overlay(ShimmerOverlay().clipShape(Capsule()))
                                RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.07)).frame(width: 118, height: 10)
                            }
                        }
                    } else if let notice = viewModel.inlineNoticeText {
                        InlineNoticeCallout(text: notice)
                    } else if let calmHint = viewModel.emptyTransientHintText {
                        Text(calmHint)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("点击右上角刷新按钮同步一次最新额度")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 15)
            }
        }
    }

    private var footerSection: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    viewModel.showingRulesSheet = true
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.statusDotColor)
                        .frame(width: 5.5, height: 5.5)

                    Text(viewModel.footerStatusText)
                        .font(.system(size: 11))
                        .foregroundStyle(statusHovered ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(statusHovered ? Color.primary.opacity(0.06) : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .padding(.leading, -5)
            .help(viewModel.footerTooltipText)
            .onHover { statusHovered = $0 }

            Spacer(minLength: 8)

            HoverFooterLink(title: "原页", tooltip: "在当前账号 Chrome 中打开官方用量页") {
                viewModel.openActiveProfileUsageInChrome()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }
}

struct SettingsAnchorButton: View {
    let onOpenMenu: (NSView) -> Void
    @ViewState private var hovered = false
    @ViewState private var anchorView: NSView?

    var body: some View {
        Button {
            if let anchorView {
                onOpenMenu(anchorView)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovered ? .primary : .secondary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .background(AnchorViewResolver(anchorView: $anchorView))
        .help("更多选项")
        .onHover { hovered = $0 }
    }
}

struct AnchorViewResolver: NSViewRepresentable {
    @Binding var anchorView: NSView?

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            if let view { anchorView = view }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if anchorView !== nsView {
            DispatchQueue.main.async { [weak nsView] in
                if let nsView { anchorView = nsView }
            }
        }
    }
}

// MARK: - Headless Offscreen 2x Retina Preview Renderer (--render-preview <dir>)

@MainActor
enum OffscreenPreviewRenderer {
    static func renderAll(to outputDirPath: String) throws {
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: outputDirPath, isDirectory: true)
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let now = Date().timeIntervalSince1970 * 1000
        let sampleItems = [
            QuotaItem(windowKind: "current", label: "当前用量", percent: 18, valueKind: "used", resetText: "", resetAtMs: now + 5_000_000),
            QuotaItem(windowKind: "weekly", label: "每周用量", percent: 68, valueKind: "used", resetText: "", resetAtMs: now + 310_000_000),
        ]
        let multiProfiles = [
            ChromeProfileInfo(dir: "Default", displayName: "工作主号", extensionInstalled: true, isConnected: true),
            ChromeProfileInfo(dir: "Profile 1", displayName: "个人备用", extensionInstalled: true, isConnected: false),
            ChromeProfileInfo(dir: "Profile 2", displayName: "测试号", extensionInstalled: false, isConnected: false),
        ]

        let cases: [(name: String, dark: Bool, showRules: Bool, vm: UsageViewModel)] = [
            (
                "light-normal.png",
                false,
                false,
                UsageViewModel(
                    previewSnapshot: UsageSnapshot(
                        schemaVersion: 5, status: "ok", updatedAtMs: now - 15_000, lastAttemptAtMs: now - 15_000,
                        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
                        items: sampleItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
                    ),
                    previewProfiles: multiProfiles,
                    previewConnected: true,
                    previewNowMs: now
                )
            ),
            (
                "dark-chrome-closed-cached.png",
                true,
                false,
                UsageViewModel(
                    previewSnapshot: UsageSnapshot(
                        schemaVersion: 5, status: "ok", updatedAtMs: now - 300_000, lastAttemptAtMs: now - 300_000,
                        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "PRO",
                        items: sampleItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
                    ),
                    previewConfig: SharedConfig(activeProfileDir: "Profile 1"),
                    previewProfiles: multiProfiles,
                    previewConnected: false,
                    previewNowMs: now
                )
            ),
            (
                "dark-extension-missing.png",
                true,
                false,
                UsageViewModel(
                    previewSnapshot: .empty,
                    previewConfig: SharedConfig(activeProfileDir: "Profile 2"),
                    previewProfiles: multiProfiles,
                    previewConnected: false,
                    previewNowMs: now
                )
            ),
            (
                "dark-rules-view.png",
                true,
                true,
                UsageViewModel(
                    previewSnapshot: UsageSnapshot(
                        schemaVersion: 5, status: "ok", updatedAtMs: now - 120_000, lastAttemptAtMs: now - 120_000,
                        cooldownUntilMs: 0, backoffUntilMs: 0, accountPath: "/usage", planTier: "ULTRA",
                        items: sampleItems, summaryLines: [], errorCode: nil, errorText: nil, source: "silent_tab"
                    ),
                    previewProfiles: multiProfiles,
                    previewConnected: true,
                    previewNowMs: now
                )
            ),
        ]

        for item in cases {
            let framed = ZStack {
                (item.dark ? Color(red: 0.11, green: 0.115, blue: 0.13) : Color(red: 0.94, green: 0.945, blue: 0.96))
                PopoverContentView(
                    viewModel: item.vm,
                    initialShowingRules: item.showRules,
                    onOpenSettingsMenu: { _ in }
                )
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(item.dark ? Color(red: 0.165, green: 0.172, blue: 0.19) : Color(red: 0.988, green: 0.99, blue: 0.995))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(item.dark ? Color.white.opacity(0.12) : Color.black.opacity(0.09), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(item.dark ? 0.42 : 0.12), radius: 14, y: 6)
                .padding(20)
            }
            .environment(\.colorScheme, item.dark ? .dark : .light)

            let hosting = NSHostingView(rootView: framed)
            hosting.appearance = NSAppearance(named: item.dark ? .darkAqua : .aqua)
            let fitting = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: fitting)
            hosting.layoutSubtreeIfNeeded()

            let scale: CGFloat = 2.0
            let pxW = max(1, Int(ceil(fitting.width * scale)))
            let pxH = max(1, Int(ceil(fitting.height * scale)))
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                continue
            }
            rep.size = fitting
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
            }
            NSGraphicsContext.restoreGraphicsState()

            if let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: dirURL.appendingPathComponent(item.name), options: .atomic)
            }
        }
        print("RENDER_PREVIEW: OK (\(cases.count) files -> \(dirURL.path))")
    }
}
