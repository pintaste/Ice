//
//  MenuBarOverlayPanel.swift
//  Ice
//

import Cocoa
import Combine

// MARK: - Overlay Panel

/// A subclass of `NSPanel` that sits atop or behind the menu bar to alter its appearance.
final class MenuBarOverlayPanel: NSPanel {
    /// Flags representing the updatable components of a panel.
    enum UpdateFlag: String, CustomStringConvertible {
        case applicationMenuFrame
        case desktopWallpaper

        var description: String { rawValue }
    }

    /// The visual mode the panel is currently rendering in.
    enum RenderMode: Equatable {
        case backdrop
        case topCornersOnly
    }

    /// A context that manages panel update tasks.
    private final class UpdateTaskContext {
        private var tasks = [UpdateFlag: Task<Void, any Error>]()

        func setTask(for flag: UpdateFlag, timeout: Duration, operation: @escaping () async throws -> Void) {
            cancelTask(for: flag)
            tasks[flag] = Task.detached(timeout: timeout) {
                try await operation()
            }
        }

        func cancelTask(for flag: UpdateFlag) {
            tasks.removeValue(forKey: flag)?.cancel()
        }
    }

    /// A Boolean value that indicates whether the panel needs to be shown.
    @Published var needsShow = false

    /// A Boolean value that indicates whether the user is dragging a menu bar item.
    @Published var isDraggingMenuBarItem = false

    /// The current visual mode the panel is rendering in.
    @Published private(set) var renderMode: RenderMode = .backdrop

    /// Flags representing the components of the panel currently in need of an update.
    @Published private(set) var updateFlags = Set<UpdateFlag>()

    /// The frame of the application menu.
    @Published private(set) var applicationMenuFrame: CGRect?

    /// The current desktop wallpaper, clipped to the bounds of the menu bar.
    @Published private(set) var desktopWallpaper: CGImage?

    /// Storage for internal observers.
    private var cancellables = Set<AnyCancellable>()

    /// The context that manages panel update tasks.
    private let updateTaskContext = UpdateTaskContext()

    /// When the desktop wallpaper was last captured, in monotonic uptime seconds.
    private var lastWallpaperCapture: TimeInterval?

    /// Cheap fingerprint of the owning screen's wallpaper URL and options.
    private var lastDesktopImageSignature: String?

    /// When the wallpaper signature last changed, in monotonic uptime seconds.
    private var lastSignatureChange: TimeInterval?

    /// Whether a wallpaper refresh was deferred while the panel was invalid.
    private var wallpaperRefreshPending = false

    /// Monotonic counter of wallpaper capture requests for deduping back-to-back updates.
    private var wallpaperRequestCount = 0

    /// The value of ``wallpaperRequestCount`` at the last wallpaper capture.
    private var capturedWallpaperRequestCount = 0

    /// Cached menu bar height for this panel's screen.
    var cachedMenuBarHeight: CGFloat

    /// The shared app state.
    private(set) weak var appState: AppState?

    /// The screen that owns the panel.
    let owningScreen: NSScreen

    /// Creates an overlay panel with the given app state and owning screen.
    init(appState: AppState, owningScreen: NSScreen) {
        self.appState = appState
        self.owningScreen = owningScreen
        self.cachedMenuBarHeight = owningScreen.getMenuBarHeight() ?? NSStatusBar.system.thickness
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .statusBar
        self.title = "Menu Bar Overlay"
        self.hidesOnDeactivate = false
        self.canHide = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.collectionBehavior = [.ignoresCycle, .canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        self.contentView = MenuBarOverlayPanelContentView()
        updateLevel(for: appState.appearanceManager.configuration.current.appearanceKind)
        configureCancellables()
    }

    private var needsWallpaperCapture: Bool {
        appState?.appearanceManager.configuration.shapeKind != .none
    }

    private var activeUpdateFlags: Set<UpdateFlag> {
        needsWallpaperCapture ? [.applicationMenuFrame, .desktopWallpaper] : [.applicationMenuFrame]
    }

    func updateLevel(for kind: MenuBarAppearanceKind) {
        let target: NSWindow.Level = switch kind {
        case .backdrop: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        case .none, .tint: .statusBar
        }
        if level != target {
            level = target
        }
    }

    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, updateVisibility() else {
                    return
                }
                insertUpdateFlag(.applicationMenuFrame)
                if needsWallpaperCapture {
                    insertUpdateFlag(.desktopWallpaper)
                }
            }
            .store(in: &c)

        DistributedNotificationCenter.default()
            .publisher(for: DistributedNotificationCenter.interfaceThemeChangedNotification)
            .debounce(for: 0.1, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, needsWallpaperCapture else {
                    return
                }
                // (#819): capture twice (early + settled) instead of looping every second.
                updateTaskContext.setTask(for: .desktopWallpaper, timeout: .seconds(5)) {
                    try await Task.sleep(for: .milliseconds(500))
                    self.insertUpdateFlag(.desktopWallpaper)
                    try await Task.sleep(for: .seconds(2))
                    self.insertUpdateFlag(.desktopWallpaper)
                }
            }
            .store(in: &c)

        Publishers.Merge(
            NSWorkspace.shared.publisher(for: \.menuBarOwningApplication, options: .old)
                .combineLatest(NSWorkspace.shared.publisher(for: \.menuBarOwningApplication, options: .new))
                .compactMap { $0 == $1 ? nil : $0 },
            NSWorkspace.shared.publisher(for: \.frontmostApplication, options: .old)
                .combineLatest(NSWorkspace.shared.publisher(for: \.frontmostApplication, options: .new))
                .compactMap { $0 == $1 ? nil : $0 }
        )
        .removeDuplicates()
        .sink { [weak self] _ in
            guard
                let self,
                let appState,
                updateVisibility()
            else {
                return
            }
            let displayID = owningScreen.displayID
            updateTaskContext.setTask(for: .applicationMenuFrame, timeout: .seconds(10)) {
                var hasDoneInitialUpdate = false
                while true {
                    try Task.checkCancellation()
                    guard
                        let latestFrame = await appState.menuBarManager.getApplicationMenuFrame(for: displayID),
                        latestFrame != self.applicationMenuFrame
                    else {
                        if hasDoneInitialUpdate {
                            try await Task.sleep(for: .seconds(1))
                        } else {
                            try await Task.sleep(for: .milliseconds(1))
                        }
                        continue
                    }
                    self.insertUpdateFlag(.applicationMenuFrame)
                    hasDoneInitialUpdate = true
                }
            }
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                if self.owningScreen != NSScreen.main {
                    self.updateTaskContext.cancelTask(for: .applicationMenuFrame)
                }
            }
        }
        .store(in: &c)

        Publishers.Merge(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
            NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            guard let self, updateVisibility() else {
                return
            }
            orderForCurrentLevel()
        }
        .store(in: &c)

        Publishers.Merge(
            publisher(for: \.isOnActiveSpace)
                .receive(on: DispatchQueue.main)
                .filter { $0 }
                .mapToVoid(),
            UniversalEventMonitor
                .publisher(for: .leftMouseDown)
                .mapToVoid()
        )
        .debounce(for: 0.05, scheduler: DispatchQueue.main)
        .sink { [weak self] in
            guard let self, updateVisibility() else {
                return
            }
            insertUpdateFlag(.applicationMenuFrame)
        }
        .store(in: &c)

        NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .debounce(for: 0.1, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else {
                    return
                }
                if let height = owningScreen.getMenuBarHeight(), height > 0 {
                    cachedMenuBarHeight = height
                }
                updateVisibility()
            }
            .store(in: &c)

        // (#819): check cheap wallpaper URL/options fingerprint every 5s instead of
        // calling CGWindowList capture on a timer.
        lastDesktopImageSignature = desktopImageSignature()
        Timer.publish(every: 5, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, needsWallpaperCapture else {
                    return
                }
                let signature = desktopImageSignature()
                if signature != lastDesktopImageSignature {
                    lastDesktopImageSignature = signature
                    insertUpdateFlag(.desktopWallpaper)
                    let now = ProcessInfo.processInfo.systemUptime
                    if lastSignatureChange.map({ now - $0 > 10 }) ?? true {
                        Task { [weak self] in
                            try? await Task.sleep(for: .seconds(2))
                            guard let self, needsWallpaperCapture else {
                                return
                            }
                            insertUpdateFlag(.desktopWallpaper)
                        }
                    }
                    lastSignatureChange = now
                } else if wallpaperRefreshPending {
                    insertUpdateFlag(.desktopWallpaper)
                }
            }
            .store(in: &c)

        Publishers.Merge(
            NSWorkspace.shared.notificationCenter
                .publisher(for: NSWorkspace.didWakeNotification)
                .mapToVoid(),
            DistributedNotificationCenter.default()
                .publisher(for: Notification.Name("com.apple.screenIsUnlocked"))
                .mapToVoid()
        )
        .debounce(for: 1, scheduler: DispatchQueue.main)
        .sink { [weak self] in
            guard let self, needsWallpaperCapture else {
                return
            }
            insertUpdateFlag(.desktopWallpaper)
        }
        .store(in: &c)

        // Periodic 30-minute refresh for time-of-day dynamic wallpapers when custom shape is active.
        Timer.publish(every: 1800, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, needsWallpaperCapture else {
                    return
                }
                insertUpdateFlag(.desktopWallpaper)
            }
            .store(in: &c)

        Timer.publish(every: 10, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                self?.insertUpdateFlag(.applicationMenuFrame)
            }
            .store(in: &c)

        $needsShow
            .debounce(for: 0.05, scheduler: DispatchQueue.main)
            .sink { [weak self] needsShow in
                guard let self, needsShow else {
                    return
                }
                defer {
                    self.needsShow = false
                }
                updateVisibility()
            }
            .store(in: &c)

        $updateFlags
            .debounce(for: 0.05, scheduler: DispatchQueue.main)
            .sink { [weak self] flags in
                guard let self, !flags.isEmpty else {
                    return
                }
                defer {
                    self.updateFlags.removeAll()
                }
                let windows = WindowInfo.getOnScreenWindows()
                if let owningDisplay = validate(with: windows) {
                    performUpdates(for: flags, windows: windows, display: owningDisplay)
                } else if flags.contains(.desktopWallpaper), needsWallpaperCapture, !wallpaperRefreshPending {
                    wallpaperRefreshPending = true
                }
            }
            .store(in: &c)

        if let appState {
            appState.menuBarManager.$isMenuBarHiddenBySystem
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.updateVisibility()
                }
                .store(in: &c)

            appState.menuBarManager.$isMenuBarHiddenBySystemPresentationOptions
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.updateVisibility()
                }
                .store(in: &c)

            appState.$isActiveSpaceFullscreen
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.updateVisibility()
                }
                .store(in: &c)

            appState.appearanceManager.$configuration
                .map { $0.current.appearanceKind }
                .removeDuplicates()
                .sink { [weak self] kind in
                    self?.updateLevel(for: kind)
                }
                .store(in: &c)

            for section in appState.menuBarManager.sections {
                section.controlItem.$windowFrame
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in
                        self?.insertUpdateFlag(.applicationMenuFrame)
                    }
                    .store(in: &c)
            }
        }

        cancellables = c
    }

    private func insertUpdateFlag(_ flag: UpdateFlag) {
        if flag == .desktopWallpaper {
            wallpaperRequestCount += 1
        }
        updateFlags.insert(flag)
    }

    @discardableResult
    private func updateVisibility() -> Bool {
        guard
            let appState,
            !appState.isPreview,
            appState.appearanceManager.overlayPanels.contains(self)
        else {
            return false
        }

        let isMenuBarHidden = appState.menuBarManager.isMenuBarHiddenBySystem(on: owningScreen)
        let isFullscreen = appState.menuBarManager.isSpaceFullscreen(on: owningScreen)
        let info = appState.appearanceManager.configuration.effectiveScreenShapeInfo(for: owningScreen)
        let cornerRadius = hasActiveRoundedTopScreenCorners() ? info.cornerRadius : 0

        if owningScreen.hasNotch {
            renderMode = .backdrop
            if isMenuBarHidden {
                alphaValue = 0
                updateFlags.removeAll()
                orderOut(nil)
                return false
            }
            applyBackdropFrame(cornerExtension: cornerRadius)
            orderForCurrentLevel()
            alphaValue = 1
            if needsWallpaperCapture {
                wallpaperRequestCount += 1
            }
            updateFlags = activeUpdateFlags
            return true
        }

        let canShowFullscreenCorners = !isFullscreen || info.showInFullscreen
        let shouldShowCornersOnly = isMenuBarHidden && cornerRadius > 0 && canShowFullscreenCorners

        if isMenuBarHidden {
            if shouldShowCornersOnly {
                renderMode = .topCornersOnly
                applyCornersOnlyFrame(cornerExtension: cornerRadius)
                orderFrontRegardless()
                alphaValue = 1
                updateFlags.removeAll()
                contentView?.needsDisplay = true
                return true
            }
            renderMode = .backdrop
            orderOut(nil)
            return false
        }

        renderMode = .backdrop
        applyBackdropFrame(cornerExtension: cornerRadius)
        orderForCurrentLevel()
        alphaValue = 1
        if needsWallpaperCapture {
            wallpaperRequestCount += 1
        }
        updateFlags = activeUpdateFlags
        return true
    }

    private func orderForCurrentLevel() {
        guard
            level.rawValue < NSWindow.Level.statusBar.rawValue,
            let menuBarWindow = WindowInfo.getMenuBarWindow(for: owningScreen.displayID)
        else {
            orderFrontRegardless()
            return
        }
        order(.below, relativeTo: Int(menuBarWindow.windowID))
    }

    private func applyBackdropFrame(cornerExtension: CGFloat) {
        let menuBarHeight = cachedMenuBarHeight
        let newFrame = CGRect(
            x: owningScreen.frame.minX,
            y: (owningScreen.frame.maxY - menuBarHeight) - 5 - cornerExtension,
            width: owningScreen.frame.width,
            height: menuBarHeight + 5 + cornerExtension
        )
        if frame != newFrame {
            setFrame(newFrame, display: false)
        }
    }

    private func applyCornersOnlyFrame(cornerExtension: CGFloat) {
        let newFrame = CGRect(
            x: owningScreen.frame.minX,
            y: owningScreen.frame.maxY - cornerExtension,
            width: owningScreen.frame.width,
            height: cornerExtension
        )
        if frame != newFrame {
            setFrame(newFrame, display: false)
        }
    }

    private func hasActiveRoundedTopScreenCorners() -> Bool {
        guard let appearanceManager = appState?.appearanceManager else {
            return false
        }
        return appearanceManager.hasActiveRoundedTopScreenCorners(
            for: owningScreen,
            in: appearanceManager.configuration
        )
    }

    private func validate(with windows: [WindowInfo]) -> CGDirectDisplayID? {
        guard let appState else {
            return nil
        }
        guard renderMode == .backdrop else {
            return nil
        }
        let owningDisplay = owningScreen.displayID
        guard appState.menuBarManager.hasValidMenuBar(in: windows, for: owningDisplay) else {
            return nil
        }
        return owningDisplay
    }

    private func updateApplicationMenuFrame(for display: CGDirectDisplayID) {
        guard let menuBarManager = appState?.menuBarManager else {
            return
        }
        applicationMenuFrame = menuBarManager.getApplicationMenuFrame(for: display)
    }

    private func updateDesktopWallpaper(for display: CGDirectDisplayID, with windows: [WindowInfo]) {
        guard
            needsWallpaperCapture,
            appState?.appearanceManager.overlayPanels.contains(self) == true
        else {
            return
        }
        guard
            let wallpaperWindow = WindowInfo.getWallpaperWindow(from: windows, for: display),
            let menuBarWindow = WindowInfo.getMenuBarWindow(from: windows, for: display)
        else {
            wallpaperRefreshPending = true
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastWallpaperCapture, now - lastWallpaperCapture < 1 {
            if wallpaperRequestCount != capturedWallpaperRequestCount {
                wallpaperRefreshPending = true
            }
            return
        }
        lastWallpaperCapture = now
        capturedWallpaperRequestCount = wallpaperRequestCount
        wallpaperRefreshPending = false
        lastDesktopImageSignature = desktopImageSignature()
        let wallpaper = ScreenCapture.captureWindow(wallpaperWindow.windowID, screenBounds: menuBarWindow.frame)
        if desktopWallpaper?.dataProvider?.data != wallpaper?.dataProvider?.data {
            desktopWallpaper = wallpaper
        }
    }

    private func desktopImageSignature() -> String {
        let workspace = NSWorkspace.shared
        let url = workspace.desktopImageURL(for: owningScreen)?.absoluteString ?? "-"
        let options = (workspace.desktopImageOptions(for: owningScreen) ?? [:])
            .map { "\($0.key.rawValue)=\($0.value)" }
            .sorted()
            .joined(separator: ",")
        return "\(url)|\(options)"
    }

    private func performUpdates(for flags: Set<UpdateFlag>, windows: [WindowInfo], display: CGDirectDisplayID) {
        if flags.contains(.applicationMenuFrame) {
            updateApplicationMenuFrame(for: display)
        }
        if flags.contains(.desktopWallpaper) {
            updateDesktopWallpaper(for: display, with: windows)
        }
    }

    override func isAccessibilityElement() -> Bool {
        false
    }
}
