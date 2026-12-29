//
//  MenuBarAutoExpander.swift
//  Ice
//

import Cocoa
import Combine
import OSLog

/// Automatically expands the hidden menu bar section when the active display
/// width meets or exceeds the configured threshold, and collapses it again
/// when returning to a narrower display or disabling the setting.
@MainActor
final class MenuBarAutoExpander: ObservableObject {
    private weak var appState: AppState?

    private var cancellables = Set<AnyCancellable>()

    private let logger = Logger(category: "MenuBarAutoExpander")

    /// Tracks whether the hidden section is currently expanded by auto-expansion,
    /// so returning to a narrower screen never collapses a user-triggered expansion.
    private var isAutoExpanded = false

    func performSetup(with appState: AppState) {
        self.appState = appState
        configureCancellables()
        evaluate()
    }

    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        guard let appState else {
            return
        }

        let advanced = appState.settings.advanced

        Publishers.Merge5(
            NotificationCenter.default
                .publisher(for: NSApplication.didChangeScreenParametersNotification)
                .map { _ in () },
            NSWorkspace.shared.notificationCenter
                .publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
                .map { _ in () },
            NSWorkspace.shared
                .publisher(for: \.frontmostApplication)
                .map { _ in () },
            advanced.$showHiddenSectionWhenWidthGreaterThanEnabled
                .removeDuplicates()
                .map { _ in () },
            advanced.$showHiddenSectionWhenWidthGreaterThan
                .removeDuplicates()
                .map { _ in () }
        )
        .debounce(for: 0.25, scheduler: DispatchQueue.main)
        .sink { [weak self] in
            self?.evaluate()
        }
        .store(in: &c)

        cancellables = c
    }

    private func evaluate() {
        guard
            let appState,
            let hiddenSection = appState.menuBarManager.section(withName: .hidden)
        else {
            return
        }

        let advanced = appState.settings.advanced

        guard advanced.showHiddenSectionWhenWidthGreaterThanEnabled else {
            if isAutoExpanded {
                isAutoExpanded = false
                hiddenSection.hide()
                appState.menuBarManager.syncNativeVisibility()
            }
            return
        }

        guard let mainScreen = NSScreen.main else {
            return
        }

        let meetsThreshold = mainScreen.frame.width >= advanced.showHiddenSectionWhenWidthGreaterThan

        if meetsThreshold {
            if hiddenSection.isHidden || hiddenSection.controlItem.state == .hideSection || appState.menuBarManager.iceBarPanel.isVisible {
                isAutoExpanded = true
                logger.info("Auto-expanding hidden section (width \(mainScreen.frame.width) >= \(advanced.showHiddenSectionWhenWidthGreaterThan))")
                appState.menuBarManager.iceBarPanel.close()
                hiddenSection.show()
                appState.menuBarManager.syncNativeVisibility()
            }
        } else if isAutoExpanded {
            isAutoExpanded = false
            logger.info("Collapsing auto-expanded hidden section (width \(mainScreen.frame.width) < \(advanced.showHiddenSectionWhenWidthGreaterThan))")
            hiddenSection.hide()
            appState.menuBarManager.syncNativeVisibility()
        }
    }
}
