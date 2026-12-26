//
//  MenuBarItemImageCache.swift
//  Ice
//

import Cocoa
import Combine
import UniformTypeIdentifiers

/// Cache for menu bar item images.
final class MenuBarItemImageCache: ObservableObject {
    /// How long after Ice Bar, Search, or Menu Bar Layout opens the 3-second timer keeps refreshing.
    private static let liveRefreshWindow: TimeInterval = 30

    /// The cached item images.
    @Published private(set) var images = [MenuBarItemInfo: CGImage]()

    /// The screen of the cached item images.
    private(set) var screen: NSScreen?

    /// The height of the menu bar of the cached item images.
    private(set) var menuBarHeight: CGFloat?

    /// When Ice Bar, Search, or Menu Bar Layout last opened, in monotonic uptime seconds.
    @MainActor private var presentationStart: TimeInterval?

    /// The shared app state.
    private weak var appState: AppState?

    /// Storage for internal observers.
    private var cancellables = Set<AnyCancellable>()

    /// Creates a cache with the given app state.
    init(appState: AppState) {
        self.appState = appState
    }

    /// Sets up the cache.
    @MainActor
    func performSetup() {
        configureCancellables()
    }

    /// Configures the internal observers for the cache.
    @MainActor
    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        // (#819): each capture leaks a small WindowServer page. Keep the 3-second live refresh
        // only during the first 30 seconds after Ice Bar, Search, or Menu Bar Layout opens.
        Timer.publish(every: 3, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else {
                    return
                }
                Task { @MainActor in
                    await self.updateCacheFromTimer()
                }
            }
            .store(in: &c)

        if let appState {
            let navigationState = appState.navigationState
            Publishers.Merge3(
                navigationState.$isIceBarPresented.removeDuplicates().filter { $0 }.mapToVoid(),
                navigationState.$isSearchPresented.removeDuplicates().filter { $0 }.mapToVoid(),
                Publishers.CombineLatest3(
                    navigationState.$isAppFrontmost,
                    navigationState.$isSettingsPresented,
                    navigationState.$settingsNavigationIdentifier
                )
                .map { $0 && $1 && $2 == .menuBarLayout }
                .removeDuplicates()
                .filter { $0 }
                .mapToVoid()
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.presentationStart = ProcessInfo.processInfo.systemUptime
            }
            .store(in: &c)

            Publishers.Merge(
                // Update when the active space or screen parameters change.
                Publishers.Merge(
                    NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification),
                    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                )
                .mapToVoid(),

                // Update when the average menu bar color or cached items change.
                Publishers.Merge(
                    appState.menuBarManager.$averageColorInfo.removeDuplicates().mapToVoid(),
                    appState.itemManager.$itemCache
                        .removeDuplicates()
                        .handleEvents(receiveOutput: { [weak self] itemCache in
                            self?.updateImages(for: itemCache)
                        })
                        .mapToVoid()
                )
            )
            .throttle(for: 0.5, scheduler: DispatchQueue.main, latest: false)
            .sink { [weak self] in
                guard let self else {
                    return
                }
                Task.detached {
                    if ScreenCapture.cachedCheckPermissions() {
                        await self.updateCache()
                    }
                }
            }
            .store(in: &c)
        }

        cancellables = c
    }

    /// Logs a reason for skipping the cache.
    private func logSkippingCache(reason: String) {
        Logger.imageCache.debug("Skipping menu bar item image cache as \(reason)")
    }

    /// Returns the captured status image or a fallback app icon for items macOS cannot capture.
    @MainActor
    func displayImage(for item: MenuBarItem, capture: CGImage?) -> NSImage {
        if let capture, let screen {
            let scale = screen.backingScaleFactor
            return NSImage(
                cgImage: capture,
                size: CGSize(
                    width: CGFloat(capture.width) / scale,
                    height: CGFloat(capture.height) / scale
                )
            )
        }
        let appIcon = item.info.namespace == .controlCenter ? nil : item.owningApplication?.icon
        let icon = appIcon ?? NSWorkspace.shared.icon(for: .application)
        let size = CGSize(width: 24, height: 18)
        return NSImage(size: size, flipped: false) { bounds in
            icon.draw(in: bounds.insetBy(dx: 3, dy: 0))
            return true
        }
    }

    /// Captures the images of the current menu bar items and returns a dictionary containing
    /// the images, keyed by the current menu bar item infos.
    func createImages(for section: MenuBarSection.Name, screen: NSScreen) async -> [MenuBarItemInfo: CGImage] {
        guard let appState else {
            return [:]
        }

        let items = await appState.itemManager.itemCache[section]

        var images = [MenuBarItemInfo: CGImage]()
        let backingScaleFactor = screen.backingScaleFactor
        let displayBounds = CGDisplayBounds(screen.displayID)
        let option: CGWindowImageOption = [.boundsIgnoreFraming, .bestResolution]
        let defaultItemThickness = NSStatusBar.system.thickness * backingScaleFactor

        var itemInfos = [CGWindowID: MenuBarItemInfo]()
        var itemFrames = [CGWindowID: CGRect]()
        var windowIDs = [CGWindowID]()
        var frame = CGRect.null

        for item in items {
            let windowID = item.windowID
            guard
                // Use the most up-to-date window frame.
                let itemFrame = Bridging.getWindowFrame(for: windowID),
                itemFrame.minY == displayBounds.minY
            else {
                continue
            }
            itemInfos[windowID] = item.info
            itemFrames[windowID] = itemFrame
            windowIDs.append(windowID)
            frame = frame.union(itemFrame)
        }

        guard !windowIDs.isEmpty else {
            return [:]
        }

        let composite: CGImage?
        if
            let compositeImage = ScreenCapture.captureWindows(windowIDs, option: option),
            CGFloat(compositeImage.width) == frame.width * backingScaleFactor
        {
            composite = compositeImage
        } else {
            composite = nil
        }

        for windowID in windowIDs {
            guard
                let itemInfo = itemInfos[windowID],
                let itemFrame = itemFrames[windowID]
            else {
                continue
            }

            let compositeRect = CGRect(
                x: (itemFrame.origin.x - frame.origin.x) * backingScaleFactor,
                y: (itemFrame.origin.y - frame.origin.y) * backingScaleFactor,
                width: itemFrame.width * backingScaleFactor,
                height: itemFrame.height * backingScaleFactor
            )

            if let itemImage = composite?.cropping(to: compositeRect), !itemImage.isTransparent() {
                images[itemInfo] = itemImage
                continue
            }

            // Reject fully transparent crops and retry only affected items individually,
            // preserving any previous valid image on failure.
            let individualRect = CGRect(
                x: 0,
                y: (compositeRect.height - defaultItemThickness) / 2,
                width: compositeRect.width,
                height: defaultItemThickness
            )

            if
                let itemImage = ScreenCapture.captureWindow(windowID, option: option),
                let croppedImage = itemImage.cropping(to: individualRect),
                !croppedImage.isTransparent()
            {
                images[itemInfo] = croppedImage
            }
        }

        return images
    }

    @MainActor
    private func updateImages(
        for itemCache: MenuBarItemManager.ItemCache,
        adding newImages: [MenuBarItemInfo: CGImage] = [:]
    ) {
        let currentItemInfos = Set(itemCache.allItems.map(\.info))
        var currentImages = images.filter { currentItemInfos.contains($0.key) }
        let currentCaptures = newImages.filter { currentItemInfos.contains($0.key) }
        guard currentImages.count != images.count || !currentCaptures.isEmpty else {
            return
        }
        currentImages.merge(currentCaptures) { _, new in new }
        images = currentImages
    }

    @MainActor
    private func updateCacheFromTimer() async {
        guard
            let presentationStart,
            ProcessInfo.processInfo.systemUptime - presentationStart < Self.liveRefreshWindow
        else {
            return
        }
        guard ScreenCapture.cachedCheckPermissions() else {
            return
        }
        await updateCache()
    }

    /// Updates the cache for the given sections, without checking whether caching is necessary.
    func updateCacheWithoutChecks(sections: [MenuBarSection.Name]) async {
        guard let appState else {
            return
        }
        // Status bar item windows on the active space always reside on NSScreen.main.
        let hostScreen: NSScreen? = await MainActor.run {
            NSScreen.main
        }
        guard let screen = hostScreen else {
            return
        }

        var newImages = [MenuBarItemInfo: CGImage]()

        for section in sections {
            guard await !appState.itemManager.itemCache[section].isEmpty else {
                continue
            }
            let sectionImages = await createImages(for: section, screen: screen)
            guard !sectionImages.isEmpty else {
                Logger.imageCache.warning("Update image cache failed for \(section.logString)")
                continue
            }
            newImages.merge(sectionImages) { (_, new) in new }
        }

        let capturedMenuBarHeight = screen.getMenuBarHeight()

        await MainActor.run { [newImages] in
            self.screen = screen
            self.menuBarHeight = capturedMenuBarHeight
            updateImages(for: appState.itemManager.itemCache, adding: newImages)
        }
    }

    /// Updates the cache for the given sections, if necessary.
    func updateCache(sections: [MenuBarSection.Name]) async {
        guard let appState else {
            return
        }

        let isIceBarPresented = await appState.navigationState.isIceBarPresented
        let isSearchPresented = await appState.navigationState.isSearchPresented

        if !isIceBarPresented && !isSearchPresented {
            guard await appState.navigationState.isAppFrontmost else {
                logSkippingCache(reason: "Ice Bar not visible, app not frontmost")
                return
            }
            guard await appState.navigationState.isSettingsPresented else {
                logSkippingCache(reason: "Ice Bar not visible, Settings not visible")
                return
            }
            guard case .menuBarLayout = await appState.navigationState.settingsNavigationIdentifier else {
                logSkippingCache(reason: "Ice Bar not visible, Settings visible but not on Menu Bar Layout")
                return
            }
        }

        guard await !appState.itemManager.isMovingItem else {
            logSkippingCache(reason: "an item is currently being moved")
            return
        }

        guard await !appState.itemManager.itemHasRecentlyMoved else {
            logSkippingCache(reason: "an item was recently moved")
            return
        }

        await updateCacheWithoutChecks(sections: sections)
    }

    /// Updates the cache for all sections, if necessary.
    func updateCache() async {
        guard let appState else {
            return
        }

        let isIceBarPresented = await appState.navigationState.isIceBarPresented
        let isSearchPresented = await appState.navigationState.isSearchPresented
        let isSettingsPresented = await appState.navigationState.isSettingsPresented

        var sectionsNeedingDisplay = [MenuBarSection.Name]()
        if isSettingsPresented || isSearchPresented {
            sectionsNeedingDisplay = MenuBarSection.Name.allCases
        } else if
            isIceBarPresented,
            let section = await appState.menuBarManager.iceBarPanel.currentSection
        {
            sectionsNeedingDisplay.append(section)
            if section == .hidden {
                let hasOccludedVisible = await MainActor.run {
                    appState.menuBarManager.iceBarPanel.refreshOccludedVisibleItemsIfNeeded()
                    return !appState.menuBarManager.iceBarPanel.occludedVisibleItems.isEmpty
                }
                if hasOccludedVisible {
                    sectionsNeedingDisplay.append(.visible)
                }
            }
        }

        await updateCache(sections: sectionsNeedingDisplay)
    }
}

// MARK: - Logger

private extension Logger {
    static let imageCache = Logger(category: "MenuBarItemImageCache")
}
