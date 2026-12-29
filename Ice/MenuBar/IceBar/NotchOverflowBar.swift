//
//  NotchOverflowBar.swift
//  Ice
//

import Combine
import SwiftUI

// MARK: - NotchOverflowState

@MainActor
private final class NotchOverflowState: ObservableObject {
    @Published var items = [MenuBarItem]()
    @Published var barHeight: CGFloat = 28
    @Published var isScrollable = false
}

// MARK: - NotchOverflowBarPanel

/// Displays menu bar items that overflow past the notch into the empty menu bar
/// area to the left of the notch, flush with the native top menu bar and without
/// triggering any background screen captures.
@MainActor
final class NotchOverflowBarPanel: NSPanel {
    static let itemSlotWidth: CGFloat = 28
    static let itemSpacing: CGFloat = 2

    private weak var appState: AppState?

    private let state = NotchOverflowState()

    private var cancellables = Set<AnyCancellable>()

    private var refreshTask: Task<Void, Never>?

    private var cachedAppMenuKey: (pid: pid_t, displayID: CGDirectDisplayID)?
    private var cachedAppMenuMaxX: CGFloat?

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )
        self.title = "Notch Overflow Bar"
        self.titlebarAppearsTransparent = true
        self.isMovable = false
        self.isMovableByWindowBackground = false
        self.allowsToolTipsWhenApplicationIsInactive = true
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.canHide = false
        self.animationBehavior = .none
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = false
        self.level = .statusBar + 1
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenNone, .ignoresCycle]
    }

    func performSetup(with appState: AppState) {
        self.appState = appState
        configureCancellables()
        scheduleRefresh()
    }

    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        guard let appState else {
            return
        }

        let sectionStates = Publishers.MergeMany(
            appState.menuBarManager.sections.map { $0.controlItem.$state.map { _ in () } }
        )

        let settingsChanges = Publishers.Merge(
            appState.settings.general.$bridgeNotchOverflowToLeftMenuBar.map { _ in () },
            appState.settings.general.$useIceBar.map { _ in () }
        )

        let environmentChanges = Publishers.Merge5(
            appState.$activeSpace.map { _ in () },
            appState.menuBarManager.$isMenuBarHiddenBySystem.map { _ in () },
            appState.menuBarManager.$isMenuBarHiddenBySystemUserDefaults.map { _ in () },
            NSWorkspace.shared.notificationCenter
                .publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
                .map { _ in () },
            NotificationCenter.default
                .publisher(for: NSApplication.didChangeScreenParametersNotification)
                .map { _ in () }
        )

        Publishers.Merge(
            settingsChanges,
            appState.itemManager.$itemCache.map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            self?.scheduleRefresh()
        }
        .store(in: &c)

        // After toggling a section on macOS 27, wait for MenuBarAgent's ~400ms
        // overflow animation to settle before scanning which items remain in `«`.
        sectionStates
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                if #available(macOS 27.0, *) {
                    self?.scheduleRefresh(initialDelayMs: 500)
                } else {
                    self?.scheduleRefresh(initialDelayMs: 30)
                }
            }
            .store(in: &c)

        environmentChanges
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.scheduleRefresh()
            }
            .store(in: &c)

        NSWorkspace.shared.publisher(for: \.menuBarOwningApplication)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleRefresh(initialDelayMs: 80)
            }
            .store(in: &c)

        Publishers.Merge(
            NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification),
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.scheduleRefresh(initialDelayMs: 30)
        }
        .store(in: &c)

        DistributedNotificationCenter.default()
            .publisher(for: DistributedNotificationCenter.interfaceThemeChangedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleRefresh(initialDelayMs: 50)
            }
            .store(in: &c)

        cancellables = c
    }

    func scheduleRefresh(initialDelayMs: Int = 20) {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            if initialDelayMs > 0 {
                try? await Task.sleep(for: .milliseconds(initialDelayMs))
            }
            guard !Task.isCancelled else {
                return
            }
            await self?.refreshNow()
        }
    }

    private func hidePanel() {
        if !state.items.isEmpty {
            state.items = []
        }
        if isVisible {
            orderOut(nil)
        }
    }

    private func computeOverflowItems(on screen: NSScreen, appState: AppState) async -> [MenuBarItem] {
        let menuBarManager = appState.menuBarManager
        let hiddenIsExpanded = menuBarManager.section(withName: .hidden)?.isHidden == false

        if #available(macOS 27.0, *) {
            // Only bridge overflow items when the hidden section is expanded
            // (so intentionally concealed items are never leaked while hidden).
            guard hiddenIsExpanded else {
                return []
            }
            let displayID = screen.displayID
            return await Task.detached(priority: .userInitiated) {
                MacOS27MenuBarItemProvider.overflowBridgeItems(on: displayID)
            }.value
        }

        let cache = appState.itemManager.itemCache

        var activeSections: [MenuBarSection.Name] = [.visible]
        if hiddenIsExpanded {
            activeSections.append(.hidden)
        }
        if
            menuBarManager.section(withName: .alwaysHidden)?.isEnabled == true,
            menuBarManager.section(withName: .alwaysHidden)?.isHidden == false
        {
            activeSections.append(.alwaysHidden)
        }

        let candidates = activeSections.flatMap { cache[$0] }.filter { item in
            !item.tag.isControlItem &&
            !item.tag.isSystemClone &&
            item.tag != .clock &&
            item.tag != .controlCenter
        }

        var seen = Set<MenuBarItemTag>()
        var overflow = [MenuBarItem]()

        if let rightArea = screen.auxiliaryTopRightArea {
            let notchRightEdge = rightArea.minX
            for item in candidates {
                let occludedByNotch = !item.isOnScreen || item.bounds.minX < notchRightEdge - 1
                if occludedByNotch, seen.insert(item.tag).inserted {
                    overflow.append(item)
                }
            }
        }

        return overflow
    }

    private func refreshNow() async {
        guard let appState else {
            hidePanel()
            return
        }

        let general = appState.settings.general
        guard
            general.bridgeNotchOverflowToLeftMenuBar,
            !general.useIceBar,
            !appState.activeSpace.isFullscreen,
            !appState.menuBarManager.isMenuBarHiddenBySystem,
            !appState.menuBarManager.isMenuBarHiddenBySystemUserDefaults,
            let screen = NSScreen.main,
            screen.hasNotch,
            let leftArea = screen.auxiliaryTopLeftArea
        else {
            hidePanel()
            return
        }

        let overflowItems = await computeOverflowItems(on: screen, appState: appState)
        guard !Task.isCancelled else {
            return
        }
        guard !overflowItems.isEmpty else {
            hidePanel()
            return
        }

        if let statusAppearance = appState.menuBarManager.controlItem(withName: .visible)?.window?.effectiveAppearance {
            appearance = statusAppearance
        }

        let menuBarHeight = screen.getMenuBarHeight() ?? max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        let originY = screen.frame.maxY - menuBarHeight
        let rightAnchorX = leftArea.maxX - 8

        let ownerPID = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier ?? 0
        let currentKey = (pid: ownerPID, displayID: screen.displayID)
        let appMenuMaxX: CGFloat
        if let cachedKey = cachedAppMenuKey, cachedKey == currentKey, let cached = cachedAppMenuMaxX {
            appMenuMaxX = cached
        } else {
            let measured = screen.getApplicationMenuFrame()?.maxX ?? min(leftArea.maxX - 120, 320)
            cachedAppMenuKey = currentKey
            cachedAppMenuMaxX = measured
            appMenuMaxX = measured
        }
        let leftLimitX = max(leftArea.minX + 8, appMenuMaxX + 10)
        let availableWidth = max(0, rightAnchorX - leftLimitX)

        let count = CGFloat(overflowItems.count)
        let idealWidth = (count * Self.itemSlotWidth) + (max(0, count - 1) * Self.itemSpacing) + 4

        let panelWidth = min(idealWidth, availableWidth)
        guard panelWidth >= Self.itemSlotWidth else {
            hidePanel()
            return
        }

        if state.items != overflowItems {
            state.items = overflowItems
        }
        if state.barHeight != menuBarHeight {
            state.barHeight = menuBarHeight
        }
        let scrollable = idealWidth > (availableWidth + 1)
        if state.isScrollable != scrollable {
            state.isScrollable = scrollable
        }

        if contentView == nil {
            contentView = NotchOverflowHostingView(appState: appState, state: state)
        }

        let targetFrame = CGRect(
            x: rightAnchorX - panelWidth,
            y: originY,
            width: panelWidth,
            height: menuBarHeight
        )
        if frame != targetFrame {
            setFrame(targetFrame, display: true)
        }
        if !isVisible {
            orderFrontRegardless()
        }
    }
}

// MARK: - NotchOverflowHostingView

private final class NotchOverflowHostingView: NSHostingView<AnyView> {
    override var safeAreaInsets: NSEdgeInsets {
        NSEdgeInsets()
    }

    init(appState: AppState, state: NotchOverflowState) {
        super.init(
            rootView: AnyView(
                NotchOverflowBarView(
                    appState: appState,
                    generalSettings: appState.settings.general,
                    itemManager: appState.itemManager,
                    state: state
                )
            )
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @available(*, unavailable)
    required init(rootView: AnyView) {
        fatalError("init(rootView:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

// MARK: - NotchOverflowBarView

private struct NotchOverflowBarView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var generalSettings: GeneralSettings
    @ObservedObject var itemManager: MenuBarItemManager
    @ObservedObject var state: NotchOverflowState

    private var itemRow: some View {
        HStack(spacing: NotchOverflowBarPanel.itemSpacing) {
            ForEach(state.items, id: \.tag) { item in
                NotchOverflowItemButton(
                    item: item,
                    itemManager: itemManager,
                    barHeight: state.barHeight
                )
            }
        }
        .padding(.horizontal, 2)
    }

    var body: some View {
        Group {
            if state.isScrollable {
                ScrollView(.horizontal, showsIndicators: false) {
                    itemRow
                }
            } else {
                itemRow
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .background(Color.clear)
        .environment(\.locale, generalSettings.language.locale)
    }
}

// MARK: - NotchOverflowItemButton

private struct NotchOverflowItemButton: View {
    let item: MenuBarItem
    @ObservedObject var itemManager: MenuBarItemManager
    let barHeight: CGFloat

    @State private var isHovering = false
    @State private var isPressed = false

    private var leftClickAction: () -> Void {
        { [weak itemManager] in
            guard let itemManager else { return }
            Task {
                if #available(macOS 27.0, *) {
                    await itemManager.clickConcealedItem(item, with: .left)
                } else {
                    await itemManager.temporarilyShow(item: item, clickingWith: .left)
                }
            }
        }
    }

    private var rightClickAction: () -> Void {
        { [weak itemManager] in
            guard let itemManager else { return }
            Task {
                if #available(macOS 27.0, *) {
                    await itemManager.clickConcealedItem(item, with: .right)
                } else {
                    await itemManager.temporarilyShow(item: item, clickingWith: .right)
                }
            }
        }
    }

    private var systemSymbolName: String? {
        let title = item.tag.title.lowercased()
        if item.tag.namespace == .controlCenter {
            if title.contains("wifi") { return "wifi" }
            if title.contains("bluetooth") { return "dot.radiowaves.left.and.right" }
            if title.contains("battery") { return "battery.100" }
            if title.contains("sound") || title.contains("audio") { return "speaker.wave.2.fill" }
            if title.contains("focus") { return "moon.fill" }
            if title.contains("screenmirroring") || title.contains("airplay") { return "rectangle.on.rectangle" }
            if title.contains("nowplaying") { return "play.circle.fill" }
            if title.contains("keyboard") { return "keyboard" }
            if title.contains("display") { return "sun.max.fill" }
        }
        if item.tag.namespace == .systemUIServer {
            if title.contains("timemachine") { return "clock.arrow.circlepath" }
            if title.contains("vpn") { return "network.badge.shield.half.filled" }
            if title.contains("siri") { return "sparkles" }
        }
        return nil
    }

    private var appIcon: NSImage? {
        (item.sourceApplication ?? item.owningApplication)?.icon
    }

    var body: some View {
        ZStack {
            if isHovering || isPressed {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(isPressed ? 0.22 : 0.12))
                    .padding(.vertical, 3)
            }
            iconView
        }
        .frame(width: NotchOverflowBarPanel.itemSlotWidth, height: barHeight)
        .contentShape(Rectangle())
        .overlay {
            NotchOverflowClickView(
                item: item,
                onHoverChange: { isHovering = $0 },
                onPressChange: { isPressed = $0 },
                leftClickAction: leftClickAction,
                rightClickAction: rightClickAction
            )
        }
        .help(item.displayName)
        .accessibilityLabel(item.displayName)
    }

    @ViewBuilder
    private var iconView: some View {
        if let symbol = systemSymbolName {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
        } else if let appIcon {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 17, height: 17)
        } else {
            Text(String(item.displayName.prefix(2)))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.primary)
        }
    }
}

// MARK: - NotchOverflowClickView

private struct NotchOverflowClickView: NSViewRepresentable {
    final class Represented: NSView {
        var item: MenuBarItem {
            didSet {
                if toolTip != item.displayName {
                    toolTip = item.displayName
                }
            }
        }
        var onHoverChange: (Bool) -> Void
        var onPressChange: (Bool) -> Void
        var leftClickAction: () -> Void
        var rightClickAction: () -> Void

        private var trackingArea: NSTrackingArea?
        private var lastLeftMouseDownDate = Date.now
        private var lastRightMouseDownDate = Date.now
        private var lastLeftMouseDownLocation = CGPoint.zero
        private var lastRightMouseDownLocation = CGPoint.zero

        init(
            item: MenuBarItem,
            onHoverChange: @escaping (Bool) -> Void,
            onPressChange: @escaping (Bool) -> Void,
            leftClickAction: @escaping () -> Void,
            rightClickAction: @escaping () -> Void
        ) {
            self.item = item
            self.onHoverChange = onHoverChange
            self.onPressChange = onPressChange
            self.leftClickAction = leftClickAction
            self.rightClickAction = rightClickAction
            super.init(frame: .zero)
            self.toolTip = item.displayName
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea {
                removeTrackingArea(trackingArea)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            onHoverChange(true)
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            onHoverChange(false)
            onPressChange(false)
        }

        private func absoluteDistance(_ p1: CGPoint, _ p2: CGPoint) -> CGFloat {
            hypot(p1.x - p2.x, p1.y - p2.y).magnitude
        }

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            onPressChange(true)
            lastLeftMouseDownDate = .now
            lastLeftMouseDownLocation = NSEvent.mouseLocation
        }

        override func rightMouseDown(with event: NSEvent) {
            super.rightMouseDown(with: event)
            onPressChange(true)
            lastRightMouseDownDate = .now
            lastRightMouseDownLocation = NSEvent.mouseLocation
        }

        override func mouseUp(with event: NSEvent) {
            super.mouseUp(with: event)
            onPressChange(false)
            guard
                Date.now.timeIntervalSince(lastLeftMouseDownDate) < 0.5,
                absoluteDistance(lastLeftMouseDownLocation, NSEvent.mouseLocation) < 5
            else {
                return
            }
            leftClickAction()
        }

        override func rightMouseUp(with event: NSEvent) {
            super.rightMouseUp(with: event)
            onPressChange(false)
            guard
                Date.now.timeIntervalSince(lastRightMouseDownDate) < 0.5,
                absoluteDistance(lastRightMouseDownLocation, NSEvent.mouseLocation) < 5
            else {
                return
            }
            rightClickAction()
        }
    }

    let item: MenuBarItem
    let onHoverChange: (Bool) -> Void
    let onPressChange: (Bool) -> Void
    let leftClickAction: () -> Void
    let rightClickAction: () -> Void

    func makeNSView(context: Context) -> Represented {
        Represented(
            item: item,
            onHoverChange: onHoverChange,
            onPressChange: onPressChange,
            leftClickAction: leftClickAction,
            rightClickAction: rightClickAction
        )
    }

    func updateNSView(_ nsView: Represented, context: Context) {
        nsView.item = item
        nsView.onHoverChange = onHoverChange
        nsView.onPressChange = onPressChange
        nsView.leftClickAction = leftClickAction
        nsView.rightClickAction = rightClickAction
    }
}
