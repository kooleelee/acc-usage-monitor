import SwiftUI
import AppKit
import UsageMonitorCore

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

// MARK: - Main Widget View (C1: macOS Liquid Glass Matrix with Subtle Frosted Fill Tiles)

struct WidgetView: View {
    let store: UsageStore
    let uiState: WidgetUIState
    let onRefreshAll: () -> Void
    let onRefreshProvider: (ProviderID) -> Void
    let onSetAllProvidersEnabled: (Bool) -> Void
    /// 共享菜单（F-11，与菜单栏下拉菜单同源）的统一动作入口。
    let onMenuAction: (AppMenuAction) -> Void
    let onCopyLoginCommand: (ProviderID, String) -> Void
    let onContentSizeChanged: (CGSize) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var prefs: AppPreferences { store.preferences }
    private let widgetWidth: CGFloat = WidgetLayoutMetrics.standardWidth
    private let serviceColWidth: CGFloat = 122
    private let tileSpacing: CGFloat = 8
    private let tileHeight: CGFloat = 38
    private let headerHeight: CGFloat = 36
    private let footerHeight: CGFloat = 30

    private var warningTint: Color {
        colorScheme == .light ? Color(hex: 0xB45309) : Color(hex: 0xF59E0B)
    }

    private var hairlineColor: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08)
    }

    var body: some View {
        let currentWidth = widgetWidth
        let chromeOverhead: CGFloat = headerHeight + footerHeight + 2 // 2x 1pt hairlines

        return VStack(spacing: 0) {
            headerBar
                .frame(height: headerHeight)
                .padding(.horizontal, 14)

            Rectangle()
                .fill(hairlineColor)
                .frame(height: 1)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 9) {
                    let activeProviders = store.enabledProviderOrder
                    if activeProviders.isEmpty {
                        emptyProvidersRow
                    } else {
                        ForEach(Array(activeProviders.enumerated()), id: \.element) { idx, providerID in
                            providerRowBlock(providerID, index: idx)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(width: currentWidth, alignment: .leading)
                .onGeometryChange(for: CGSize.self) { proxy in
                    CGSize(width: currentWidth, height: proxy.size.height + chromeOverhead)
                } action: { newSize in
                    onContentSizeChanged(newSize)
                }
            }
            .scrollBounceBehavior(.basedOnSize)

            Rectangle()
                .fill(hairlineColor)
                .frame(height: 1)

            footerBar
                .frame(height: footerHeight)
                .padding(.horizontal, 14)
        }
        .frame(width: currentWidth)
        .frame(maxHeight: WidgetLayoutMetrics.maxCardHeight)
        .background(liquidGlassBackground)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [
                                Color.white.opacity(0.28),
                                Color.white.opacity(0.07),
                                Color.white.opacity(0.14)
                            ]
                            : [
                                Color.white.opacity(0.88),
                                Color.black.opacity(0.06),
                                Color.black.opacity(0.10)
                            ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.9
                )
        )
        .onHover { hovering in
            uiState.isHovering = hovering
        }
        .contextMenu {
            contextMenuItems
        }
    }

    // MARK: - Latest macOS Liquid Glass Surface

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
                    ? [
                        Color(hex: 0x111622, opacity: 0.78),
                        Color(hex: 0x0B0E17, opacity: 0.87)
                    ]
                    : [
                        Color(hex: 0xF7F9FC, opacity: 0.78),
                        Color(hex: 0xECF1F8, opacity: 0.86)
                    ],
                startPoint: .top,
                endPoint: .bottom
            )

            // Subtle top specular Liquid Glass refraction sheen.
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [
                        Color.white.opacity(colorScheme == .dark ? 0.08 : 0.45),
                        Color.clear
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 30)
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - Shared Column Header Bar

    private var headerBar: some View {
        HStack(spacing: tileSpacing) {
            Text("剩余额度")
                .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(width: serviceColWidth, alignment: .leading)

            HStack(spacing: tileSpacing) {
                Text("5小时")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 2)

                HStack(spacing: 2) {
                    Text("每周")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 2)

                    Spacer(minLength: 2)

                    HStack(spacing: 2) {
                        HeaderIconButton(
                            systemName: prefs.pinMode == .floating ? "pin.fill" : "pin",
                            isActive: prefs.pinMode == .floating,
                            reduceMotion: reduceMotion,
                            accessibilityLabel: prefs.pinMode == .floating ? "切换为贴在桌面" : "切换为始终置顶",
                            helpText: prefs.pinMode == .floating ? "始终置顶中（点击改为贴在桌面）" : "贴在桌面中（点击改为始终置顶）"
                        ) {
                            prefs.pinMode = (prefs.pinMode == .desktop) ? .floating : .desktop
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
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Empty State (0 Providers Selected)

    private var emptyProvidersRow: some View {
        let radius: CGFloat = 10
        return HStack(spacing: 8) {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text("未选择任何监控服务，已停止后台请求")
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 4)

            Button {
                onSetAllProvidersEnabled(true)
            } label: {
                Text("开启全部")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(minHeight: 24)
                    .background(
                        Capsule()
                            .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.18))
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("开启全部监控服务")
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: tileHeight, maxHeight: tileHeight)
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(hairlineColor, lineWidth: 0.75)
        )
    }

    // MARK: - Provider Row Blocks

    @ViewBuilder
    private func providerRowBlock(_ providerID: ProviderID, index: Int) -> some View {
        let state = store.state(for: providerID)

        if let snapshot = state.snapshot, snapshot.groups.count > 1 {
            multiGroupProviderSection(providerID: providerID, snapshot: snapshot, state: state, showTopDivider: index > 0)
        } else {
            singleGroupProviderRow(providerID: providerID, state: state)
        }
    }

    @ViewBuilder
    private func singleGroupProviderRow(providerID: ProviderID, state: ProviderRuntimeState) -> some View {
        let primaryColor = Color(hex: providerID.accentHex)
        let secondaryColor = Color(hex: providerID.secondaryAccentHex)
        let badgeSubtitle = state.snapshot?.badges.map(\.text).joined(separator: " · ") ?? ""
        let badgeHelp = state.snapshot?.badges.compactMap { $0.helpText ?? $0.text }.joined(separator: " · ") ?? ""
        let subtitleText: String = {
            if providerID == .antigravity, state.snapshot != nil {
                return badgeSubtitle.isEmpty ? "Gemini" : "Gemini · \(badgeSubtitle)"
            }
            return badgeSubtitle
        }()
        let subtitleHelp: String = {
            if providerID == .antigravity, state.snapshot != nil {
                return badgeHelp.isEmpty ? "Antigravity · Gemini" : "Gemini · \(badgeHelp)"
            }
            return badgeHelp.isEmpty ? badgeSubtitle : badgeHelp
        }()

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: tileSpacing) {
                // Left service identity column
                HStack(spacing: 8) {
                    ProviderIconBadge(
                        color: primaryColor,
                        icon: providerID.symbolName,
                        size: 24,
                        colorScheme: colorScheme
                    )

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 3) {
                            Text(providerID.displayName)
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .layoutPriority(1)

                            if state.snapshot != nil, let err = state.status.error {
                                cachedErrorToggleButton(providerID: providerID, error: err)
                            }
                        }

                        if !subtitleText.isEmpty {
                            Text(subtitleText)
                                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .help(subtitleHelp)
                        } else if state.isRefreshing && state.snapshot == nil {
                            Text("读取中…")
                                .font(.system(size: 10, weight: .regular))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: serviceColWidth, alignment: .leading)

                // Right quota tiles or single-row inline error bar
                if let group = state.snapshot?.groups.first, !group.windows.isEmpty {
                    tilePairRow(
                        groupTitle: group.title,
                        windows: Array(group.windows.prefix(2)),
                        healthyColor: primaryColor,
                        secondaryColor: secondaryColor,
                        showMiniLabel: false
                    )
                } else if let err = state.status.error {
                    InlineErrorTile(
                        providerName: providerID.displayName,
                        error: err,
                        loginCommand: err.suggestsLoginCommand ? providerID.loginHint : nil,
                        isRetrying: state.isRefreshing,
                        copiedLoginFeedback: uiState.copiedLoginProviderID == providerID,
                        height: tileHeight,
                        isCondensed: false,
                        colorScheme: colorScheme,
                        onRetry: { onRefreshProvider(providerID) },
                        onCopyLoginCommand: { cmd in onCopyLoginCommand(providerID, cmd) }
                    )
                } else {
                    PlaceholderTilePair(height: tileHeight, spacing: tileSpacing)
                }
            }

            // Extra windows (e.g. Claude Code Sonnet / Opus weekly buckets) rendered cleanly in aligned row below.
            if let group = state.snapshot?.groups.first, group.windows.count > 2 {
                let extraWindows = Array(group.windows.dropFirst(2).prefix(2))
                HStack(spacing: tileSpacing) {
                    Text("专项")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary.opacity(0.8))
                        .padding(.trailing, 4)
                        .frame(width: serviceColWidth, alignment: .trailing)

                    tilePairRow(
                        groupTitle: group.title,
                        windows: extraWindows,
                        healthyColor: primaryColor,
                        secondaryColor: secondaryColor,
                        showMiniLabel: true
                    )
                }
            }

            // Expandable inline error strip when cached snapshot is visible but latest refresh failed.
            if state.snapshot != nil,
               let err = state.status.error,
               uiState.expandedErrorProviderID == providerID
            {
                HStack(spacing: tileSpacing) {
                    Spacer()
                        .frame(width: serviceColWidth)
                    InlineErrorTile(
                        providerName: providerID.displayName,
                        error: err,
                        loginCommand: err.suggestsLoginCommand ? providerID.loginHint : nil,
                        isRetrying: state.isRefreshing,
                        copiedLoginFeedback: uiState.copiedLoginProviderID == providerID,
                        height: 32,
                        isCondensed: true,
                        colorScheme: colorScheme,
                        onRetry: { onRefreshProvider(providerID) },
                        onCopyLoginCommand: { cmd in onCopyLoginCommand(providerID, cmd) }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func multiGroupProviderSection(
        providerID: ProviderID,
        snapshot: ProviderSnapshot,
        state: ProviderRuntimeState,
        showTopDivider: Bool
    ) -> some View {
        let primaryColor = Color(hex: providerID.accentHex)
        let badgeSubtitle = snapshot.badges.map(\.text).joined(separator: " · ")
        let badgeHelp = snapshot.badges.compactMap { $0.helpText ?? $0.text }.joined(separator: " · ")
        let iconSize: CGFloat = 22

        VStack(alignment: .leading, spacing: 7) {
            if showTopDivider {
                Rectangle()
                    .fill(hairlineColor)
                    .frame(height: 1)
                    .padding(.vertical, 1)
            }

            // Parent provider header row clearly owning ALL child model rows underneath.
            HStack(spacing: 7) {
                ProviderIconBadge(
                    color: primaryColor,
                    icon: providerID.symbolName,
                    size: iconSize,
                    colorScheme: colorScheme
                )

                Text(providerID.displayName)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if !badgeSubtitle.isEmpty {
                    Text(badgeSubtitle)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(badgeHelp.isEmpty ? badgeSubtitle : badgeHelp)
                }

                if let err = state.status.error {
                    cachedErrorToggleButton(providerID: providerID, error: err)
                }

                Rectangle()
                    .fill(hairlineColor)
                    .frame(height: 0.75)
            }

            // Child model rows with crisp left tree connector anchored under parent icon.
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(snapshot.groups.enumerated()), id: \.element.id) { gIdx, group in
                    let isLast = (gIdx == snapshot.groups.count - 1)
                    let childAccent = childGroupColors(for: providerID, index: gIdx)

                    HStack(alignment: .center, spacing: tileSpacing) {
                        HStack(spacing: 5) {
                            TreeBranchIndicator(
                                stemX: iconSize / 2,
                                isLast: isLast,
                                lineColor: Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.15)
                            )
                            .frame(width: iconSize, height: tileHeight)

                            Circle()
                                .fill(childAccent.primary)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)

                            Text(group.shortTitle)
                                .font(.system(size: 12.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.primary.opacity(0.92))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(width: serviceColWidth, alignment: .leading)

                        tilePairRow(
                            groupTitle: group.title,
                            windows: Array(group.windows.prefix(2)),
                            healthyColor: childAccent.primary,
                            secondaryColor: childAccent.secondary,
                            showMiniLabel: false
                        )
                    }
                }
            }

            if let err = state.status.error, uiState.expandedErrorProviderID == providerID {
                HStack(spacing: tileSpacing) {
                    Spacer()
                        .frame(width: serviceColWidth)
                    InlineErrorTile(
                        providerName: providerID.displayName,
                        error: err,
                        loginCommand: err.suggestsLoginCommand ? providerID.loginHint : nil,
                        isRetrying: state.isRefreshing,
                        copiedLoginFeedback: uiState.copiedLoginProviderID == providerID,
                        height: 32,
                        isCondensed: true,
                        colorScheme: colorScheme,
                        onRetry: { onRefreshProvider(providerID) },
                        onCopyLoginCommand: { cmd in onCopyLoginCommand(providerID, cmd) }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func tilePairRow(
        groupTitle: String,
        windows: [QuotaWindow],
        healthyColor: Color,
        secondaryColor: Color,
        showMiniLabel: Bool
    ) -> some View {
        HStack(spacing: tileSpacing) {
            ForEach(windows) { win in
                LiquidQuotaTile(
                    groupTitle: groupTitle,
                    window: win,
                    healthyPrimary: healthyColor,
                    healthySecondary: secondaryColor,
                    now: store.now,
                    height: tileHeight,
                    showMiniLabel: showMiniLabel,
                    colorScheme: colorScheme,
                    reduceMotion: reduceMotion
                )
            }
            if windows.count == 1 {
                Color.clear
                    .frame(maxWidth: .infinity, minHeight: tileHeight, maxHeight: tileHeight)
            }
        }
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
            // F-04: 14pt wide (was 20) so "Claude Code" keeps >= 67.95pt (0.85 scale) instead of truncating.
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(warningTint)
                .frame(minWidth: 14, minHeight: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(errorTooltip(for: error, actionHint: "点击\(isExpanded ? "收起" : "查看")异常详情与重试操作"))
        .accessibilityLabel("\(providerID.displayName) 上次刷新失败，点击\(isExpanded ? "收起" : "展开")详情")
    }

    private func childGroupColors(for providerID: ProviderID, index: Int) -> (primary: Color, secondary: Color) {
        return (Color(hex: providerID.accentHex), Color(hex: providerID.secondaryAccentHex))
    }

    // MARK: - Minimal Footer Bar

    private var footerBar: some View {
        let enabled = store.enabledProviderOrder
        let hasEnabled = !enabled.isEmpty
        let failed = store.failedProviderIDs
        let expandableFailed = failed.filter { store.state(for: $0).snapshot != nil }

        let dotColor: Color = {
            if !hasEnabled { return Color.secondary.opacity(0.6) }
            if store.isAnyRefreshing { return Color(hex: 0x38BDF8) }
            if !failed.isEmpty { return warningTint }
            return Color(hex: 0x22C55E)
        }()

        // BL-016: same relative-time wording as the menu header ("3分钟前", "Codex 异常 · 3分钟前").
        let statusLine = store.headerStatusText

        let footerErrorHelp: String = failed.compactMap { id -> String? in
            guard let err = store.state(for: id).status.error else { return nil }
            let detail = err.diagnosticDetail.map { "（\($0)）" } ?? ""
            return "\(err.messageWithProviderName)\(detail)"
        }.joined(separator: "\n")

        let isAnyErrorExpanded = uiState.expandedErrorProviderID.map { expandableFailed.contains($0) } ?? false

        return HStack(spacing: 6) {
            if !store.isAnyRefreshing, !expandableFailed.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                        if let current = uiState.expandedErrorProviderID,
                           let idx = expandableFailed.firstIndex(of: current)
                        {
                            let nextIdx = idx + 1
                            uiState.expandedErrorProviderID = nextIdx < expandableFailed.count ? expandableFailed[nextIdx] : nil
                        } else {
                            uiState.expandedErrorProviderID = expandableFailed.first
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)

                        Text(statusLine)
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .foregroundStyle(warningTint)
                            .monospacedDigit()
                            .lineLimit(1)

                        Image(systemName: isAnyErrorExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(warningTint.opacity(0.85))
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(footerErrorHelp)\n点击\(isAnyErrorExpanded ? (expandableFailed.count > 1 ? "切换或收起" : "收起") : "展开")异常详情与重试按钮")
                .accessibilityLabel("\(statusLine)，点击\(isAnyErrorExpanded ? (expandableFailed.count > 1 ? "切换或收起" : "收起") : "展开")异常详情")
            } else {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                Text(statusLine)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(!failed.isEmpty && !store.isAnyRefreshing ? warningTint : .secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(footerErrorHelp)
            }

            Spacer(minLength: 4)

            Menu {
                contextMenuItems
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("更多选项与偏好设置")
            .accessibilityLabel("更多选项与偏好设置")
        }
    }

    // MARK: - Context Menu (Shared by Right-Click & Footer "···" Menu)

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

// MARK: - C1 Signature Subcomponents

/// Subtle frosted liquid-fill quota cell with a crisp 2.5pt bottom accent progress line
/// and minimalist English countdown (`4h 34m`, `3d 6h`, `Full`).
private struct LiquidQuotaTile: View {
    let groupTitle: String
    let window: QuotaWindow
    let healthyPrimary: Color
    let healthySecondary: Color
    let now: Date
    let height: CGFloat
    let showMiniLabel: Bool
    let colorScheme: ColorScheme
    let reduceMotion: Bool

    private let cornerRadius: CGFloat = 10

    private var palette: (fill: Color, bar: [Color], border: Color, numeral: Color) {
        let frac = window.clampedFraction
        if frac < 0.20 {
            let red = Color(hex: 0xEF4444)
            let numeral = colorScheme == .light ? Color(hex: 0xB91C1C) : Color(hex: 0xFCA5A5)
            return (red, [red, Color(hex: 0xF87171)], red, numeral)
        }
        if frac < 0.45 {
            let amber = Color(hex: 0xF59E0B)
            let numeral = colorScheme == .light ? Color(hex: 0x92400E) : Color.primary
            return (amber, [amber, Color(hex: 0xFBBF24)], amber, numeral)
        }
        return (healthyPrimary, [healthyPrimary, healthySecondary], healthyPrimary, Color.primary)
    }

    var body: some View {
        let p = palette
        let frac = window.clampedFraction
        let shortCountdown = QuotaFormatter.formatShortCountdown(for: window.resetState, now: now)
        let fullCountdown = QuotaFormatter.formatCountdown(for: window.resetState, now: now)

        ZStack {
            // 1. Zero-GeometryReader GPU-accelerated frosted track + subtle 20% tint fill + 2.5pt bottom bar.
            // Guard `frac > 0` so `scaleEffect` never passes 0.0 (avoids singular CGAffineTransform matrix).
            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.045))

            if frac > 0 {
                let visualScale = max(frac, 0.03)
                LinearGradient(
                    colors: [
                        p.fill.opacity(colorScheme == .dark ? 0.24 : 0.16),
                        p.fill.opacity(colorScheme == .dark ? 0.14 : 0.09)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .scaleEffect(x: visualScale, y: 1.0, anchor: .leading)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: visualScale)

                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    LinearGradient(
                        colors: p.bar,
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(height: 2.5)
                    .scaleEffect(x: visualScale, y: 1.0, anchor: .leading)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: visualScale)
                }
            }

            // 2. Crisp large tabular numeral (priority 2, never truncated) + optional mini label + minimalist countdown (RUX-01).
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                if showMiniLabel {
                    // C-05: lowest priority, so a long custom model name is cut ("…", full name in the tooltip)
                    // before the countdown ever is.
                    Text(window.shortLabel)
                        .font(.system(size: 8, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.75)
                        .padding(.trailing, 2)
                }

                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text("\(window.remainingPercent)")
                        .font(.system(size: showMiniLabel ? 13 : 17, weight: .bold, design: .rounded))
                        .foregroundStyle(p.numeral)
                        .monospacedDigit()
                    Text("%")
                        .font(.system(size: showMiniLabel ? 9.5 : 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(p.numeral.opacity(0.85))
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)

                Spacer(minLength: showMiniLabel ? 2 : 3)

                Text(shortCountdown)
                    .font(.system(size: showMiniLabel ? 9.5 : 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    // I-01: 0.65 in mini tiles so "100% + 23h 59m" (possible since the 0.999 Full threshold) never truncates.
                    .minimumScaleFactor(showMiniLabel ? 0.65 : 0.80)
                    .layoutPriority(1)
            }
            .padding(.horizontal, showMiniLabel ? 7 : 9)
            .padding(.bottom, 1.5)
        }
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    p.border.opacity(colorScheme == .dark ? 0.28 : 0.22),
                    lineWidth: 0.75
                )
        )
        .help("\(groupTitle) · \(window.label)：剩余 \(window.remainingPercent)%（\(fullCountdown)）")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(groupTitle) \(window.label)")
        .accessibilityValue("剩余 \(window.remainingPercent)%，\(fullCountdown)")
    }
}

/// Compact single-row error / unauthenticated strip matching `LiquidQuotaTile` height so errors never bloat the card.
private struct InlineErrorTile: View {
    let providerName: String
    let error: ProviderError
    let loginCommand: String?
    let isRetrying: Bool
    let copiedLoginFeedback: Bool
    let height: CGFloat
    let isCondensed: Bool
    let colorScheme: ColorScheme
    let onRetry: () -> Void
    let onCopyLoginCommand: (String) -> Void

    private var warningColor: Color {
        colorScheme == .light ? Color(hex: 0xB45309) : Color(hex: 0xF59E0B)
    }

    private var shortStatusTitle: String {
        switch error.kind {
        case .authRequired: return "未登录"
        case .cliNotFound: return "未安装 CLI"
        case .timeout: return "查询超时"
        case .networkFailure: return "网络异常"
        case .outputLimitExceeded: return "响应超限"
        case .invalidResponse: return "解析异常"
        case .processFailed, .cancelled: return "读取失败"
        case .paused: return "已暂停查询"
        }
    }

    var body: some View {
        let radius: CGFloat = isCondensed ? 8 : 10
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: isCondensed ? 9.5 : 10.5))
                .foregroundStyle(warningColor)
                .accessibilityHidden(true)

            Text(shortStatusTitle)
                .font(.system(size: isCondensed ? 10.5 : 11.5, weight: .semibold, design: .rounded))
                .foregroundStyle(warningColor)
                .lineLimit(1)
                .accessibilityLabel("\(shortStatusTitle)：\(error.messageWithProviderName)")

            Spacer(minLength: 2)

            if let loginCommand {
                Button {
                    onCopyLoginCommand(loginCommand)
                } label: {
                    Text(copiedLoginFeedback ? "已复制" : "复制命令")
                        .font(.system(size: isCondensed ? 9.5 : 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.92))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .frame(minHeight: 24)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制 \(providerName) 登录命令")
            }

            Button(action: onRetry) {
                Text(isRetrying ? "…" : "重试")
                    .font(.system(size: isCondensed ? 9.5 : 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isRetrying)
            .accessibilityLabel("重试刷新 \(providerName)")
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color.orange.opacity(colorScheme == .dark ? 0.13 : 0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(warningColor.opacity(colorScheme == .dark ? 0.34 : 0.28), lineWidth: 0.75)
        )
        .help({
            if let detail = error.diagnosticDetail, !detail.isEmpty {
                return "\(error.userMessage)\n详情：\(detail)"
            }
            return error.userMessage
        }())
    }
}

/// Single-pass SwiftUI Shape (zero GeometryReader overhead) linking multi-group child rows to parent icon.
private struct TreeBranchShape: Shape {
    let stemX: CGFloat
    let isLast: Bool

    func path(in rect: CGRect) -> Path {
        let midY = rect.height * 0.5
        let endX = rect.width
        let curveR: CGFloat = 5
        var path = Path()
        path.move(to: CGPoint(x: stemX, y: -7))
        if isLast {
            path.addLine(to: CGPoint(x: stemX, y: max(0, midY - curveR)))
            path.addQuadCurve(
                to: CGPoint(x: min(endX, stemX + curveR), y: midY),
                control: CGPoint(x: stemX, y: midY)
            )
            path.addLine(to: CGPoint(x: endX, y: midY))
        } else {
            path.addLine(to: CGPoint(x: stemX, y: rect.height + 7))
            path.move(to: CGPoint(x: stemX, y: midY))
            path.addLine(to: CGPoint(x: endX, y: midY))
        }
        return path
    }
}

private struct TreeBranchIndicator: View {
    let stemX: CGFloat
    let isLast: Bool
    let lineColor: Color

    var body: some View {
        TreeBranchShape(stemX: stemX, isLast: isLast)
            .stroke(lineColor, style: StrokeStyle(lineWidth: 1.0, lineCap: .round, lineJoin: .round))
            .accessibilityHidden(true)
    }
}

private struct ProviderIconBadge: View {
    let color: Color
    let icon: String
    let size: CGFloat
    let colorScheme: ColorScheme

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(color.opacity(colorScheme == .dark ? 0.22 : 0.16))
                .frame(width: size, height: size)
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                        .strokeBorder(color.opacity(colorScheme == .dark ? 0.32 : 0.22), lineWidth: 0.6)
                )
            Image(systemName: icon)
                .font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(color)
        }
        .accessibilityHidden(true)
    }
}

private struct HeaderIconButton: View {
    let systemName: String
    let isActive: Bool
    let reduceMotion: Bool
    let accessibilityLabel: String
    let helpText: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .frame(width: 22, height: 22)
                .background(
                    Circle()
                        .fill(isActive ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .help(helpText)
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
                style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round)
            )
            .frame(width: 12, height: 12)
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
            .frame(width: 22, height: 22)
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

private struct PlaceholderTilePair: View {
    let height: CGFloat
    let spacing: CGFloat

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(0..<2, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                    .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
            }
        }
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
