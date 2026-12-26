//
//  MenuBarOverlayPanelContentView.swift
//  Ice
//

import Cocoa
import Combine

final class MenuBarOverlayPanelContentView: NSView {
    @Published private var fullConfiguration: MenuBarAppearanceConfigurationV2 = .defaultConfiguration

    @Published private var previewConfiguration: MenuBarAppearancePartialConfiguration?

    private var cancellables = Set<AnyCancellable>()

    private var overlayPanel: MenuBarOverlayPanel? {
        window as? MenuBarOverlayPanel
    }

    private var configuration: MenuBarAppearancePartialConfiguration {
        previewConfiguration ?? fullConfiguration.current
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureCancellables()
    }

    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        if let overlayPanel {
            if let appState = overlayPanel.appState {
                appState.appearanceManager.$configuration
                    .removeDuplicates()
                    .assign(to: &$fullConfiguration)

                appState.appearanceManager.$previewConfiguration
                    .removeDuplicates()
                    .assign(to: &$previewConfiguration)

                for section in appState.menuBarManager.sections {
                    section.controlItem.$windowFrame
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] _ in
                            self?.needsDisplay = true
                        }
                        .store(in: &c)

                    section.controlItem.$isVisible
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] _ in
                            self?.needsDisplay = true
                        }
                        .store(in: &c)
                }
            }

            overlayPanel.$isDraggingMenuBarItem
                .removeDuplicates()
                .sink { [weak self] isDragging in
                    if isDragging {
                        self?.animator().alphaValue = 0
                    } else {
                        self?.animator().alphaValue = 1
                    }
                }
                .store(in: &c)

            overlayPanel.$applicationMenuFrame
                .sink { [weak self] _ in
                    self?.needsDisplay = true
                }
                .store(in: &c)

            overlayPanel.$desktopWallpaper
                .sink { [weak self] _ in
                    self?.needsDisplay = true
                }
                .store(in: &c)

            overlayPanel.$renderMode
                .removeDuplicates()
                .sink { [weak self] _ in
                    self?.needsDisplay = true
                }
                .store(in: &c)
        }

        $fullConfiguration.mapToVoid()
            .merge(with: $previewConfiguration.mapToVoid())
            .sink { [weak self] _ in
                self?.needsDisplay = true
            }
            .store(in: &c)

        cancellables = c
    }

    private func shapePath(
        in rect: CGRect,
        leadingEndCap: MenuBarEndCap,
        trailingEndCap: MenuBarEndCap,
        screen: NSScreen
    ) -> NSBezierPath {
        let insetRect: CGRect = if !screen.hasNotch {
            switch (leadingEndCap, trailingEndCap) {
            case (.square, .square):
                CGRect(x: rect.origin.x, y: rect.origin.y + 1, width: rect.width, height: rect.height - 2)
            case (.square, .round):
                CGRect(x: rect.origin.x, y: rect.origin.y + 1, width: rect.width - 1, height: rect.height - 2)
            case (.round, .square):
                CGRect(x: rect.origin.x + 1, y: rect.origin.y + 1, width: rect.width - 1, height: rect.height - 2)
            case (.round, .round):
                CGRect(x: rect.origin.x + 1, y: rect.origin.y + 1, width: rect.width - 2, height: rect.height - 2)
            }
        } else {
            rect
        }

        let shapeBounds = CGRect(
            x: insetRect.minX + insetRect.height / 2,
            y: insetRect.minY,
            width: insetRect.width - insetRect.height,
            height: insetRect.height
        )
        let leadingEndCapBounds = CGRect(
            x: insetRect.minX,
            y: insetRect.minY,
            width: insetRect.height,
            height: insetRect.height
        )
        let trailingEndCapBounds = CGRect(
            x: insetRect.maxX - insetRect.height,
            y: insetRect.minY,
            width: insetRect.height,
            height: insetRect.height
        )

        var path = NSBezierPath(rect: shapeBounds)

        path = switch leadingEndCap {
        case .square: path.union(NSBezierPath(rect: leadingEndCapBounds))
        case .round: path.union(NSBezierPath(ovalIn: leadingEndCapBounds))
        }

        path = switch trailingEndCap {
        case .square: path.union(NSBezierPath(rect: trailingEndCapBounds))
        case .round: path.union(NSBezierPath(ovalIn: trailingEndCapBounds))
        }

        return path
    }

    private func pathForFullShape(
        in rect: CGRect,
        info: MenuBarFullShapeInfo,
        isInset: Bool,
        screen: NSScreen
    ) -> NSBezierPath {
        guard let appearanceManager = overlayPanel?.appState?.appearanceManager else {
            return NSBezierPath()
        }
        var rect = rect
        let shouldInset = isInset && screen.hasNotch
        if shouldInset {
            rect = rect.insetBy(dx: 0, dy: appearanceManager.menuBarInsetAmount)
            if info.leadingEndCap == .round {
                rect.origin.x += appearanceManager.menuBarInsetAmount
                rect.size.width -= appearanceManager.menuBarInsetAmount
            }
            if info.trailingEndCap == .round {
                rect.size.width -= appearanceManager.menuBarInsetAmount
            }
        }
        return shapePath(
            in: rect,
            leadingEndCap: info.leadingEndCap,
            trailingEndCap: info.trailingEndCap,
            screen: screen
        )
    }

    private func pathForSplitShape(
        in rect: CGRect,
        info: MenuBarSplitShapeInfo,
        isInset: Bool,
        screen: NSScreen
    ) -> NSBezierPath {
        guard let appearanceManager = overlayPanel?.appState?.appearanceManager else {
            return NSBezierPath()
        }
        var rect = rect
        let shouldInset = isInset && screen.hasNotch
        if shouldInset {
            rect = rect.insetBy(dx: 0, dy: appearanceManager.menuBarInsetAmount)
            if info.leading.leadingEndCap == .round {
                rect.origin.x += appearanceManager.menuBarInsetAmount
                rect.size.width -= appearanceManager.menuBarInsetAmount
            }
            if info.trailing.trailingEndCap == .round {
                rect.size.width -= appearanceManager.menuBarInsetAmount
            }
        }
        let leadingPathBounds: CGRect = {
            guard
                var maxX = overlayPanel?.applicationMenuFrame?.width,
                maxX > 0
            else {
                return .zero
            }
            if shouldInset {
                maxX += 10
                if info.leading.leadingEndCap == .square {
                    maxX += appearanceManager.menuBarInsetAmount
                }
            } else {
                maxX += 20
            }
            return CGRect(x: rect.minX, y: rect.minY, width: maxX, height: rect.height)
        }()
        let trailingPathBounds: CGRect = {
            let items = MenuBarItem.getMenuBarItems(on: screen.displayID, onScreenOnly: true, activeSpaceOnly: false)
            guard !items.isEmpty else {
                return .zero
            }
            let totalWidth = items.reduce(into: 0) { width, item in
                width += item.frame.width
            }
            var position = rect.maxX - totalWidth
            if shouldInset {
                position += 4
                if info.trailing.trailingEndCap == .square {
                    position -= appearanceManager.menuBarInsetAmount
                }
            } else {
                position -= 7
            }
            return CGRect(x: position, y: rect.minY, width: rect.maxX - position, height: rect.height)
        }()

        if leadingPathBounds == .zero || trailingPathBounds == .zero || leadingPathBounds.intersects(trailingPathBounds) {
            return shapePath(
                in: rect,
                leadingEndCap: info.leading.leadingEndCap,
                trailingEndCap: info.trailing.trailingEndCap,
                screen: screen
            )
        } else {
            let leadingPath = shapePath(
                in: leadingPathBounds,
                leadingEndCap: info.leading.leadingEndCap,
                trailingEndCap: info.leading.trailingEndCap,
                screen: screen
            )
            let trailingPath = shapePath(
                in: trailingPathBounds,
                leadingEndCap: info.trailing.leadingEndCap,
                trailingEndCap: info.trailing.trailingEndCap,
                screen: screen
            )
            let path = NSBezierPath()
            path.append(leadingPath)
            path.append(trailingPath)
            return path
        }
    }

    private func getDrawableBounds() -> CGRect {
        let menuBarHeight = currentMenuBarHeight()
        return CGRect(
            x: bounds.origin.x,
            y: bounds.maxY - menuBarHeight,
            width: bounds.width,
            height: menuBarHeight
        )
    }

    private func currentCornerExtension() -> CGFloat {
        guard let overlayPanel else {
            return 0
        }
        switch overlayPanel.renderMode {
        case .topCornersOnly:
            return bounds.height
        case .backdrop:
            return max(0, bounds.height - currentMenuBarHeight() - 5)
        }
    }

    private func currentMenuBarHeight() -> CGFloat {
        guard let overlayPanel else {
            return 0
        }
        if overlayPanel.renderMode == .topCornersOnly {
            return 0
        }
        return overlayPanel.cachedMenuBarHeight
    }

    private func shouldDrawTopScreenCorners() -> Bool {
        guard
            let appearanceManager = overlayPanel?.appState?.appearanceManager,
            let screen = overlayPanel?.owningScreen
        else {
            return false
        }
        return appearanceManager.hasActiveRoundedTopScreenCorners(for: screen, in: fullConfiguration)
    }

    /// Builds ONLY the left and right top-corner wedges hanging downward from `topY`
    /// without unioning any menu bar rectangle.
    private func topCornerWedgesPath(topY: CGFloat, minX: CGFloat, maxX: CGFloat, radius: CGFloat) -> NSBezierPath {
        let leftWedge = NSBezierPath()
        leftWedge.move(to: CGPoint(x: minX, y: topY))
        leftWedge.line(to: CGPoint(x: minX, y: topY - radius))
        leftWedge.appendArc(
            withCenter: CGPoint(x: minX + radius, y: topY - radius),
            radius: radius,
            startAngle: 180,
            endAngle: 90,
            clockwise: true
        )
        leftWedge.close()

        let rightWedge = NSBezierPath()
        rightWedge.move(to: CGPoint(x: maxX, y: topY))
        rightWedge.line(to: CGPoint(x: maxX, y: topY - radius))
        rightWedge.appendArc(
            withCenter: CGPoint(x: maxX - radius, y: topY - radius),
            radius: radius,
            startAngle: 0,
            endAngle: 90,
            clockwise: false
        )
        rightWedge.close()

        let wedges = NSBezierPath()
        wedges.append(leftWedge)
        wedges.append(rightWedge)
        return wedges
    }

    private func pathForMenuBarWithTopScreenCorners(menuBarRect: CGRect, radius: CGFloat) -> NSBezierPath {
        let wedges = topCornerWedgesPath(
            topY: menuBarRect.minY,
            minX: menuBarRect.minX,
            maxX: menuBarRect.maxX,
            radius: radius
        )
        return NSBezierPath(rect: menuBarRect).union(wedges)
    }

    private func drawTint(in rect: CGRect) {
        switch configuration.appearanceKind {
        case .none:
            return
        case .tint:
            switch configuration.tintKind {
            case .none:
                break
            case .solid:
                if let tintColor = NSColor(cgColor: configuration.tintColor)?.withAlphaComponent(0.2) {
                    tintColor.setFill()
                    rect.fill()
                }
            case .gradient:
                if let tintGradient = configuration.tintGradient.withAlphaComponent(0.2).nsGradient {
                    tintGradient.draw(in: rect, angle: 0)
                }
            }
        case .backdrop:
            switch configuration.tintKind {
            case .none:
                break
            case .solid:
                if let tintColor = NSColor(cgColor: configuration.tintColor) {
                    tintColor.setFill()
                    rect.fill()
                }
            case .gradient:
                if let tintGradient = configuration.tintGradient.nsGradient {
                    tintGradient.draw(in: rect, angle: 0)
                }
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard
            let overlayPanel,
            let context = NSGraphicsContext.current
        else {
            return
        }

        let drawableBounds = getDrawableBounds()

        if overlayPanel.renderMode == .topCornersOnly {
            let cornerExt = currentCornerExtension()
            guard shouldDrawTopScreenCorners(), cornerExt > 0 else {
                return
            }
            let wedges = topCornerWedgesPath(
                topY: bounds.maxY,
                minX: bounds.minX,
                maxX: bounds.maxX,
                radius: cornerExt
            )
            if configuration.appearanceKind == .none {
                NSColor.black.setFill()
                wedges.fill()
            } else {
                context.saveGraphicsState()
                wedges.setClip()
                drawTint(in: bounds)
                context.restoreGraphicsState()
            }
            return
        }

        let shapePath = switch fullConfiguration.shapeKind {
        case .none:
            NSBezierPath(rect: drawableBounds)
        case .full:
            pathForFullShape(
                in: drawableBounds,
                info: fullConfiguration.fullShapeInfo,
                isInset: fullConfiguration.isInset,
                screen: overlayPanel.owningScreen
            )
        case .split:
            pathForSplitShape(
                in: drawableBounds,
                info: fullConfiguration.splitShapeInfo,
                isInset: fullConfiguration.isInset,
                screen: overlayPanel.owningScreen
            )
        }

        var hasBorder = false

        switch fullConfiguration.shapeKind {
        case .none:
            let cornerExt = currentCornerExtension()
            let drawCorners = shouldDrawTopScreenCorners() && cornerExt > 0

            if configuration.hasShadow {
                let gradient = NSGradient(
                    colors: [
                        NSColor(white: 0.0, alpha: 0.0),
                        NSColor(white: 0.0, alpha: 0.2),
                    ]
                )
                let shadowBounds = CGRect(
                    x: bounds.minX,
                    y: drawableBounds.minY - 5,
                    width: bounds.width,
                    height: 5
                )
                gradient?.draw(in: shadowBounds, angle: 90)
            }

            if configuration.appearanceKind == .none {
                if drawCorners {
                    // Never fill drawableBounds when appearanceKind == .none;
                    // only draw the two black corner wedges.
                    let wedgeTopY = overlayPanel.owningScreen.hasNotch ? drawableBounds.minY : bounds.maxY
                    let wedges = topCornerWedgesPath(
                        topY: wedgeTopY,
                        minX: bounds.minX,
                        maxX: bounds.maxX,
                        radius: cornerExt
                    )
                    NSColor.black.setFill()
                    wedges.fill()
                }
            } else if drawCorners {
                let combined = pathForMenuBarWithTopScreenCorners(
                    menuBarRect: drawableBounds,
                    radius: cornerExt
                )
                context.saveGraphicsState()
                combined.setClip()
                drawTint(in: combined.bounds)
                context.restoreGraphicsState()
            } else {
                drawTint(in: drawableBounds)
            }

            if configuration.hasBorder {
                let borderBounds = CGRect(
                    x: bounds.minX,
                    y: drawableBounds.minY,
                    width: bounds.width,
                    height: configuration.borderWidth
                )
                NSColor(cgColor: configuration.borderColor)?.setFill()
                NSBezierPath(rect: borderBounds).fill()
            }
        case .full, .split:
            if let desktopWallpaper = overlayPanel.desktopWallpaper {
                context.saveGraphicsState()
                defer {
                    context.restoreGraphicsState()
                }

                let invertedClipPath = NSBezierPath(rect: drawableBounds)
                invertedClipPath.append(shapePath.reversed)
                invertedClipPath.setClip()

                context.cgContext.draw(desktopWallpaper, in: drawableBounds)
            }

            if configuration.hasShadow {
                context.saveGraphicsState()
                defer {
                    context.restoreGraphicsState()
                }

                let shadowClipPath = NSBezierPath(rect: bounds)
                shadowClipPath.append(shapePath.reversed)
                shadowClipPath.setClip()

                shapePath.drawShadow(color: .black.withAlphaComponent(0.5), radius: 5)
            }

            if configuration.hasBorder {
                hasBorder = true
            }

            do {
                context.saveGraphicsState()
                defer {
                    context.restoreGraphicsState()
                }

                shapePath.setClip()
                drawTint(in: drawableBounds)
            }

            if
                hasBorder,
                let borderColor = NSColor(cgColor: configuration.borderColor)
            {
                context.saveGraphicsState()
                defer {
                    context.restoreGraphicsState()
                }

                let borderPath = switch fullConfiguration.shapeKind {
                case .none:
                    NSBezierPath(rect: drawableBounds)
                case .full:
                    pathForFullShape(
                        in: drawableBounds,
                        info: fullConfiguration.fullShapeInfo,
                        isInset: fullConfiguration.isInset,
                        screen: overlayPanel.owningScreen
                    )
                case .split:
                    pathForSplitShape(
                        in: drawableBounds,
                        info: fullConfiguration.splitShapeInfo,
                        isInset: fullConfiguration.isInset,
                        screen: overlayPanel.owningScreen
                    )
                }

                borderPath.lineWidth = configuration.borderWidth * 2
                borderPath.setClip()

                borderColor.setStroke()
                borderPath.stroke()
            }
        }
    }
}
