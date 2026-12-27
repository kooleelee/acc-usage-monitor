import SwiftUI
import AppKit
import ACCUsageMonitorCore

// MARK: - Native macOS Glass Material Backdrop

struct VisualEffectBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var isActive: Bool = true

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = isActive ? .active : .inactive
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        let targetState: NSVisualEffectView.State = isActive ? .active : .inactive
        if nsView.state != targetState {
            nsView.state = targetState
        }
    }
}

// MARK: - Layout Metrics (BL-019)

/// 所有宽度都是固定值并按最长内容量过（`100%`、`23h 59m`、`6d 23h`、`59分钟前`、`Claude`+异常标记），
/// 所以全部文字单行、不换行、不溢出；视图里不需要 GeometryReader。
enum CardMetrics {
    // Standard card
    static let hPad: CGFloat = 13
    static let nameColumn: CGFloat = 86
    static let tileWidth: CGFloat = 120
    static let columnGap: CGFloat = 8
    static let tileHeight: CGFloat = 46
    static let rowGap: CGFloat = 7
    static let headerTop: CGFloat = 14
    static let headerHeight: CGFloat = 18
    static let headerToTiles: CGFloat = 9
    static let bottomPad: CGFloat = 14
    static let tileInset: CGFloat = 10
    static let tileRadius: CGFloat = 11
    static let standardRadius: CGFloat = 20
    static var standardWidth: CGFloat { hPad * 2 + nameColumn + (tileWidth + columnGap) * 2 }
    static var headerBlock: CGFloat { headerTop + headerHeight + headerToTiles }
    static var wideTileWidth: CGFloat { tileWidth * 2 + columnGap }
    static var barWidth: CGFloat { tileWidth - tileInset * 2 }

    // Mini card
    static let miniHPad: CGFloat = 12
    static let miniVPad: CGFloat = 11
    static let miniMark: CGFloat = 15
    static let miniCell: CGFloat = 40
    /// BL-024: a column showing a used-up countdown widens to fit the longest one, `⌛23h59m` (66.5pt measured with SF
    /// Rounded 13pt bold + the 10pt hourglass); every row widens with it so the columns stay aligned.
    static let miniWideCell: CGFloat = 68
    static let miniGap: CGFloat = 10
    static let miniRowHeight: CGFloat = 22
    static let miniRowGap: CGFloat = 8
    static let miniBar: CGFloat = 28
    static let miniRadius: CGFloat = 16
}

// MARK: - Tier Palette

/// 「越紧急越醒目」：正常不上色；留意只变字；偏低整格黄；告急/用完整格红；旧数据变灰。
struct TileColors {
    var fill: Color
    var border: Color
    var number: Color
    var countdown: Color
    var bar: Color
    var track: Color
    var dashed: Bool = false

    static func resolve(_ style: QuotaCellStyle, _ scheme: ColorScheme) -> TileColors {
        let dark = scheme == .dark
        let neutralFill = Color.primary.opacity(dark ? 0.055 : 0.045)
        let neutralBorder = Color.primary.opacity(dark ? 0.08 : 0.07)
        let track = Color.primary.opacity(dark ? 0.09 : 0.08)
        let amber = Color(hex: 0xF59E0B)
        let amberText = dark ? Color(hex: 0xFCD34D) : Color(hex: 0xA16207)
        let amberStrongText = dark ? Color(hex: 0xFCD34D) : Color(hex: 0x92400E)
        let red = Color(hex: 0xEF4444)
        let redText = dark ? Color(hex: 0xFCA5A5) : Color(hex: 0xB91C1C)

        switch style {
        case .stale:
            return TileColors(
                fill: Color.primary.opacity(dark ? 0.03 : 0.025), border: Color.primary.opacity(dark ? 0.26 : 0.22),
                number: Color.primary.opacity(0.34), countdown: Color.primary.opacity(0.30),
                bar: Color.primary.opacity(0.16), track: track, dashed: true
            )
        case let .tier(tier):
            switch tier {
            case .normal:
                return TileColors(
                    fill: neutralFill, border: neutralBorder, number: .primary, countdown: .secondary,
                    bar: Color.primary.opacity(dark ? 0.36 : 0.30), track: track
                )
            case .notice:
                return TileColors(
                    fill: neutralFill, border: neutralBorder, number: amberText, countdown: .secondary,
                    bar: amber, track: track
                )
            case .low:
                return TileColors(
                    fill: amber.opacity(dark ? 0.17 : 0.14), border: amber.opacity(dark ? 0.50 : 0.45),
                    number: amberStrongText, countdown: amberStrongText.opacity(0.85),
                    bar: amber, track: amber.opacity(0.18)
                )
            case .critical, .exhausted:
                return TileColors(
                    fill: red.opacity(dark ? 0.19 : 0.11), border: red.opacity(dark ? 0.55 : 0.45),
                    number: redText, countdown: redText.opacity(0.85),
                    bar: red, track: red.opacity(tier == .exhausted ? 0.35 : 0.16)
                )
            }
        }
    }
}

// MARK: - Main Widget View

struct WidgetView: View {
    let store: UsageStore
    let uiState: WidgetUIState
    let onRefreshAll: () -> Void
    let onRefreshProvider: (ProviderID) -> Void
    let onSetAllProvidersEnabled: (Bool) -> Void
    /// 共享菜单（F-11，与菜单栏下拉菜单同源）的统一动作入口。
    let onMenuAction: (AppMenuAction) -> Void
    let onCopyLoginCommand: (ProviderID, String) -> Void
    /// 点一下直接登录（BL-033）：由官方命令行打开浏览器登录页。
    let onSignIn: (ProviderID) -> Void
    /// 点一下发送极短消息触发 5 小时倒计时（BL-034）。
    let onTriggerCountdown: (ProviderID) -> Void
    let onContentSizeChanged: (CGSize) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var prefs: AppPreferences { store.preferences }
    private var isMini: Bool { prefs.cardStyle == .mini }
    private var cornerRadius: CGFloat { isMini ? CardMetrics.miniRadius : CardMetrics.standardRadius }

    private var warningTint: Color {
        colorScheme == .light ? Color(hex: 0xB45309) : Color(hex: 0xF59E0B)
    }

    var body: some View {
        Group {
            if isMini {
                miniCard
            } else {
                standardCard
            }
        }
        .background(liquidGlassBackground)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color.white.opacity(0.28), Color.white.opacity(0.07), Color.white.opacity(0.14)]
                            : [Color.white.opacity(0.88), Color.black.opacity(0.06), Color.black.opacity(0.10)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.9
                )
        )
        .onHover { hovering in
            uiState.isHovering = hovering
            if !hovering {
                uiState.hoveredTriggerProviderID = nil
            }
        }
        .contextMenu {
            contextMenuItems
        }
    }

    // MARK: - Liquid Glass Surface

    private var liquidGlassBackground: some View {
        ZStack {
            VisualEffectBackdrop(
                material: .hudWindow,
                blendingMode: .behindWindow,
                isActive: uiState.isBackdropActive
            )

            // High-contrast dark obsidian / crisp light frosted tint so text never washes out on bright wallpapers.
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(hex: 0x111622, opacity: 0.78), Color(hex: 0x0B0E17, opacity: 0.87)]
                    : [Color(hex: 0xF7F9FC, opacity: 0.78), Color(hex: 0xECF1F8, opacity: 0.86)],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Color.white.opacity(colorScheme == .dark ? 0.08 : 0.45), Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 30)
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - Standard Card

    private var standardCard: some View {
        let width = CardMetrics.standardWidth
        return VStack(spacing: 0) {
            standardHeader
                .frame(height: CardMetrics.headerHeight)
                .padding(.top, CardMetrics.headerTop)
                .padding(.bottom, CardMetrics.headerToTiles)
                .padding(.horizontal, CardMetrics.hPad)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: CardMetrics.rowGap) {
                    let active = store.enabledProviderOrder
                    if active.isEmpty {
                        standardEmptyRow
                    } else {
                        ForEach(active, id: \.self) { id in
                            standardProviderBlock(id)
                        }
                    }
                }
                .padding(.horizontal, CardMetrics.hPad)
                .padding(.bottom, CardMetrics.bottomPad)
                .frame(width: width, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    onContentSizeChanged(CGSize(width: width, height: height + CardMetrics.headerBlock))
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: width)
        .frame(maxHeight: WidgetLayoutMetrics.maxCardHeight)
    }

    /// 列标题；鼠标悬停（或正在刷新）时，右上角出现更新时间、刷新与更多按钮，不占新位置。
    private var standardHeader: some View {
        let showControls = uiState.isHovering || uiState.isRefreshIconSpinning || store.isAnyRefreshing
        let showDetails = uiState.isHovering
        return HStack(spacing: CardMetrics.columnGap) {
            Color.clear.frame(width: CardMetrics.nameColumn, height: 1)

            columnLabel("5小时")
                .frame(width: CardMetrics.tileWidth, alignment: .leading)

            HStack(spacing: 4) {
                columnLabel("每周")
                Spacer(minLength: 0)
                if showControls {
                    HStack(spacing: 1) {
                        // No service selected: nothing was ever meant to update, so no "尚未更新" (BL-026, B20-WORDING).
                        if showDetails && !store.enabledProviderOrder.isEmpty {
                            Text(store.isAnyRefreshing ? "刷新中…" : QuotaFormatter.formatRelativeUpdated(store.oldestUpdatedAt, now: store.now))
                                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .padding(.trailing, 2)
                                .help(store.headerStatusText)
                        }
                        RefreshHeaderButton(
                            isSpinning: uiState.isRefreshIconSpinning,
                            spinStartDate: uiState.refreshSpinStartedAt,
                            spinEndDate: uiState.refreshSpinEndDate,
                            isRefreshing: store.isAnyRefreshing,
                            isUnavailable: store.enabledProviderOrder.isEmpty,
                            reduceMotion: reduceMotion,
                            accessibilityLabel: "立即刷新全部额度",
                            helpText: store.enabledProviderOrder.isEmpty
                                ? "请先在菜单选择至少一个服务"
                                : (store.isAnyRefreshing ? "正在刷新…" : "立即刷新额度")
                        ) {
                            onRefreshAll()
                        }
                        .layoutPriority(1)
                        if showDetails {
                            moreMenuButton
                                .layoutPriority(1)
                        }
                    }
                    .transition(.opacity)
                }
            }
            .frame(width: CardMetrics.tileWidth)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showControls)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showDetails)
    }

    private func columnLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.leading, CardMetrics.tileInset)
    }

    private var moreMenuButton: some View {
        Menu {
            contextMenuItems
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多选项")
        .accessibilityLabel("更多选项")
    }

    private var standardEmptyRow: some View {
        HStack(spacing: 8) {
            Text(UsageStore.noServiceSelectedText)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            enableAllButton
        }
        .padding(.horizontal, CardMetrics.tileInset)
        .frame(height: CardMetrics.tileHeight)
        .background(
            RoundedRectangle(cornerRadius: CardMetrics.tileRadius, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.045))
        )
        .help("已停止全部后台请求")
    }

    private var enableAllButton: some View {
        Button {
            onSetAllProvidersEnabled(true)
        } label: {
            Text("全部开启")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 9)
                .frame(minHeight: 24)
                .background(Capsule().fill(Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.18)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("开启全部监控服务")
    }

    @ViewBuilder
    private func standardProviderBlock(_ id: ProviderID) -> some View {
        let state = store.state(for: id)
        let nonEmptyGroups = state.snapshot?.groups.filter { !$0.windows.isEmpty } ?? []
        let hasDisplayableData = !nonEmptyGroups.isEmpty
        let isStale = hasDisplayableData && state.status.error != nil

        if hasDisplayableData {
            ForEach(Array(nonEmptyGroups.enumerated()), id: \.element.id) { index, group in
                HStack(spacing: CardMetrics.columnGap) {
                    if index == 0 {
                        nameCell(id, state: state, hasDisplayableData: true)
                    } else {
                        subgroupNameCell(group)
                    }
                    tilePair(
                        providerID: index == 0 ? id : nil,
                        group: group,
                        windows: Array(group.windows.prefix(2)),
                        isStale: isStale,
                        showsLabel: false
                    )
                }
                // Extra windows (e.g. Claude Sonnet / Opus weekly) sit underneath in pairs with their short label.
                let extras = Array(group.windows.dropFirst(2))
                ForEach(Array(stride(from: 0, to: extras.count, by: 2)), id: \.self) { start in
                    HStack(spacing: CardMetrics.columnGap) {
                        Color.clear.frame(width: CardMetrics.nameColumn, height: 1)
                        tilePair(
                            providerID: nil,
                            group: group,
                            windows: Array(extras[start..<min(start + 2, extras.count)]),
                            isStale: isStale,
                            showsLabel: true
                        )
                    }
                }
            }
            if isStale, let error = state.status.error, uiState.expandedErrorProviderID == id {
                HStack(spacing: CardMetrics.columnGap) {
                    Color.clear.frame(width: CardMetrics.nameColumn, height: 1)
                    errorTile(id, error: error, isRetrying: state.isRefreshing, height: 34)
                }
            }
        } else if let error = state.status.error {
            HStack(spacing: CardMetrics.columnGap) {
                nameCell(id, state: state, hasDisplayableData: false)
                errorTile(id, error: error, isRetrying: state.isRefreshing, height: CardMetrics.tileHeight)
            }
        } else {
            HStack(spacing: CardMetrics.columnGap) {
                nameCell(id, state: state, hasDisplayableData: false)
                PlaceholderTile(width: CardMetrics.tileWidth, height: CardMetrics.tileHeight)
                PlaceholderTile(width: CardMetrics.tileWidth, height: CardMetrics.tileHeight)
            }
            .help(state.isRefreshing ? "读取中…" : "暂无数据")
            // VoiceOver: one element naming the service and its state, not just the name (UX-20-01).
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(id.displayName)
            .accessibilityValue(state.isRefreshing ? "读取中" : "暂无数据")
        }
    }

    private func providerHelp(_ id: ProviderID, state: ProviderRuntimeState) -> String {
        var parts = [id.displayName]
        if id == .antigravity { parts.append("Gemini") }
        if let badges = state.snapshot?.badges, !badges.isEmpty {
            parts.append(contentsOf: badges.map { $0.helpText ?? $0.text })
        }
        return parts.joined(separator: " · ")
    }

    /// BL-033：有旧数据但登录失效时，整个「图标 + 名称 + ⚠」都能点，直接打开浏览器登录（单点一个小 ⚠ 太难点中）。
    /// 登录失败过则退回原样：点 ⚠ 展开 / 收起，原因条里有登录与复制命令两个按钮。
    @ViewBuilder
    private func nameCell(_ id: ProviderID, state: ProviderRuntimeState, hasDisplayableData: Bool) -> some View {
        if hasDisplayableData, let error = state.status.error,
           store.signInPhases[id]?.isFailed != true, let help = signInHelp(id, error: error)
        {
            Button {
                onSignIn(id)
            } label: {
                nameCellContent(id) {
                    nameCellSymbol(store.signInPhases[id] == .waiting ? "ellipsis.circle.fill" : "exclamationmark.triangle.fill")
                }
            }
            .buttonStyle(.plain)
            .help("\(providerHelp(id, state: state))\n显示的是旧数据。\n\(help)")
            .accessibilityLabel("\(id.displayName) \(error.shortStatusTitle)，显示的是旧数据")
            .accessibilityHint("打开浏览器登录")
        } else {
            nameCellContent(id) {
                if hasDisplayableData, let error = state.status.error {
                    cachedErrorToggleButton(providerID: id, error: error)
                }
            }
            .help(providerHelp(id, state: state))
        }
    }

    private func nameCellSymbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 9.5))
            .foregroundStyle(warningTint)
            .frame(width: 12, height: 20)
            .contentShape(Rectangle())
    }

    private func nameCellContent(_ id: ProviderID, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 7) {
            ProviderMark(provider: id, size: 16)

            HStack(spacing: 3) {
                Text(id.menuBarPrefix)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .layoutPriority(1)

                trailing()
            }
            Spacer(minLength: 0)
        }
        .frame(width: CardMetrics.nameColumn, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func subgroupNameCell(_ group: QuotaGroup) -> some View {
        Text(group.shortTitle)
            .font(.system(size: 11.5, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.leading, 23)
            .frame(width: CardMetrics.nameColumn, alignment: .leading)
            .help(group.title)
    }

    @ViewBuilder
    private func tilePair(providerID: ProviderID?, group: QuotaGroup, windows: [QuotaWindow], isStale: Bool, showsLabel: Bool) -> some View {
        HStack(spacing: CardMetrics.columnGap) {
            ForEach(windows) { window in
                let isTriggerSlot = (providerID != nil) && !showsLabel && window.isFiveHourWindow
                let eligibility = (isTriggerSlot ? providerID.map { store.triggerEligibility(for: $0) } : nil) ?? .notNeeded
                let triggerPhase = isTriggerSlot ? providerID.flatMap { store.triggerPhases[$0] } : nil
                let supportsTrigger = isTriggerSlot && (providerID.map { store.supportsCountdownTrigger($0) } ?? false)
                let canClickTrigger = isTriggerSlot && (providerID.map { store.canManuallyTriggerCountdown($0) } ?? false)
                let canRetryTriggered = isTriggerSlot && (providerID.map { store.isTriggeredOverdue($0) } ?? false)
                // UA-01: gate on outer `uiState.isHovering` so a torn-down tracking area can never leave a tile highlighted.
                let isHovered = isTriggerSlot && uiState.isHovering && providerID != nil && uiState.hoveredTriggerProviderID == providerID
                let triggerLabel = isTriggerSlot
                    ? QuotaTriggerPolicy.standardTileRightLabel(
                        eligibility: eligibility,
                        phase: triggerPhase,
                        supportsTrigger: supportsTrigger,
                        isHovered: isHovered,
                        canRetryTriggered: canRetryTriggered
                    )
                    : nil
                let extraHelp = isTriggerSlot
                    ? QuotaTriggerPolicy.tileHelpSuffix(
                        eligibility: eligibility,
                        phase: triggerPhase,
                        supportsTrigger: supportsTrigger,
                        canRetryTriggered: canRetryTriggered
                    )
                    : nil
                let triggerA11yStatus = isTriggerSlot
                    ? QuotaTriggerPolicy.accessibilityTriggerStatus(
                        eligibility: eligibility,
                        phase: triggerPhase,
                        canRetryTriggered: canRetryTriggered
                    )
                    : nil
                let isTriggerError = triggerPhase?.failedError != nil && eligibility == .eligible

                let tile = QuotaTile(
                    groupTitle: group.title,
                    window: window,
                    style: window.cellStyle(isStale: isStale),
                    now: store.now,
                    showsLabel: showsLabel,
                    colorScheme: colorScheme,
                    reduceMotion: reduceMotion,
                    triggerRightLabel: triggerLabel,
                    isTriggerRightLabelError: isTriggerError,
                    isTriggerHoverHighlighted: canClickTrigger && isHovered,
                    extraHelp: extraHelp,
                    accessibilityTriggerStatus: triggerA11yStatus
                )

                if canClickTrigger, let id = providerID {
                    Button {
                        uiState.hoveredTriggerProviderID = nil
                        onTriggerCountdown(id)
                    } label: {
                        tile
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering {
                            uiState.hoveredTriggerProviderID = id
                        } else if uiState.hoveredTriggerProviderID == id {
                            uiState.hoveredTriggerProviderID = nil
                        }
                    }
                    .onDisappear {
                        if uiState.hoveredTriggerProviderID == id {
                            uiState.hoveredTriggerProviderID = nil
                        }
                    }
                    .accessibilityHint("发送极短消息以开启 5 小时倒计时")
                } else {
                    tile
                }
            }
            if windows.count == 1 {
                Color.clear.frame(width: CardMetrics.tileWidth, height: CardMetrics.tileHeight)
            }
        }
    }

    private func errorTile(_ id: ProviderID, error: ProviderError, isRetrying: Bool, height: CGFloat) -> some View {
        InlineErrorTile(
            providerName: id.displayName,
            error: error,
            signInHelp: signInHelp(id, error: error),
            signInPhase: store.signInPhases[id],
            loginCommand: copyableLoginCommand(id, error: error),
            isRetrying: isRetrying,
            copiedLoginFeedback: uiState.copiedLoginProviderID == id,
            width: CardMetrics.wideTileWidth,
            height: height,
            colorScheme: colorScheme,
            onSignIn: { onSignIn(id) },
            onRetry: { onRefreshProvider(id) },
            onCopyLoginCommand: { cmd in onCopyLoginCommand(id, cmd) }
        )
    }

    /// 能点一下直接登录时的悬停说明（发生了什么、原因、点了会怎样）；不能时为 nil，沿用原来的复制 / 重试。
    private func signInHelp(_ id: ProviderID, error: ProviderError) -> String? {
        store.canSignIn(id, for: error) ? error.signInHelp(phase: store.signInPhases[id]) : nil
    }

    /// 能直接登录的服务只在登录失败后才给「复制登录命令」作后备，其余服务照旧。
    private func copyableLoginCommand(_ id: ProviderID, error: ProviderError) -> String? {
        guard error.suggestsLoginCommand else { return nil }
        if store.canSignIn(id, for: error), store.signInPhases[id]?.isFailed != true { return nil }
        return id.loginHint
    }

    private func errorTooltip(for error: ProviderError, actionHint: String? = nil) -> String {
        var parts = [error.userMessage]
        if let detail = error.diagnosticDetail, !detail.isEmpty {
            parts.append("详情：\(detail)")
        }
        if let actionHint {
            parts.append(actionHint)
        }
        return parts.joined(separator: "\n")
    }

    @ViewBuilder
    private func cachedErrorToggleButton(providerID: ProviderID, error: ProviderError) -> some View {
        let isExpanded = (uiState.expandedErrorProviderID == providerID)
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                uiState.expandedErrorProviderID = isExpanded ? nil : providerID
            }
        } label: {
            nameCellSymbol("exclamationmark.triangle.fill")
        }
        .buttonStyle(.plain)
        .help(errorTooltip(for: error, actionHint: "显示的是旧数据。\(isExpanded ? "点击收起" : "点击展开原因与重试")"))
        .accessibilityLabel("\(providerID.displayName) 刷新失败，显示的是旧数据，点击\(isExpanded ? "收起" : "展开")详情")
    }

    // MARK: - Mini Card

    private var miniCard: some View {
        VStack(alignment: .leading, spacing: CardMetrics.miniRowGap) {
            let active = store.enabledProviderOrder
            if active.isEmpty {
                miniEmptyRow
            } else {
                let widths = miniColumnWidths
                ForEach(active, id: \.self) { id in
                    miniRow(id, widths: widths)
                }
            }
        }
        .padding(.horizontal, CardMetrics.miniHPad)
        .padding(.vertical, CardMetrics.miniVPad)
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            onContentSizeChanged(size)
        }
        // B20-MINIHELP: no card-wide tooltip here, it hid every cell's own (reset time, error, plan). Each service's
        // "updated X ago" now sits in its icon's tooltip instead.
    }

    private var miniEmptyRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            enableAllButton
        }
        .frame(height: CardMetrics.miniRowHeight + 6)
        .help("\(UsageStore.noServiceSelectedText)，已停止全部后台请求")
    }

    /// BL-024: 两列各自的宽度。某列有格子显示用完倒计时（如 `⌛2h28m`）时整列加宽，各行一起变宽保持对齐；恢复后缩回。
    private var miniColumnWidths: [CGFloat] {
        var wide = [false, false]
        for id in store.enabledProviderOrder {
            let state = store.state(for: id)
            let isStale = state.snapshot != nil && state.status.error != nil
            guard let group = state.snapshot?.groups.first(where: { !$0.windows.isEmpty }) else { continue }
            for (index, window) in group.windows.prefix(2).enumerated()
                where window.cellStyle(isStale: isStale).tier == .exhausted
            {
                wide[index] = true
            }
        }
        return wide.map { $0 ? CardMetrics.miniWideCell : CardMetrics.miniCell }
    }

    private func miniRow(_ id: ProviderID, widths: [CGFloat]) -> some View {
        let state = store.state(for: id)
        let group = state.snapshot?.groups.first(where: { !$0.windows.isEmpty })
        let isStale = group != nil && state.status.error != nil
        return HStack(spacing: CardMetrics.miniGap) {
            miniMark(id, state: state, hasDisplayableData: group != nil)

            if let group {
                let windows = Array(group.windows.prefix(2))
                ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                    let isTriggerSlot = window.isFiveHourWindow
                    let eligibility = isTriggerSlot ? store.triggerEligibility(for: id) : .notNeeded
                    let triggerPhase = isTriggerSlot ? store.triggerPhases[id] : nil
                    let supportsTrigger = isTriggerSlot && store.supportsCountdownTrigger(id)
                    let canClickTrigger = isTriggerSlot && store.canManuallyTriggerCountdown(id)
                    let canRetryTriggered = isTriggerSlot && store.isTriggeredOverdue(id)
                    let extraHelp = isTriggerSlot
                        ? QuotaTriggerPolicy.tileHelpSuffix(
                            eligibility: eligibility,
                            phase: triggerPhase,
                            supportsTrigger: supportsTrigger,
                            canRetryTriggered: canRetryTriggered
                        )
                        : nil
                    let triggerA11yStatus = isTriggerSlot
                        ? QuotaTriggerPolicy.accessibilityTriggerStatus(
                            eligibility: eligibility,
                            phase: triggerPhase,
                            canRetryTriggered: canRetryTriggered
                        )
                        : nil
                    let cell = MiniQuotaCell(
                        groupTitle: group.title,
                        window: window,
                        style: window.cellStyle(isStale: isStale),
                        now: store.now,
                        colorScheme: colorScheme,
                        width: widths[index],
                        isTriggering: triggerPhase?.isTriggering == true,
                        isTriggerError: triggerPhase?.failedError != nil && eligibility == .eligible,
                        extraHelp: extraHelp,
                        accessibilityTriggerStatus: triggerA11yStatus
                    )
                    if canClickTrigger {
                        Button {
                            onTriggerCountdown(id)
                        } label: {
                            cell.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("发送极短消息以开启 5 小时倒计时")
                    } else {
                        cell
                    }
                }
                if windows.count == 1 {
                    Color.clear.frame(width: widths[1], height: 1)
                }
            } else if let error = state.status.error {
                miniErrorCell(id, error: error, isRetrying: state.isRefreshing, width: widths[0] + CardMetrics.miniGap + widths[1])
            } else {
                // Same spacing as the row, so the layout is unchanged; grouped so VoiceOver reads the service and its
                // state instead of two dashes (the mark beside it is hidden from VoiceOver, UX-20-01).
                HStack(spacing: CardMetrics.miniGap) {
                    ForEach(0..<2, id: \.self) { index in
                        Text("–")
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.primary.opacity(0.25))
                            .frame(width: widths[index], alignment: .leading)
                    }
                }
                .help(state.isRefreshing ? "读取中…" : "暂无数据")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(id.displayName)
                .accessibilityValue(state.isRefreshing ? "读取中" : "暂无数据")
            }
        }
        .frame(height: CardMetrics.miniRowHeight)
    }

    /// 极简卡片里出错时点一下做什么：能直接登录就登录，否则未登录复制登录命令，其余重试（正在重试时不重复发起）。
    private func miniErrorAction(_ id: ProviderID, error: ProviderError, loginCommand: String?, isRetrying: Bool) {
        if store.canSignIn(id, for: error) {
            onSignIn(id)
        } else if let loginCommand {
            onCopyLoginCommand(id, loginCommand)
        } else if !isRetrying {
            onRefreshProvider(id)
        }
    }

    private func miniAccessibilityHint(_ id: ProviderID, error: ProviderError) -> String {
        if store.canSignIn(id, for: error) { return "打开浏览器登录" }
        return error.suggestsLoginCommand ? "复制登录命令" : "重试刷新"
    }

    private func miniActionHint(loginCommand: String?, isRetrying: Bool) -> String {
        if let loginCommand { return "点击复制登录命令：\(loginCommand)" }
        return isRetrying ? "正在重试…" : "点击重试"
    }

    /// 极简卡片的服务图标。B19-MINI：有旧数据但刷新失败时，图标右下角挂一个小 ⚠（不占位置、不改布局），
    /// 点图标即重试（未登录时直接登录，不支持的服务复制登录命令），悬停说明写原因；其余情况悬停说明给出套餐与这家多久前更新。
    @ViewBuilder
    private func miniMark(_ id: ProviderID, state: ProviderRuntimeState, hasDisplayableData: Bool) -> some View {
        let mark = ProviderMark(provider: id, size: CardMetrics.miniMark)
        if hasDisplayableData, let snapshot = state.snapshot, let error = state.status.error {
            let loginCommand = error.suggestsLoginCommand ? id.loginHint : nil
            let copied = uiState.copiedLoginProviderID == id
            let age = QuotaFormatter.formatRelativeUpdated(snapshot.fetchedAt, now: store.now)
            let actionHint = miniActionHint(loginCommand: loginCommand, isRetrying: state.isRefreshing)
            Button {
                miniErrorAction(id, error: error, loginCommand: loginCommand, isRetrying: state.isRefreshing)
            } label: {
                mark
                    .overlay(alignment: .bottomTrailing) {
                        MiniWarningBadge(copied: copied, waiting: store.signInPhases[id] == .waiting, tint: warningTint, colorScheme: colorScheme)
                            .opacity(state.isRefreshing ? 0.5 : 1)
                            .offset(x: 4, y: 3)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(providerHelp(id, state: state) + "\n" + (
                signInHelp(id, error: error).map { "显示的是旧数据（\(age)）\n\($0)" }
                    ?? errorTooltip(for: error, actionHint: "显示的是旧数据（\(age)），\(actionHint)")
            ))
            .accessibilityLabel("\(id.displayName) \(error.shortStatusTitle)，显示的是旧数据")
            .accessibilityHint(miniAccessibilityHint(id, error: error))
        } else {
            let status: String? = state.isRefreshing
                ? "刷新中…"
                : state.snapshot.map { QuotaFormatter.formatRelativeUpdated($0.fetchedAt, now: store.now) }
            mark.help([providerHelp(id, state: state), status].compactMap { $0 }.joined(separator: "\n"))
        }
    }

    /// 极简卡片里没有数据时的异常：按原因显示不同小图标（与标准卡片异常条同一套），
    /// 未登录点一下直接登录（不支持的服务复制登录命令），其余点一下重试；完整原因在悬停说明里。
    private func miniErrorCell(_ id: ProviderID, error: ProviderError, isRetrying: Bool, width: CGFloat) -> some View {
        let loginCommand = error.suggestsLoginCommand ? id.loginHint : nil
        let copied = uiState.copiedLoginProviderID == id
        let symbol = store.signInPhases[id] == .waiting ? "ellipsis.circle" : error.statusSymbolName
        return Button {
            miniErrorAction(id, error: error, loginCommand: loginCommand, isRetrying: isRetrying)
        } label: {
            Image(systemName: copied ? "checkmark.circle.fill" : symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(copied ? Color.green : warningTint)
                .frame(width: width, alignment: .leading)
                .opacity(isRetrying ? 0.5 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(signInHelp(id, error: error)
            ?? errorTooltip(for: error, actionHint: miniActionHint(loginCommand: loginCommand, isRetrying: isRetrying)))
        .accessibilityLabel("\(id.displayName) \(error.shortStatusTitle)")
        .accessibilityHint(miniAccessibilityHint(id, error: error))
    }

    // MARK: - Context Menu (Shared by Right-Click & "···")

    private var contextMenuItems: some View {
        menuEntryViews(AppMenuModel.entries(store: store, isWidgetVisible: prefs.isWidgetVisible))
    }

    /// 把共享菜单清单画成 SwiftUI 菜单条目（子菜单递归，故返回 AnyView）。
    private func menuEntryViews(_ entries: [AppMenuEntry]) -> AnyView {
        AnyView(
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                switch entry {
                case .separator:
                    Divider()
                case let .submenu(title, children):
                    Menu(title) {
                        menuEntryViews(children)
                    }
                case let .item(title, action, isEnabled, isChecked):
                    if let isChecked {
                        Toggle(title, isOn: Binding(
                            get: { isChecked },
                            set: { _ in onMenuAction(action) }
                        ))
                        .disabled(!isEnabled)
                    } else {
                        Button(title) { onMenuAction(action) }
                            .disabled(!isEnabled)
                    }
                }
            }
        )
    }
}

// MARK: - Tooltip & Accessibility Text

enum QuotaTileText {
    static func help(groupTitle: String, window: QuotaWindow, style: QuotaCellStyle, now: Date, extraHelp: String? = nil) -> String {
        let countdown = QuotaFormatter.formatCountdown(for: window.resetState, now: now)
        var text = "\(groupTitle) · \(window.label)：剩余 \(window.remainingPercent)%（\(countdown)）"
        if style == .stale {
            text += "\n最近一次刷新失败，这是之前的数据"
        }
        if let extraHelp, !extraHelp.isEmpty {
            text += "\n\(extraHelp)"
        }
        return text
    }

    static func accessibilityValue(window: QuotaWindow, style: QuotaCellStyle, now: Date, triggerStatus: String? = nil) -> String {
        let countdown = QuotaFormatter.formatCountdown(for: window.resetState, now: now)
        let status: String
        switch style {
        case .stale: status = "，旧数据"
        case let .tier(tier):
            switch tier {
            case .normal: status = ""
            case .notice: status = "，留意"
            case .low: status = "，偏低"
            case .critical: status = "，告急"
            case .exhausted: status = "，已用完"
            }
        }
        let triggerSuffix = triggerStatus.map { "，\($0)" } ?? ""
        return "剩余 \(window.remainingPercent)%\(status)，\(countdown)\(triggerSuffix)"
    }
}

// MARK: - Standard Quota Tile

/// 一个额度格子：大号百分比 + 右侧倒计时 + 底部细进度线。用完时改为沙漏 + 多久恢复。
private struct QuotaTile: View {
    /// 「Sonnet」「Opus」原样显示；更长的未知模型名截成 4 个字符 + …，保证两位数百分比 + `9h 59m` 与「用完 ⌛ 9h 59m」
    /// 都在缩放下限内放得下（RR-UX-01，完整名在悬停说明里）。
    static func cappedLabel(_ label: String) -> String {
        label.count <= 6 ? label : String(label.prefix(4)) + "…"
    }

    let groupTitle: String
    let window: QuotaWindow
    let style: QuotaCellStyle
    let now: Date
    let showsLabel: Bool
    let colorScheme: ColorScheme
    let reduceMotion: Bool
    var triggerRightLabel: String? = nil
    var isTriggerRightLabelError: Bool = false
    var isTriggerHoverHighlighted: Bool = false
    var extraHelp: String? = nil
    var accessibilityTriggerStatus: String? = nil

    var body: some View {
        let colors = TileColors.resolve(style, colorScheme)
        let isExhausted = style == .tier(.exhausted)
        let frac = window.clampedFraction
        let barFill = frac > 0 ? max(CardMetrics.barWidth * frac, 3) : 0
        let countdown: String? = {
            switch window.resetState {
            case .untouched, .unknown: return nil
            case .scheduled:
                return showsLabel
                    ? QuotaFormatter.formatLabeledCountdown(for: window.resetState, now: now)
                    : QuotaFormatter.formatShortCountdown(for: window.resetState, now: now)
            }
        }()
        let warningTint = colorScheme == .light ? Color(hex: 0xB45309) : Color(hex: 0xF59E0B)
        let rightLabel = countdown ?? triggerRightLabel
        let rightLabelColor: Color = {
            if countdown != nil { return colors.countdown }
            return isTriggerRightLabelError ? warningTint : colors.countdown
        }()
        let effectiveBorder: Color = isTriggerHoverHighlighted
            ? Color.accentColor.opacity(colorScheme == .dark ? 0.55 : 0.45)
            : colors.border

        // BL-032: `Sonnet` + `100%` + `6d 23h` only fits the 100pt content width with a slightly smaller
        // percentage and the mini card's spaceless countdown (`6d23h`).
        let isTight = showsLabel && window.remainingPercent == 100 && countdown != nil

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                if showsLabel {
                    // Extra windows (Claude「Sonnet」「Opus」) carry their short name; `CappedWidthLayout` caps max
                    // width at 34pt without greedily expanding, and `.layoutPriority(2)` sits outside `.padding` so
                    // `Sonnet`/`Opus`/`Haiku` never truncate while wide unknown names stay inside 100pt (SU-03, RR-UI-01).
                    CappedWidthLayout(maxWidth: 34) {
                        Text(Self.cappedLabel(window.shortLabel))
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.trailing, 3)
                    .layoutPriority(2)
                }

                if isExhausted {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Image(systemName: "hourglass")
                            .font(.system(size: showsLabel ? 10.5 : 12, weight: .bold))
                            .fixedSize()
                        Text(countdown ?? "0%")
                            .font(.system(size: showsLabel ? 13 : 15, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .minimumScaleFactor(showsLabel ? 0.75 : 1.0)
                    }
                    .foregroundStyle(colors.number)
                    .lineLimit(1)
                    .layoutPriority(2)
                    Spacer(minLength: 0)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(window.remainingPercent)")
                            .font(.system(size: showsLabel ? (isTight ? 13 : 15) : 19, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("%")
                            .font(.system(size: showsLabel ? (isTight ? 8 : 9.5) : 11, weight: .semibold, design: .rounded))
                            .opacity(0.6)
                    }
                    .foregroundStyle(colors.number)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)

                    Spacer(minLength: 4)

                    if let rightLabel {
                        Text(isTight ? rightLabel.replacingOccurrences(of: " ", with: "") : rightLabel)
                            .font(.system(size: showsLabel ? 10.5 : (countdown == nil ? 10.5 : 11), weight: .medium, design: .rounded))
                            .foregroundStyle(rightLabelColor)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(isTight ? 0.65 : 0.7)
                            .layoutPriority(1)
                    }
                }
            }
            .frame(maxHeight: .infinity)

            ZStack(alignment: .leading) {
                Capsule().fill(colors.track)
                if barFill > 0 {
                    Capsule()
                        .fill(colors.bar)
                        .frame(width: barFill)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: barFill)
                }
            }
            .frame(width: CardMetrics.barWidth, height: 3)
        }
        .padding(.horizontal, CardMetrics.tileInset)
        .padding(.top, 5)
        .padding(.bottom, 7)
        .frame(width: CardMetrics.tileWidth, height: CardMetrics.tileHeight)
        .background(
            RoundedRectangle(cornerRadius: CardMetrics.tileRadius, style: .continuous)
                .fill(colors.fill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CardMetrics.tileRadius, style: .continuous)
                .strokeBorder(effectiveBorder, style: StrokeStyle(lineWidth: 0.75, dash: colors.dashed ? [3, 2.5] : []))
        )
        .help(QuotaTileText.help(groupTitle: groupTitle, window: window, style: style, now: now, extraHelp: extraHelp))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(groupTitle) \(window.label)")
        .accessibilityValue(QuotaTileText.accessibilityValue(window: window, style: style, now: now, triggerStatus: accessibilityTriggerStatus))
    }
}

/// Caps a subview's maximum proposed width while returning its intrinsic fitted size (never greedily expanding
/// under high `layoutPriority`), forwarding baseline alignments for `HStack(alignment: .firstTextBaseline)` (RR-UI-01).
private struct CappedWidthLayout: Layout {
    let maxWidth: CGFloat

    private func childProposal(from proposal: ProposedViewSize) -> ProposedViewSize {
        let cappedWidth = proposal.width.map { min($0, maxWidth) } ?? maxWidth
        return ProposedViewSize(width: cappedWidth, height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        return child.sizeThatFits(childProposal(from: proposal))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(at: bounds.origin, anchor: .topLeading, proposal: childProposal(from: proposal))
    }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard let child = subviews.first,
              let offset = child.dimensions(in: childProposal(from: proposal))[explicit: guide]
        else { return nil }
        return bounds.minX + offset
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard let child = subviews.first,
              let offset = child.dimensions(in: childProposal(from: proposal))[explicit: guide]
        else { return nil }
        return bounds.minY + offset
    }
}

// MARK: - Mini Quota Cell

/// 极简卡片的一格：数字 + 2pt 细线。偏低/告急时数字垫一块黄/红底；用完时显示沙漏 + 多久恢复。
private struct MiniQuotaCell: View {
    let groupTitle: String
    let window: QuotaWindow
    let style: QuotaCellStyle
    let now: Date
    let colorScheme: ColorScheme
    /// 40pt, or `miniWideCell` while this column shows a used-up countdown (BL-024).
    let width: CGFloat
    var isTriggering: Bool = false
    var isTriggerError: Bool = false
    var extraHelp: String? = nil
    var accessibilityTriggerStatus: String? = nil

    var body: some View {
        let colors = TileColors.resolve(style, colorScheme)
        let tier = style.tier
        let hasChip = tier == .low || tier == .critical
        let warningTint = colorScheme == .light ? Color(hex: 0xB45309) : Color(hex: 0xF59E0B)
        let numberColor = isTriggerError ? warningTint : colors.number

        Group {
            if tier == .exhausted {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Image(systemName: "hourglass")
                        .font(.system(size: 10, weight: .bold))
                    Text(QuotaFormatter.formatCompactCountdown(for: window.resetState, now: now) ?? "0")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(colors.number)
                .lineLimit(1)
                .fixedSize()
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(window.remainingPercent)")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(numberColor)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, hasChip ? 4 : 0)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(hasChip ? colors.fill : Color.clear)
                        )
                        .padding(.leading, hasChip ? -4 : 0)

                    ZStack(alignment: .leading) {
                        Capsule().fill(colors.track)
                        let fill = window.clampedFraction > 0 ? max(CardMetrics.miniBar * window.clampedFraction, 2) : 0
                        if fill > 0 {
                            Capsule().fill(colors.bar).frame(width: fill)
                        }
                    }
                    .frame(width: CardMetrics.miniBar, height: 2)
                    .opacity(style == .stale ? 0.6 : 1)
                }
            }
        }
        .opacity(isTriggering ? 0.55 : 1)
        .frame(width: width, alignment: .leading)
        .help(QuotaTileText.help(groupTitle: groupTitle, window: window, style: style, now: now, extraHelp: extraHelp))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(groupTitle) \(window.label)")
        .accessibilityValue(QuotaTileText.accessibilityValue(window: window, style: style, now: now, triggerStatus: accessibilityTriggerStatus))
    }
}

// MARK: - Error Labels & Mini Warning Badge

/// 异常的两三字短标题与小图标：标准卡片的异常条、极简卡片的异常格与 ⚠ 角标共用一套（B19-MINI：未安装 / 网络 /
/// 超时 / 暂停不再共用一个 ⚠）。
private extension ProviderError {
    var shortStatusTitle: String {
        switch kind {
        case .authRequired:
            switch loginEndReason {
            case .timeLimit: return "已到期"
            case .endedEarly: return "已失效"
            case nil: return "未登录"
            }
        case .cliNotFound: return "未安装"
        case .timeout: return "查询超时"
        case .networkFailure: return "网络异常"
        case .outputLimitExceeded: return "响应超限"
        case .invalidResponse: return "解析异常"
        case .processFailed, .cancelled: return "读取失败"
        case .paused: return "已暂停"
        }
    }

    var statusSymbolName: String {
        switch kind {
        case .authRequired: return "person.crop.circle.badge.exclamationmark"
        case .cliNotFound: return "shippingbox"
        case .networkFailure, .timeout: return "wifi.exclamationmark"
        case .paused: return "pause.circle"
        default: return "exclamationmark.triangle.fill"
        }
    }
}

/// 极简卡片服务图标右下角的小角标（B19-MINI）：刷新失败、显示旧数据时是 ⚠，等待浏览器登录时是 …，
/// 复制登录命令后短暂变成绿色对勾。
/// 垫一个与卡片底色相近的小圆，让角标压在彩色图标上也看得清。
private struct MiniWarningBadge: View {
    let copied: Bool
    let waiting: Bool
    let tint: Color
    let colorScheme: ColorScheme

    var body: some View {
        ZStack {
            Circle()
                .fill(colorScheme == .dark ? Color(hex: 0x0B0E17) : Color(hex: 0xF4F7FB))
            Image(systemName: copied ? "checkmark" : waiting ? "ellipsis" : "exclamationmark.triangle.fill")
                .font(.system(size: copied ? 6.5 : 7, weight: .bold))
                .foregroundStyle(copied ? Color.green : tint)
        }
        .frame(width: 11, height: 11)
        .accessibilityHidden(true)
    }
}

// MARK: - Inline Error Tile

/// 没有数据时占满两列的异常条：图标 + 两三个字的原因 + 按钮（登录 / 复制登录命令 / 重试），完整原因在悬停说明里。
private struct InlineErrorTile: View {
    let providerName: String
    let error: ProviderError
    /// 非 nil 表示点「登录」就能直接登录（BL-033），内容是它的悬停说明。
    let signInHelp: String?
    let signInPhase: SignInPhase?
    let loginCommand: String?
    let isRetrying: Bool
    let copiedLoginFeedback: Bool
    let width: CGFloat
    let height: CGFloat
    let colorScheme: ColorScheme
    let onSignIn: () -> Void
    let onRetry: () -> Void
    let onCopyLoginCommand: (String) -> Void

    private var isWaitingForSignIn: Bool { signInPhase == .waiting }

    private var warningColor: Color {
        colorScheme == .light ? Color(hex: 0xB45309) : Color(hex: 0xF59E0B)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: error.statusSymbolName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(warningColor)
                .accessibilityHidden(true)

            Text(error.shortStatusTitle)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(warningColor)
                .lineLimit(1)
                .fixedSize()
                .accessibilityLabel("\(error.shortStatusTitle)：\(error.messageWithProviderName)")

            Spacer(minLength: 4)

            if let signInHelp {
                Button(action: onSignIn) {
                    Text(isWaitingForSignIn ? "登录中…" : "登录")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 9)
                        .frame(minHeight: 22)
                        .background(Capsule().fill(Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.18)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(signInHelp)
                .accessibilityLabel(isWaitingForSignIn ? "正在等待登录 \(providerName)，点击重新打开登录页" : "登录 \(providerName)")
            }

            if let loginCommand {
                iconButton(
                    symbol: copiedLoginFeedback ? "checkmark" : "doc.on.doc",
                    tint: copiedLoginFeedback ? .green : .primary,
                    help: copiedLoginFeedback ? "已复制" : "复制登录命令：\(loginCommand)",
                    accessibility: "复制 \(providerName) 登录命令"
                ) {
                    onCopyLoginCommand(loginCommand)
                }
            }

            iconButton(
                symbol: "arrow.clockwise",
                tint: Color.accentColor,
                help: isRetrying ? "正在重试…" : "重试",
                accessibility: "重试刷新 \(providerName)"
            ) {
                onRetry()
            }
            .disabled(isRetrying || isWaitingForSignIn)
            .opacity(isRetrying || isWaitingForSignIn ? 0.4 : 1)
        }
        .padding(.leading, CardMetrics.tileInset)
        .padding(.trailing, 4)
        .frame(width: width, height: height)
        .background(
            RoundedRectangle(cornerRadius: CardMetrics.tileRadius, style: .continuous)
                .fill(Color.orange.opacity(colorScheme == .dark ? 0.13 : 0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: CardMetrics.tileRadius, style: .continuous)
                .strokeBorder(warningColor.opacity(colorScheme == .dark ? 0.34 : 0.28), lineWidth: 0.75)
        )
        .help({
            if let signInHelp { return signInHelp }
            if let detail = error.diagnosticDetail, !detail.isEmpty {
                return "\(error.userMessage)\n详情：\(detail)"
            }
            return error.userMessage
        }())
    }

    private func iconButton(symbol: String, tint: Color, help: String, accessibility: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint.opacity(0.9))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(accessibility)
    }
}

/// Geometrically centered circular refresh icon so spinning around `.center` produces zero wobble.
private struct RefreshArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) * 0.37
        let startDeg: Double = 20.0
        let endDeg: Double = 320.0
        let endRad = endDeg * .pi / 180.0

        var path = Path()
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(startDeg),
            endAngle: .degrees(endDeg),
            clockwise: false
        )

        let tip = CGPoint(
            x: center.x + radius * CGFloat(cos(endRad)),
            y: center.y + radius * CGFloat(sin(endRad))
        )
        let radX = CGFloat(cos(endRad))
        let radY = CGFloat(sin(endRad))
        let tanX = -CGFloat(sin(endRad))
        let tanY = CGFloat(cos(endRad))

        let wingLength = radius * 0.58
        let halfSpread: Double = 0.72
        let backFactor = CGFloat(cos(halfSpread))
        let sideFactor = CGFloat(sin(halfSpread))

        let outerWing = CGPoint(
            x: tip.x - wingLength * (backFactor * tanX - sideFactor * radX),
            y: tip.y - wingLength * (backFactor * tanY - sideFactor * radY)
        )
        let innerWing = CGPoint(
            x: tip.x - wingLength * (backFactor * tanX + sideFactor * radX),
            y: tip.y - wingLength * (backFactor * tanY + sideFactor * radY)
        )

        path.move(to: outerWing)
        path.addLine(to: tip)
        path.addLine(to: innerWing)
        return path
    }
}

private struct RefreshArrowIcon: View {
    var body: some View {
        RefreshArrowShape()
            .stroke(
                Color.secondary,
                style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)
            )
            .frame(width: 11.5, height: 11.5)
    }
}

private struct RefreshHeaderButton: View {
    let isSpinning: Bool
    let spinStartDate: Date?
    let spinEndDate: Date?
    let isRefreshing: Bool
    let isUnavailable: Bool
    let reduceMotion: Bool
    let accessibilityLabel: String
    let helpText: String
    let action: () -> Void

    var body: some View {
        Button {
            guard !isRefreshing && !isUnavailable else { return }
            action()
        } label: {
            Group {
                if isSpinning && !reduceMotion {
                    TimelineView(.animation) { context in
                        let anchor = spinStartDate ?? context.date
                        let effectiveNow = spinEndDate.map { min(context.date, $0) } ?? context.date
                        let elapsed = max(0, effectiveNow.timeIntervalSince(anchor))
                        let degrees = (elapsed / RefreshSpinTiming.periodSeconds).truncatingRemainder(dividingBy: 1.0) * 360.0
                        RefreshArrowIcon()
                            .rotationEffect(.degrees(degrees))
                    }
                } else {
                    RefreshArrowIcon()
                }
            }
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isUnavailable ? 0.40 : 1.0)
        .accessibilityLabel(accessibilityLabel)
        // F-10: the tap is ignored while refreshing / with no service selected; tell VoiceOver why.
        .accessibilityValue(isUnavailable ? "不可用，请先选择服务" : (isRefreshing ? "正在刷新" : ""))
        .help(helpText)
    }
}

private struct PlaceholderTile: View {
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: CardMetrics.tileRadius, style: .continuous)
            .fill(Color.primary.opacity(0.05))
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
                    .frame(width: 40, height: 13)
                    .padding(.leading, CardMetrics.tileInset)
            }
            .frame(width: width, height: height)
            .accessibilityHidden(true)
    }
}

// MARK: - Color Helper

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}
