import AppKit
import SwiftUI
import Observation
import ACCUsageMonitorCore

/// Single source for the refresh-icon rotation period: `main.swift` aligns the spin end to whole turns
/// and `WidgetView` renders the rotation; both must use the same value (F-11 partial).
enum RefreshSpinTiming {
    static let periodSeconds: TimeInterval = 0.85
}

@MainActor
@Observable
final class WidgetUIState {
    var isHovering: Bool = false
    var isBackdropActive: Bool = true
    var copiedLoginProviderID: ProviderID? = nil
    var expandedErrorProviderID: ProviderID? = nil
    var isRefreshIconSpinning: Bool = false
    var refreshSpinStartedAt: Date? = nil
    var refreshSpinEndDate: Date? = nil
    /// BL-034: which provider's untouched 5-hour tile is currently hovered for manual countdown trigger.
    var hoveredTriggerProviderID: ProviderID? = nil
}

@MainActor
final class DesktopWidgetWindow: NSPanel, NSWindowDelegate {
    private let preferences: AppPreferences
    private let uiState: WidgetUIState
    private var isProgrammaticFrameChange = false
    private var temporaryRevealTask: Task<Void, Never>?
    private var dragPersistWorkItem: DispatchWorkItem?
    /// Runs before any click reaches the widget, so menus opened from it (right-click, "···") show fresh state.
    var onPointerDown: (() -> Void)?
    private var pendingDragDownEvent: NSEvent?
    private var pendingDragStartInWindow: NSPoint?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?

    init<Content: View>(
        rootView: Content,
        preferences: AppPreferences,
        uiState: WidgetUIState
    ) {
        self.preferences = preferences
        self.uiState = uiState

        let initialRect = NSRect(x: 0, y: 0, width: CardMetrics.standardWidth, height: 320)
        super.init(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        title = "ACC 用量监测"
        hasShadow = true
        isMovable = true
        // Let `sendEvent(_:)` be the single owner of dragging so it never conflicts with background drag loops (R4-01).
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        // Omit `acceptsMouseMovedEvents = true`: NSTrackingArea natively drives SwiftUI `.onHover` and tooltips
        // without streaming 60-120Hz raw `.mouseMoved` events through `sendEvent(_:)`.
        allowsToolTipsWhenApplicationIsInactive = true
        animationBehavior = .none

        let hosting = NSHostingView(rootView: rootView)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        contentView = hosting

        applyPinMode(preferences.pinMode)
        self.appearance = nil

        // Compute initial fittingSize BEFORE clearing `sizingOptions` (clearing beforehand yields 0x0, R3-12).
        hosting.layoutSubtreeIfNeeded()
        let initialFitting = hosting.fittingSize
        if initialFitting.width > 60 && initialFitting.height > 30 {
            let clampedH = min(initialFitting.height, WidgetLayoutMetrics.maxCardHeight)
            setFrame(NSRect(origin: frame.origin, size: CGSize(width: initialFitting.width, height: clampedH)), display: false)
        }
        restoreOrPlaceDefaultOrigin()

        // Make `updateContentSize(_:)` the single owner of subsequent resizes so right-edge docking stays exact (R3-12).
        hosting.sizingOptions = []

        delegate = self

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reclampToVisibleScreens()
            }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // MARK: - Explicit Window Dragging (R3-00, R4-01)

    /// Explicitly initiates native WindowServer `performDrag(with:)` once primary single-click drag exceeds 5pt.
    /// Uses `contentView.superview` coordinates for `hitTest(_:)` (since `NSHostingView.isFlipped == true`),
    /// excludes `Ctrl+click`/multi-click/scrollbars, and sends an off-window synthetic `.leftMouseUp` before
    /// `performDrag` so SwiftUI buttons cleanly release pressed state without firing.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            onPointerDown?()
            let isEligibleSingleClick = (event.clickCount == 1) && !event.modifierFlags.contains(.control)
            let isScrollbarHit: Bool
            if let contentView {
                let hitPoint = contentView.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
                isScrollbarHit = (contentView.hitTest(hitPoint) is NSScroller)
            } else {
                isScrollbarHit = false
            }

            if isEligibleSingleClick && !isScrollbarHit {
                pendingDragDownEvent = event
                pendingDragStartInWindow = event.locationInWindow
            } else {
                pendingDragDownEvent = nil
                pendingDragStartInWindow = nil
            }

            super.sendEvent(event)

            // If `super.sendEvent` ran a modal loop (e.g. menu) that consumed `.leftMouseUp`, clear stale state.
            if (NSEvent.pressedMouseButtons & 1) == 0 {
                pendingDragDownEvent = nil
                pendingDragStartInWindow = nil
            }

        case .leftMouseDragged:
            if let downEvent = pendingDragDownEvent,
               let start = pendingDragStartInWindow,
               event.eventNumber == downEvent.eventNumber
            {
                let dx = event.locationInWindow.x - start.x
                let dy = event.locationInWindow.y - start.y
                if hypot(dx, dy) >= 5.0 {
                    pendingDragDownEvent = nil
                    pendingDragStartInWindow = nil
                    if let cancelUp = NSEvent.mouseEvent(
                        with: .leftMouseUp,
                        location: NSPoint(x: -10_000, y: -10_000),
                        modifierFlags: event.modifierFlags,
                        timestamp: event.timestamp,
                        windowNumber: windowNumber,
                        context: nil,
                        eventNumber: downEvent.eventNumber,
                        clickCount: 1,
                        pressure: 0
                    ) {
                        super.sendEvent(cancelUp)
                    }
                    performDrag(with: downEvent)
                    return
                }
            }
            super.sendEvent(event)

        case .leftMouseUp, .rightMouseDown, .otherMouseDown:
            if event.type == .rightMouseDown { onPointerDown?() }
            pendingDragDownEvent = nil
            pendingDragStartInWindow = nil
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }

    // MARK: - NSWindowDelegate (Synchronous move tracking)

    func windowDidMove(_ notification: Notification) {
        guard !isProgrammaticFrameChange else { return }
        dragPersistWorkItem?.cancel()
        let currentX = frame.origin.x
        let currentMaxY = frame.maxY
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.preferences.saveTopAnchor(x: currentX, maxY: currentMaxY)
            }
        }
        dragPersistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// BL-012: "贴在桌面" sits just below normal app windows (level -1) instead of right above desktop icons.
    /// Screenshot tools such as CleanShot hide desktop icons by laying a wallpaper overlay above the icon layer;
    /// a level hugging the icon layer got covered too, so the widget vanished from screenshots.
    static let desktopPinnedLevel = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)

    /// BL-012: `.stationary` keeps the always-on-top widget in place when macOS "Show Desktop"
    /// (thumb + three-finger spread / F11) sweeps every other window off screen.
    static let floatingCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
    ]

    func applyPinMode(_ mode: WidgetPinMode) {
        temporaryRevealTask?.cancel()
        temporaryRevealTask = nil
        switch mode {
        case .desktop:
            level = Self.desktopPinnedLevel
            collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        case .floating:
            level = .floating
            collectionBehavior = Self.floatingCollectionBehavior
        }
    }

    func applyVisibility(_ visible: Bool, revealTemporarily: Bool = false) {
        uiState.isBackdropActive = visible
        if visible {
            reclampToVisibleScreens()
            if revealTemporarily && preferences.pinMode == .desktop {
                revealBrieflyAboveWindows()
            } else {
                applyPinMode(preferences.pinMode)
                orderFrontRegardless()
                invalidateShadow()
            }
            contentView?.needsLayout = true
            contentView?.needsDisplay = true
            displayIfNeeded()
            // Guard against AppKit menu-teardown tick swallowing the initial orderFront on macOS.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.preferences.isWidgetVisible else { return }
                self.orderFrontRegardless()
                self.displayIfNeeded()
            }
        } else {
            // Reset `isHovering` immediately so hiding via right-click never sticks next temporary reveal (R3-13).
            uiState.isHovering = false
            uiState.hoveredTriggerProviderID = nil
            pendingDragDownEvent = nil
            pendingDragStartInWindow = nil
            temporaryRevealTask?.cancel()
            temporaryRevealTask = nil
            orderOut(nil)
            applyPinMode(preferences.pinMode)
        }
    }

    func updateContentSize(_ newSize: CGSize) {
        // BL-019: the mini card with one service is ~139×44pt; still reject the transient 0×0 layout passes (R3-12).
        guard newSize.width > 60 && newSize.height > 30 else { return }
        let clampedHeight = min(newSize.height, WidgetLayoutMetrics.maxCardHeight)
        let targetSize = CGSize(width: ceil(newSize.width), height: ceil(clampedHeight))
        if abs(targetSize.width - frame.width) < 0.5 && abs(targetSize.height - frame.height) < 0.5 {
            return
        }

        let oldTopY = frame.maxY
        let oldOriginX = frame.origin.x
        let wasAtSavedAnchor: Bool = {
            guard let saved = preferences.savedTopAnchor else { return false }
            return abs(saved.x - oldOriginX) <= 1.0 && abs(saved.y - oldTopY) <= 1.0
        }()
        var newX = oldOriginX
        var snappedRightEdge = false
        if let screen = currentScreen(), abs(screen.visibleFrame.maxX - frame.maxX) <= 48 {
            newX = frame.maxX - targetSize.width
            snappedRightEdge = abs(newX - oldOriginX) >= 0.5
        }

        var candidate = NSRect(
            x: newX,
            y: oldTopY - targetSize.height,
            width: targetSize.width,
            height: targetSize.height
        )
        candidate = clamp(candidate)

        isProgrammaticFrameChange = true
        setFrame(candidate, display: true, animate: false)
        invalidateShadow()
        isProgrammaticFrameChange = false

        // Persist updated right-snapped anchor only when the window was actually at its saved anchor
        // (avoids overwriting a disconnected external display's saved coordinates when temporarily clamped, V-10).
        if snappedRightEdge && wasAtSavedAnchor && abs(candidate.origin.x - oldOriginX) >= 0.5 {
            dragPersistWorkItem?.cancel()
            dragPersistWorkItem = nil
            preferences.saveTopAnchor(x: candidate.origin.x, maxY: candidate.maxY)
        }
    }

    func setBackdropActive(_ active: Bool) {
        uiState.isBackdropActive = active && isVisible
    }

    // MARK: - Private Helpers

    /// Temporarily elevates above windows, validates live pointer location on hover, and caps extension at 15s (R3-13).
    private func revealBrieflyAboveWindows() {
        temporaryRevealTask?.cancel()
        level = .floating
        collectionBehavior = Self.floatingCollectionBehavior
        orderFrontRegardless()
        invalidateShadow()

        temporaryRevealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            let maxEnd = Date().addingTimeInterval(15.0)
            while let self,
                  !Task.isCancelled,
                  Date() < maxEnd,
                  (
                      (self.uiState.isHovering && NSMouseInRect(NSEvent.mouseLocation, self.frame, false))
                      || RunLoop.current.currentMode == .eventTracking
                  )
            {
                try? await Task.sleep(for: .milliseconds(400))
            }
            guard let self, !Task.isCancelled else { return }
            if !NSMouseInRect(NSEvent.mouseLocation, self.frame, false) {
                self.uiState.isHovering = false
                self.uiState.hoveredTriggerProviderID = nil
            }
            if self.preferences.pinMode == .desktop {
                self.applyPinMode(.desktop)
            }
        }
    }

    private func restoreOrPlaceDefaultOrigin() {
        dragPersistWorkItem?.cancel()
        dragPersistWorkItem = nil
        if let anchor = preferences.savedTopAnchor {
            let origin = WindowGeometry.originFromTopAnchor(anchor: anchor, height: frame.height)
            let candidate = NSRect(origin: origin, size: frame.size)
            isProgrammaticFrameChange = true
            setFrame(clamp(candidate), display: true, animate: false)
            isProgrammaticFrameChange = false
        } else if let screen = primaryScreen() {
            let origin = WindowGeometry.topRightOrigin(
                size: frame.size,
                visibleFrame: screen.visibleFrame,
                margin: WidgetLayoutMetrics.screenMargin
            )
            isProgrammaticFrameChange = true
            setFrame(NSRect(origin: origin, size: frame.size), display: true, animate: false)
            isProgrammaticFrameChange = false
            preferences.saveTopAnchor(x: frame.origin.x, maxY: frame.maxY)
        }
    }

    private func reclampToVisibleScreens() {
        let baseCandidate: NSRect
        if let anchor = preferences.savedTopAnchor {
            let origin = WindowGeometry.originFromTopAnchor(anchor: anchor, height: frame.height)
            baseCandidate = NSRect(origin: origin, size: frame.size)
        } else {
            baseCandidate = frame
        }
        let clamped = clamp(baseCandidate)
        if clamped != frame {
            isProgrammaticFrameChange = true
            setFrame(clamped, display: true, animate: false)
            invalidateShadow()
            isProgrammaticFrameChange = false
        }
    }

    private func clamp(_ candidate: NSRect) -> NSRect {
        let screens = NSScreen.screens.map(\.visibleFrame)
        let fallback = primaryScreen()?.visibleFrame
        return WindowGeometry.clampedFrame(
            candidate,
            screens: screens,
            fallbackScreen: fallback,
            margin: WidgetLayoutMetrics.clampMargin
        )
    }

    private func currentScreen() -> NSScreen? {
        NSScreen.screens.max(by: { lhs, rhs in
            lhs.visibleFrame.intersection(frame).area < rhs.visibleFrame.intersection(frame).area
        }) ?? primaryScreen()
    }

    private func primaryScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.origin == .zero })
            ?? NSScreen.screens.first
            ?? NSScreen.main
    }
}

private extension CGRect {
    var area: CGFloat {
        guard !isNull, !isEmpty else { return 0 }
        return width * height
    }
}
