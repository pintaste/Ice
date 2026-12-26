//
//  MenuBarAutoExpander.swift
//  Ice
//

import Cocoa
import Combine

/// Automatically expands the hidden menu bar section when the active display
/// width meets or exceeds the configured threshold, and collapses it again
/// when returning to a narrower display or disabling the setting.
@MainActor
final class MenuBarAutoExpander: ObservableObject {
    private weak var appState: AppState?

    private var cancellables = Set<AnyCancellable>()

    /// Tracks whether the hidden section is currently expanded by auto-expansion,
    /// so returning to a narrower screen never collapses a user-triggered expansion.
    private var isAutoExpanded = false

    init(appState: AppState) {
        self.appState = appState
    }

    func performSetup() {
        configureCancellables()
        evaluate()
    }

    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        guard let appState else {
            return
        }

        let advanced = appState.settingsManager.advancedSettingsManager

        Publishers.Merge5(
            NotificationCenter.default
                .publisher(for: NSApplication.didChangeScreenParametersNotification)
                .mapToVoid(),
            NSWorkspace.shared.notificationCenter
                .publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
                .mapToVoid(),
            NSWorkspace.shared
                .publisher(for: \.frontmostApplication)
                .mapToVoid(),
            advanced.$showHiddenSectionWhenWidthGreaterThanEnabled
                .removeDuplicates()
                .mapToVoid(),
            advanced.$showHiddenSectionWhenWidthGreaterThan
                .removeDuplicates()
                .mapToVoid()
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

        let advanced = appState.settingsManager.advancedSettingsManager

        guard advanced.showHiddenSectionWhenWidthGreaterThanEnabled else {
            if isAutoExpanded {
                isAutoExpanded = false
                hiddenSection.hide()
            }
            return
        }

        guard let mainScreen = NSScreen.main else {
            return
        }

        let meetsThreshold = mainScreen.frame.width >= advanced.showHiddenSectionWhenWidthGreaterThan

        if meetsThreshold {
            if hiddenSection.isHidden || hiddenSection.controlItem.state == .hideItems {
                isAutoExpanded = true
                Logger.autoExpander.info("Auto-expanding hidden section (width \(mainScreen.frame.width) >= \(advanced.showHiddenSectionWhenWidthGreaterThan))")
                appState.menuBarManager.iceBarPanel.close()
                hiddenSection.show()
            }
        } else if isAutoExpanded {
            isAutoExpanded = false
            Logger.autoExpander.info("Collapsing auto-expanded hidden section (width \(mainScreen.frame.width) < \(advanced.showHiddenSectionWhenWidthGreaterThan))")
            hiddenSection.hide()
        }
    }
}

// MARK: - Logger

private extension Logger {
    static let autoExpander = Logger(category: "MenuBarAutoExpander")
}
