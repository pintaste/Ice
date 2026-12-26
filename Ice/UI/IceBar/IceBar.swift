//
//  IceBar.swift
//  Ice
//

import Combine
import SwiftUI

// MARK: - IceBarState

@MainActor
private final class IceBarState: ObservableObject {
    @Published var occludedVisibleItems = [MenuBarItem]()
}

// MARK: - IceBarPanel

final class IceBarPanel: NSPanel {
    private weak var appState: AppState?

    private(set) var currentSection: MenuBarSection.Name?

    private(set) weak var targetScreen: NSScreen?

    private let barState = IceBarState()

    private lazy var colorManager = IceBarColorManager(iceBarPanel: self)

    private var cancellables = Set<AnyCancellable>()

    var occludedVisibleItems: [MenuBarItem] {
        barState.occludedVisibleItems
    }

    init(appState: AppState) {
        super.init(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )
        self.appState = appState
        self.title = "Ice Bar"
        self.titlebarAppearsTransparent = true
        self.isMovableByWindowBackground = true
        self.allowsToolTipsWhenApplicationIsInactive = true
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.canHide = false
        self.animationBehavior = .none
        self.backgroundColor = .clear
        self.hasShadow = false
        self.level = .mainMenu + 1
        self.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .moveToActiveSpace]
    }

    func performSetup() {
        configureCancellables()
    }

    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        // Close the panel when the active space changes, or when the screen parameters change.
        Publishers.Merge(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification),
            NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
        )
        .sink { [weak self] _ in
            self?.close()
        }
        .store(in: &c)

        if
            let section = appState?.menuBarManager.section(withName: .hidden),
            let window = section.controlItem.window
        {
            window.publisher(for: \.frame)
                .debounce(for: 0.1, scheduler: DispatchQueue.main)
                .sink { [weak self, weak window] _ in
                    guard
                        let self,
                        let appState,
                        // Only continue if the menu bar is automatically hidden, as Ice
                        // can't currently display its menu bar items.
                        appState.menuBarManager.isMenuBarHiddenBySystemUserDefaults,
                        let window,
                        window.windowNumber > 0,
                        let info = WindowInfo(windowID: CGWindowID(window.windowNumber)),
                        // Window being offscreen means the menu bar is currently hidden.
                        // Close the bar, as things will start to look weird if we don't.
                        !info.isOnScreen
                    else {
                        return
                    }
                    close()
                }
                .store(in: &c)
        }

        // Update the panel's origin whenever its size changes.
        publisher(for: \.frame)
            .map(\.size)
            .removeDuplicates()
            .sink { [weak self] _ in
                guard
                    let self,
                    let screen = targetScreen ?? self.screen
                else {
                    return
                }
                updateOrigin(for: screen)
            }
            .store(in: &c)

        appState?.itemManager.$itemCache
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshOccludedVisibleItemsIfNeeded()
            }
            .store(in: &c)

        cancellables = c
    }

    func refreshOccludedVisibleItemsIfNeeded() {
        guard
            let appState,
            currentSection == .hidden,
            let hostScreen = NSScreen.main
        else {
            if !barState.occludedVisibleItems.isEmpty {
                barState.occludedVisibleItems = []
            }
            return
        }
        let updated = appState.itemManager.occludedVisibleItems(on: hostScreen)
        if barState.occludedVisibleItems != updated {
            barState.occludedVisibleItems = updated
        }
    }

    private func updateOrigin(for screen: NSScreen) {
        guard let appState else {
            return
        }

        func getOrigin(for iceBarLocation: IceBarLocation) -> CGPoint {
            let menuBarHeight = screen.getMenuBarHeight() ?? 0
            let originY = ((screen.frame.maxY - 1) - menuBarHeight) - frame.height

            var originForRightOfScreen: CGPoint {
                CGPoint(x: screen.frame.maxX - frame.width, y: originY)
            }

            switch iceBarLocation {
            case .dynamic:
                if appState.eventManager.isMouseInsideEmptyMenuBarSpace {
                    return getOrigin(for: .mousePointer)
                }
                return getOrigin(for: .iceIcon)
            case .mousePointer:
                guard let location = MouseCursor.locationAppKit else {
                    return getOrigin(for: .iceIcon)
                }

                let lowerBound = screen.frame.minX
                let upperBound = screen.frame.maxX - frame.width

                guard lowerBound <= upperBound else {
                    return originForRightOfScreen
                }

                return CGPoint(x: (location.x - frame.width / 2).clamped(to: lowerBound...upperBound), y: originY)
            case .iceIcon:
                let lowerBound = screen.frame.minX
                let upperBound = screen.frame.maxX - frame.width

                guard lowerBound <= upperBound else {
                    return originForRightOfScreen
                }

                let appMenuMaxX = appState.menuBarManager
                    .getApplicationMenuFrame(for: screen.displayID)?
                    .maxX

                if
                    let section = appState.menuBarManager.section(withName: .visible),
                    section.controlItem.isAddedToMenuBar,
                    let windowID = section.controlItem.windowID,
                    let iceItem = MenuBarItem(windowID: windowID),
                    !screen.isMenuBarItemOccluded(iceItem, applicationMenuMaxX: appMenuMaxX)
                {
                    return CGPoint(
                        x: (iceItem.frame.midX - frame.width / 2).clamped(to: lowerBound...upperBound),
                        y: originY
                    )
                }

                let unoccludedItems = MenuBarItem.getMenuBarItems(
                    on: screen.displayID,
                    onScreenOnly: true,
                    activeSpaceOnly: true
                ).filter {
                    !screen.isMenuBarItemOccluded($0, applicationMenuMaxX: appMenuMaxX)
                }

                if let anchorItem = unoccludedItems.min(by: { $0.frame.minX < $1.frame.minX }) {
                    return CGPoint(
                        x: (anchorItem.frame.midX - frame.width / 2).clamped(to: lowerBound...upperBound),
                        y: originY
                    )
                }

                return originForRightOfScreen
            }
        }

        setFrameOrigin(getOrigin(for: appState.settingsManager.generalSettingsManager.iceBarLocation))
    }

    func show(section: MenuBarSection.Name, on screen: NSScreen) async {
        guard let appState else {
            return
        }

        // Important that we set the navigation state and current section before updating the cache.
        appState.navigationState.isIceBarPresented = true
        currentSection = section
        targetScreen = screen

        await appState.itemManager.cacheItemsIfNeeded()
        refreshOccludedVisibleItemsIfNeeded()

        if ScreenCapture.cachedCheckPermissions() {
            await appState.imageCache.updateCache()
        }

        contentView = IceBarHostingView(
            appState: appState,
            barState: barState,
            colorManager: colorManager,
            screen: screen,
            section: section
        ) { [weak self] in
            self?.close()
        }

        updateOrigin(for: screen)

        // Color manager must be updated after updating the panel's origin, but before it is shown.
        //
        // Color manager handles frame changes automatically, but does so on the main queue, so we
        // need to update manually once before showing the panel to prevent the color from flashing.
        colorManager.updateAllProperties(with: frame, screen: screen)

        orderFrontRegardless()
    }

    override func close() {
        super.close()
        contentView = nil
        currentSection = nil
        targetScreen = nil
        barState.occludedVisibleItems = []
        appState?.navigationState.isIceBarPresented = false
    }
}

// MARK: - IceBarHostingView

private final class IceBarHostingView: NSHostingView<AnyView> {
    override var safeAreaInsets: NSEdgeInsets {
        NSEdgeInsets()
    }

    init(
        appState: AppState,
        barState: IceBarState,
        colorManager: IceBarColorManager,
        screen: NSScreen,
        section: MenuBarSection.Name,
        closePanel: @escaping () -> Void
    ) {
        super.init(
            rootView: IceBarContentView(screen: screen, section: section, closePanel: closePanel)
                .environmentObject(appState)
                .environmentObject(barState)
                .environmentObject(appState.imageCache)
                .environmentObject(appState.itemManager)
                .environmentObject(appState.menuBarManager)
                .environmentObject(colorManager)
                .environment(\.locale, appState.settingsManager.generalSettingsManager.appLanguage.locale)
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
        return true
    }
}

// MARK: - IceBarFlowLayout

private struct IceBarFlowLayout: Layout {
    struct CacheData {
        struct PlacedItem {
            let index: Int
            let origin: CGPoint
            let size: CGSize
        }

        var size = CGSize.zero
        var items = [PlacedItem]()
    }

    let maxRowWidth: CGFloat
    let rowHeight: CGFloat?
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    private func computeLayout(subviews: Subviews, proposal: ProposedViewSize) -> CacheData {
        guard !subviews.isEmpty else {
            return CacheData()
        }

        let effectiveMaxWidth = max(1, min(proposal.width ?? maxRowWidth, maxRowWidth))

        var placedItems = [CacheData.PlacedItem]()
        placedItems.reserveCapacity(subviews.count)

        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var currentRowHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for (index, subview) in subviews.enumerated() {
            let idealSize = subview.sizeThatFits(.unspecified)
            let itemWidth = idealSize.width
            guard itemWidth > 0 else {
                continue
            }
            let itemHeight = rowHeight ?? idealSize.height

            if currentX > 0 && (currentX + horizontalSpacing + itemWidth) > effectiveMaxWidth {
                currentX = 0
                currentY += currentRowHeight + verticalSpacing
                currentRowHeight = 0
            }

            let originX = currentX
            placedItems.append(
                CacheData.PlacedItem(
                    index: index,
                    origin: CGPoint(x: originX, y: currentY),
                    size: CGSize(width: itemWidth, height: itemHeight)
                )
            )

            currentX += itemWidth + horizontalSpacing
            currentRowHeight = max(currentRowHeight, itemHeight)
            maxUsedWidth = max(maxUsedWidth, originX + itemWidth)
        }

        let totalHeight = currentY + currentRowHeight
        return CacheData(
            size: CGSize(width: maxUsedWidth, height: totalHeight),
            items: placedItems
        )
    }

    func makeCache(subviews: Subviews) -> CacheData {
        CacheData()
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout CacheData
    ) -> CGSize {
        cache = computeLayout(subviews: subviews, proposal: proposal)
        return cache.size
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout CacheData
    ) {
        let layout = computeLayout(subviews: subviews, proposal: proposal)
        cache = layout
        for item in layout.items where subviews.indices.contains(item.index) {
            let point = CGPoint(
                x: bounds.minX + item.origin.x,
                y: bounds.minY + item.origin.y
            )
            subviews[item.index].place(
                at: point,
                anchor: .topLeading,
                proposal: ProposedViewSize(item.size)
            )
        }
    }
}

// MARK: - IceBarContentView

private struct IceBarContentView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var barState: IceBarState
    @EnvironmentObject var colorManager: IceBarColorManager
    @EnvironmentObject var itemManager: MenuBarItemManager
    @EnvironmentObject var imageCache: MenuBarItemImageCache
    @EnvironmentObject var menuBarManager: MenuBarManager
    @State private var frame = CGRect.zero

    let screen: NSScreen
    let section: MenuBarSection.Name
    let closePanel: () -> Void

    private let rowVerticalSpacing: CGFloat = 4

    private var items: [MenuBarItem] {
        let hostScreen = NSScreen.main ?? screen
        let sectionItems = itemManager.itemCache.managedItems(for: section).filter { item in
            !itemManager.isItemTemporarilyVisibleOnScreen(item, on: hostScreen)
        }
        guard section == .hidden, !barState.occludedVisibleItems.isEmpty else {
            return sectionItems
        }
        let existingInfos = Set(sectionItems.map(\.info))
        let uniqueOccluded = barState.occludedVisibleItems.filter {
            !existingInfos.contains($0.info) &&
            !itemManager.isItemTemporarilyVisibleOnScreen($0, on: hostScreen)
        }
        return sectionItems + uniqueOccluded
    }

    private var configuration: MenuBarAppearanceConfigurationV2 {
        appState.appearanceManager.configuration
    }

    private var horizontalPadding: CGFloat {
        configuration.hasRoundedShape ? 7 : 5
    }

    private var verticalPadding: CGFloat {
        screen.hasNotch ? 0 : 2
    }

    private var singleRowHeight: CGFloat? {
        guard let menuBarHeight = imageCache.menuBarHeight ?? screen.getMenuBarHeight() else {
            return nil
        }
        if configuration.shapeKind != .none && configuration.isInset && screen.hasNotch {
            return menuBarHeight - appState.appearanceManager.menuBarInsetAmount * 2
        }
        return menuBarHeight
    }

    private var maxContentWidth: CGFloat {
        let screenWidth = screen.frame.width
        let outerChrome = (horizontalPadding + 5) * 2
        let available = max(200, screenWidth - 24 - outerChrome)
        let preferred = min(max(screenWidth * 0.65, 640), 960)
        return min(available, preferred)
    }

    private var isMultiRow: Bool {
        let scale = (imageCache.screen ?? screen).backingScaleFactor
        guard scale > 0 else {
            return false
        }
        var currentX: CGFloat = 0
        for item in items {
            guard let cgImage = imageCache.images[item.info] else {
                continue
            }
            let itemWidth = CGFloat(cgImage.width) / scale
            guard itemWidth > 0 else {
                continue
            }
            if currentX > 0 && (currentX + itemWidth) > maxContentWidth {
                return true
            }
            currentX += itemWidth
        }
        return false
    }

    private var clipShape: AnyInsettableShape {
        let baseCardHeight = (singleRowHeight ?? 28) + (verticalPadding * 2)
        if configuration.hasRoundedShape {
            if isMultiRow {
                return AnyInsettableShape(
                    RoundedRectangle(cornerRadius: min(baseCardHeight / 2, 14), style: .continuous)
                )
            }
            return AnyInsettableShape(Capsule())
        }
        return AnyInsettableShape(
            RoundedRectangle(cornerRadius: baseCardHeight / 5, style: .continuous)
        )
    }

    private var shadowOpacity: CGFloat {
        configuration.current.hasShadow ? 0.5 : 0.33
    }

    private var hasImageCacheFailed: Bool {
        guard ScreenCapture.cachedCheckPermissions() else {
            return true
        }
        guard !items.isEmpty else {
            return false
        }
        return !items.contains { imageCache.images[$0.info] != nil }
    }

    var body: some View {
        ZStack {
            content
                .frame(minHeight: singleRowHeight)
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .layoutBarStyle(appState: appState, averageColorInfo: colorManager.colorInfo)
                .foregroundStyle(colorManager.colorInfo?.color.brightness ?? 0 > 0.67 ? .black : .white)
                .clipShape(clipShape)
                .shadow(color: .black.opacity(shadowOpacity), radius: 2.5)

            if configuration.current.hasBorder {
                clipShape
                    .inset(by: configuration.current.borderWidth / 2)
                    .stroke(lineWidth: configuration.current.borderWidth)
                    .foregroundStyle(Color(cgColor: configuration.current.borderColor))
            }
        }
        .padding(5)
        .fixedSize()
        .onFrameChange(update: $frame)
    }

    @ViewBuilder
    private var content: some View {
        if !ScreenCapture.cachedCheckPermissions() {
            HStack {
                Text("The Ice Bar requires screen recording permissions.")

                Button {
                    closePanel()
                    appState.navigationState.settingsNavigationIdentifier = .advanced
                    appState.appDelegate?.openSettingsWindow()
                } label: {
                    Text("Open Ice Settings")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.link)
            }
            .padding(.horizontal, 10)
        } else if menuBarManager.isMenuBarHiddenBySystemUserDefaults {
            Text("Ice cannot display menu bar items for automatically hidden menu bars")
                .padding(.horizontal, 10)
        } else if hasImageCacheFailed {
            Text("Unable to display menu bar items")
                .padding(.horizontal, 10)
        } else if items.isEmpty {
            Text("No hidden menu bar items")
                .padding(.horizontal, 10)
        } else {
            IceBarFlowLayout(
                maxRowWidth: maxContentWidth,
                rowHeight: singleRowHeight,
                horizontalSpacing: 0,
                verticalSpacing: rowVerticalSpacing
            ) {
                ForEach(items, id: \.windowID) { item in
                    IceBarItemView(item: item, rowHeight: singleRowHeight, closePanel: closePanel)
                }
            }
        }
    }
}

// MARK: - IceBarItemView

private struct IceBarItemView: View {
    @EnvironmentObject var imageCache: MenuBarItemImageCache
    @EnvironmentObject var itemManager: MenuBarItemManager

    let item: MenuBarItem
    let rowHeight: CGFloat?
    let closePanel: () -> Void

    private var leftClickAction: () -> Void {
        return { [weak itemManager] in
            guard let itemManager else {
                return
            }
            closePanel()
            Task {
                try await Task.sleep(for: .milliseconds(25))
                itemManager.tempShowItem(item, clickWhenFinished: true, mouseButton: .left)
            }
        }
    }

    private var rightClickAction: () -> Void {
        return { [weak itemManager] in
            guard let itemManager else {
                return
            }
            closePanel()
            Task {
                try await Task.sleep(for: .milliseconds(25))
                itemManager.tempShowItem(item, clickWhenFinished: true, mouseButton: .right)
            }
        }
    }

    private var image: NSImage? {
        guard
            let image = imageCache.images[item.info],
            let screen = imageCache.screen
        else {
            return nil
        }
        let size = CGSize(
            width: CGFloat(image.width) / screen.backingScaleFactor,
            height: CGFloat(image.height) / screen.backingScaleFactor
        )
        return NSImage(cgImage: image, size: size)
    }

    var body: some View {
        if let image {
            Image(nsImage: image)
                .frame(height: rowHeight)
                .clipped()
                .contentShape(Rectangle())
                .overlay {
                    IceBarItemClickView(item: item, leftClickAction: leftClickAction, rightClickAction: rightClickAction)
                }
                .accessibilityLabel(item.displayName)
                .accessibilityAction(named: "left click", leftClickAction)
                .accessibilityAction(named: "right click", rightClickAction)
        }
    }
}

// MARK: - IceBarItemClickView

private struct IceBarItemClickView: NSViewRepresentable {
    private final class Represented: NSView {
        let item: MenuBarItem

        let leftClickAction: () -> Void
        let rightClickAction: () -> Void

        private var lastLeftMouseDownDate = Date.now
        private var lastRightMouseDownDate = Date.now

        private var lastLeftMouseDownLocation = CGPoint.zero
        private var lastRightMouseDownLocation = CGPoint.zero

        init(item: MenuBarItem, leftClickAction: @escaping () -> Void, rightClickAction: @escaping () -> Void) {
            self.item = item
            self.leftClickAction = leftClickAction
            self.rightClickAction = rightClickAction
            super.init(frame: .zero)
            self.toolTip = item.displayName
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func absoluteDistance(_ p1: CGPoint, _ p2: CGPoint) -> CGFloat {
            hypot(p1.x - p2.x, p1.y - p2.y).magnitude
        }

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            lastLeftMouseDownDate = .now
            lastLeftMouseDownLocation = NSEvent.mouseLocation
        }

        override func rightMouseDown(with event: NSEvent) {
            super.rightMouseDown(with: event)
            lastRightMouseDownDate = .now
            lastRightMouseDownLocation = NSEvent.mouseLocation
        }

        override func mouseUp(with event: NSEvent) {
            super.mouseUp(with: event)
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

    let leftClickAction: () -> Void
    let rightClickAction: () -> Void

    func makeNSView(context: Context) -> NSView {
        Represented(item: item, leftClickAction: leftClickAction, rightClickAction: rightClickAction)
    }

    func updateNSView(_ nsView: NSView, context: Context) { }
}
