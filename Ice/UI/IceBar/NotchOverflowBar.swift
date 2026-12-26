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

@MainActor
final class NotchOverflowBarPanel: NSPanel {
    static let itemSlotWidth: CGFloat = 28
    static let itemSpacing: CGFloat = 2

    private weak var appState: AppState?

    private let state = NotchOverflowState()

    private var cancellables = Set<AnyCancellable>()

    private var refreshTask: Task<Void, Never>?

    init(appState: AppState) {
        super.init(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )
        self.appState = appState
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

    func performSetup() {
        configureCancellables()
        scheduleRefresh()
    }

    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        guard let appState else {
            return
        }

        let sectionStates = Publishers.MergeMany(
            appState.menuBarManager.sections.map { $0.controlItem.$state.mapToVoid() }
        )

        let sectionFrames = Publishers.MergeMany(
            appState.menuBarManager.sections.map { $0.controlItem.$windowFrame.mapToVoid() }
        )

        let settingsChanges = Publishers.Merge(
            appState.settingsManager.generalSettingsManager.$bridgeNotchOverflowToLeftMenuBar.mapToVoid(),
            appState.settingsManager.generalSettingsManager.$useIceBar.mapToVoid()
        )

        let environmentChanges = Publishers.Merge5(
            appState.$isActiveSpaceFullscreen.mapToVoid(),
            appState.menuBarManager.$isMenuBarHiddenBySystem.mapToVoid(),
            appState.menuBarManager.$isMenuBarHiddenBySystemUserDefaults.mapToVoid(),
            NSWorkspace.shared.notificationCenter
                .publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
                .mapToVoid(),
            NotificationCenter.default
                .publisher(for: NSApplication.didChangeScreenParametersNotification)
                .mapToVoid()
        )

        Publishers.Merge4(
            sectionStates,
            sectionFrames,
            settingsChanges,
            appState.itemManager.$itemCache.mapToVoid()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            self?.scheduleRefresh()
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

        // Lightweight metadata-only check (no screen capture) to catch dynamic-width status items.
        Timer.publish(every: 2.0, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                self?.scheduleRefresh()
            }
            .store(in: &c)

        cancellables = c
    }

    func scheduleRefresh(initialDelayMs: Int = 15) {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            if initialDelayMs > 0 {
                try? await Task.sleep(for: .milliseconds(initialDelayMs))
            }
            guard !Task.isCancelled else {
                return
            }
            await self?.refreshNow(retryCount: 0)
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

    private func refreshNow(retryCount: Int) async {
        guard let appState else {
            hidePanel()
            return
        }

        let general = appState.settingsManager.generalSettingsManager
        guard
            general.bridgeNotchOverflowToLeftMenuBar,
            !general.useIceBar,
            !appState.isActiveSpaceFullscreen,
            !appState.menuBarManager.isMenuBarHiddenBySystem,
            !appState.menuBarManager.isMenuBarHiddenBySystemUserDefaults,
            let screen = NSScreen.main,
            screen.hasNotch,
            let leftArea = screen.auxiliaryTopLeftArea
        else {
            hidePanel()
            return
        }

        let allowUnsettled = retryCount >= 6
        let (overflowItems, needsRetry) = appState.itemManager.notchOverflowItems(
            on: screen,
            allowUnsettled: allowUnsettled
        )

        if needsRetry && !allowUnsettled {
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else {
                return
            }
            await refreshNow(retryCount: retryCount + 1)
            return
        }

        guard !overflowItems.isEmpty else {
            hidePanel()
            return
        }

        if let statusAppearance = appState.menuBarManager.section(withName: .visible)?.controlItem.window?.effectiveAppearance ??
            appState.menuBarManager.section(withName: .hidden)?.controlItem.window?.effectiveAppearance
        {
            appearance = statusAppearance
        }

        let menuBarHeight = screen.getMenuBarHeight() ?? max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        let originY = screen.frame.maxY - menuBarHeight
        let rightAnchorX = leftArea.maxX - 8

        let appMenuMaxX = appState.menuBarManager
            .getApplicationMenuFrame(for: screen.displayID)?
            .maxX ?? min(leftArea.maxX - 120, 320)

        let leftLimitX = max(leftArea.minX + 8, appMenuMaxX + 10)
        let availableWidth = max(0, rightAnchorX - leftLimitX)

        let count = CGFloat(overflowItems.count)
        let idealWidth = (count * Self.itemSlotWidth) + (max(0, count - 1) * Self.itemSpacing) + 4

        if
            idealWidth > availableWidth,
            appState.settingsManager.advancedSettingsManager.hideApplicationMenus,
            !appState.menuBarManager.isHidingApplicationMenus,
            appState.menuBarManager.sections.contains(where: { $0.controlItem.state == .showItems }),
            appState.settingsWindow?.isVisible != true
        {
            appState.menuBarManager.hideApplicationMenus()
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else {
                return
            }
            await refreshNow(retryCount: retryCount + 1)
            return
        }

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
        let isActuallyOnScreen = windowNumber > 0 && WindowInfo(windowID: CGWindowID(windowNumber))?.isOnScreen == true
        if !isVisible || !isActuallyOnScreen {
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
            rootView: NotchOverflowBarView()
                .environmentObject(appState.itemManager)
                .environmentObject(state)
                .erasedToAnyView()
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
    @EnvironmentObject var state: NotchOverflowState

    var body: some View {
        Group {
            if state.isScrollable {
                ScrollView(.horizontal, showsIndicators: false) {
                    itemRow
                }
                .defaultScrollAnchor(.trailing)
            } else {
                itemRow
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }

    private var itemRow: some View {
        HStack(spacing: NotchOverflowBarPanel.itemSpacing) {
            ForEach(state.items, id: \.windowID) { item in
                NotchOverflowItemView(item: item, barHeight: state.barHeight)
            }
        }
        .padding(.horizontal, 2)
        .frame(height: state.barHeight)
    }
}

// MARK: - NotchOverflowItemView

private struct NotchOverflowItemView: View {
    @EnvironmentObject var itemManager: MenuBarItemManager
    @State private var isHovering = false
    @State private var isPressed = false

    let item: MenuBarItem
    let barHeight: CGFloat

    private var leftClickAction: () -> Void {
        return { [weak itemManager] in
            itemManager?.tempShowItem(item, clickWhenFinished: true, mouseButton: .left)
        }
    }

    private var rightClickAction: () -> Void {
        return { [weak itemManager] in
            itemManager?.tempShowItem(item, clickWhenFinished: true, mouseButton: .right)
        }
    }

    private var systemSymbolName: String? {
        let title = item.info.title
        switch item.info.namespace {
        case .controlCenter:
            return switch title {
            case "WiFi": "wifi"
            case "Bluetooth": "dot.radiowaves.left.and.right"
            case "Battery": "battery.100percent"
            case "FocusModes": "moon.fill"
            case "Sound": "speaker.wave.2.fill"
            case "Display": "sun.max.fill"
            case "NowPlaying": "play.circle"
            case "ScreenMirroring": "rectangle.on.rectangle"
            case "StageManager": "squares.leading.rectangle"
            case "KeyboardBrightness": "light.max"
            case "AccessibilityShortcuts": "accessibility"
            case "UserSwitcher": "person.crop.circle"
            case "AirDrop": "airplayaudio"
            case "BentoBox": "switch.2"
            case "Clock": "clock"
            default: nil
            }
        case .systemUIServer:
            return switch title {
            case "Siri": "mic.fill"
            case "TimeMachine.TMMenuExtraHost", "TimeMachineMenuExtra.TMMenuExtraHost":
                "clock.arrow.circlepath"
            default: nil
            }
        case MenuBarItemInfo.Namespace("com.apple.Passwords.MenuBarExtra"):
            return "key.fill"
        case MenuBarItemInfo.Namespace("com.apple.TextInputMenuAgent"):
            return "character.textbox"
        default:
            return nil
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(isPressed ? 0.22 : isHovering ? 0.12 : 0))
                .padding(.vertical, 4)

            iconContent
        }
        .frame(width: NotchOverflowBarPanel.itemSlotWidth, height: barHeight)
        .contentShape(Rectangle())
        .overlay {
            NotchOverflowClickView(
                item: item,
                isHovering: $isHovering,
                isPressed: $isPressed,
                leftClickAction: leftClickAction,
                rightClickAction: rightClickAction
            )
        }
        .accessibilityLabel(item.displayName)
        .accessibilityAction(named: "left click", leftClickAction)
        .accessibilityAction(named: "right click", rightClickAction)
    }

    @ViewBuilder
    private var iconContent: some View {
        if let symbol = systemSymbolName {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.primary)
        } else if let appIcon = item.owningApplication?.icon {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 18, height: 18)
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
    @Binding var isHovering: Bool
    @Binding var isPressed: Bool
    let leftClickAction: () -> Void
    let rightClickAction: () -> Void

    func makeNSView(context: Context) -> Represented {
        Represented(
            item: item,
            onHoverChange: { isHovering = $0 },
            onPressChange: { isPressed = $0 },
            leftClickAction: leftClickAction,
            rightClickAction: rightClickAction
        )
    }

    func updateNSView(_ nsView: Represented, context: Context) {
        nsView.item = item
        nsView.onHoverChange = { isHovering = $0 }
        nsView.onPressChange = { isPressed = $0 }
        nsView.leftClickAction = leftClickAction
        nsView.rightClickAction = rightClickAction
    }
}
