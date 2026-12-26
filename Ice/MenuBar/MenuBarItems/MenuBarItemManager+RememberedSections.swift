//
//  MenuBarItemManager+RememberedSections.swift
//  Ice
//

import Cocoa

// MARK: - Remembered Sections

extension MenuBarItemManager {
    private func sectionDestination(
        for section: MenuBarSection.Name,
        hiddenControlItem: MenuBarItem,
        alwaysHiddenControlItem: MenuBarItem?
    ) -> MoveDestination? {
        switch section {
        case .visible:
            .rightOfItem(hiddenControlItem)
        case .hidden:
            .leftOfItem(hiddenControlItem)
        case .alwaysHidden:
            alwaysHiddenControlItem.map { .leftOfItem($0) }
        }
    }

    private func currentSection(
        for item: MenuBarItem,
        hiddenControlItem: MenuBarItem,
        alwaysHiddenControlItem: MenuBarItem?
    ) -> MenuBarSection.Name? {
        let predicates = Predicates.sectionPredicates(
            hiddenControlItem: hiddenControlItem,
            alwaysHiddenControlItem: alwaysHiddenControlItem
        )
        if predicates.isInVisibleSection(item) {
            return .visible
        }
        if predicates.isInHiddenSection(item) {
            return .hidden
        }
        if predicates.isInAlwaysHiddenSection(item) {
            return .alwaysHidden
        }
        return nil
    }

    private func sectionPreferenceKey(for item: MenuBarItem) -> String? {
        guard
            item.info.namespace != .null,
            !item.info.isSpecial,
            item.isMovable,
            item.canBeHidden,
            item.owningApplication != .current
        else {
            return nil
        }
        return item.info.description
    }

    private func storeRememberedSections() {
        Defaults.set(rememberedSections.mapValues(\.rawValue), forKey: .menuBarItemSections)
    }

    private func rememberSection(
        of item: MenuBarItem,
        section: MenuBarSection.Name,
        among items: [MenuBarItem]
    ) {
        guard
            let key = sectionPreferenceKey(for: item),
            items.lazy.filter({ self.sectionPreferenceKey(for: $0) == key }).prefix(2).count == 1
        else {
            return
        }
        rememberedSections[key] = section
        checkedSectionWindows[key] = item.windowID
        storeRememberedSections()
    }

    /// Restores saved section placements for recreated menu bar item windows.
    func restoreRememberedSections(
        hiddenControlItem: MenuBarItem,
        alwaysHiddenControlItem: MenuBarItem?,
        otherItems: [MenuBarItem]
    ) async -> Bool {
        guard !isPerformingSectionMove else {
            return false
        }
        isPerformingSectionMove = true
        defer {
            isPerformingSectionMove = false
        }

        let liveWindowIDs = Set(Bridging.getWindowList(option: .menuBarItems))
        checkedSectionWindows = checkedSectionWindows.filter { liveWindowIDs.contains($0.value) }

        var latestHidden = hiddenControlItem
        var latestAlwaysHidden = alwaysHiddenControlItem

        let candidates = Dictionary(grouping: otherItems.filter { sectionPreferenceKey(for: $0) != nil }) {
            $0.info.description
        }

        var savedNewSections = false
        var attemptedMove = false

        for (key, itemsWithKey) in candidates {
            guard !Task.isCancelled, draggedSectionItem == nil, !isFinishingSectionDrag else {
                cachedItemWindowIDs.removeAll()
                break
            }
            guard
                itemsWithKey.count == 1,
                let item = itemsWithKey.first,
                checkedSectionWindows[key] != item.windowID,
                !tempShownItemContexts.contains(where: { $0.info == item.info }),
                let current = currentSection(
                    for: item,
                    hiddenControlItem: latestHidden,
                    alwaysHiddenControlItem: latestAlwaysHidden
                )
            else {
                continue
            }

            guard let saved = rememberedSections[key] else {
                rememberedSections[key] = current
                checkedSectionWindows[key] = item.windowID
                savedNewSections = true
                continue
            }

            if saved == current {
                checkedSectionWindows[key] = item.windowID
                continue
            }

            guard
                let destination = sectionDestination(
                    for: saved,
                    hiddenControlItem: latestHidden,
                    alwaysHiddenControlItem: latestAlwaysHidden
                )
            else {
                continue
            }

            guard
                appState?.menuBarManager.isMenuBarHiddenBySystemUserDefaults == false,
                !isMouseButtonDown,
                !mouseHasRecentlyMoved
            else {
                cachedItemWindowIDs.removeAll()
                break
            }

            do {
                attemptedMove = true
                try await slowMove(item: item, to: destination)

                if let refreshedHidden = MenuBarItem(windowID: latestHidden.windowID) {
                    latestHidden = refreshedHidden
                }
                if
                    let existingAlwaysHidden = latestAlwaysHidden,
                    let refreshedAlwaysHidden = MenuBarItem(windowID: existingAlwaysHidden.windowID)
                {
                    latestAlwaysHidden = refreshedAlwaysHidden
                }

                if
                    let refreshedItem = MenuBarItem(windowID: item.windowID),
                    currentSection(
                        for: refreshedItem,
                        hiddenControlItem: latestHidden,
                        alwaysHiddenControlItem: latestAlwaysHidden
                    ) == saved
                {
                    checkedSectionWindows[key] = item.windowID
                } else {
                    cachedItemWindowIDs.removeAll()
                }
            } catch {
                Logger.itemManager.warning("Could not restore \(item.logString) to \(saved.logString): \(error)")
                cachedItemWindowIDs.removeAll()
            }
        }

        if savedNewSections {
            storeRememberedSections()
        }
        return attemptedMove
    }

    /// Moves a menu bar item on behalf of a deliberate user drag in the Layout Bar
    /// and persists its new target section once confirmed.
    func moveUserItem(
        _ item: MenuBarItem,
        to destination: MoveDestination,
        in targetSection: MenuBarSection.Name
    ) async throws {
        isPerformingSectionMove = true
        defer {
            isPerformingSectionMove = false
        }

        let originalSection = itemCache.section(for: item)
        try await slowMove(item: item, to: destination)

        var items = MenuBarItem.getMenuBarItems(onScreenOnly: false, activeSpaceOnly: true)
        let hiddenControl = items.firstIndex(matching: .hiddenControlItem).map { items.remove(at: $0) }
        let alwaysHiddenControl = items.firstIndex(matching: .alwaysHiddenControlItem).map { items.remove(at: $0) }

        guard
            let hiddenControl,
            var current = items.first(where: { $0.windowID == item.windowID })
        else {
            throw EventError(code: .couldNotComplete, item: item)
        }

        if
            currentSection(for: current, hiddenControlItem: hiddenControl, alwaysHiddenControlItem: alwaysHiddenControl) != targetSection,
            originalSection != targetSection,
            let dividerDestination = sectionDestination(
                for: targetSection,
                hiddenControlItem: hiddenControl,
                alwaysHiddenControlItem: alwaysHiddenControl
            ),
            getTargetItem(for: dividerDestination).windowID != getTargetItem(for: destination).windowID
        {
            try await slowMove(item: current, to: dividerDestination)
            items = MenuBarItem.getMenuBarItems(onScreenOnly: false, activeSpaceOnly: true)
            if let updated = items.first(where: { $0.windowID == item.windowID }) {
                current = updated
            }
        }

        let finalHidden = MenuBarItem(windowID: hiddenControl.windowID) ?? hiddenControl
        let finalAlwaysHidden = alwaysHiddenControl.flatMap { MenuBarItem(windowID: $0.windowID) ?? $0 }

        guard currentSection(for: current, hiddenControlItem: finalHidden, alwaysHiddenControlItem: finalAlwaysHidden) == targetSection else {
            throw EventError(code: .couldNotComplete, item: item)
        }

        removeTempShownItemFromCache(with: item.info)
        rememberSection(of: current, section: targetSection, among: items)
        cachedItemWindowIDs.removeAll()
        appState?.menuBarManager.notchOverflowPanel.scheduleRefresh()
    }

    /// Records the initial item and section when the user begins Command+dragging in the menu bar.
    func beginSectionDrag(at point: CGPoint) {
        guard
            let item = itemCache.managedItems.first(where: {
                (Bridging.getWindowFrame(for: $0.windowID) ?? $0.frame).contains(point)
            }),
            let section = itemCache.section(for: item)
        else {
            return
        }
        draggedSectionItem = (item, section)
    }

    /// Finalizes a user Command+drag in the menu bar and updates the item's remembered section if changed.
    func endSectionDrag(didDrag: Bool) {
        guard let drag = draggedSectionItem else {
            return
        }
        draggedSectionItem = nil
        guard didDrag else {
            return
        }
        isFinishingSectionDrag = true
        Task {
            defer {
                isFinishingSectionDrag = false
            }
            try? await Task.sleep(for: .milliseconds(150))
            var items = MenuBarItem.getMenuBarItems(onScreenOnly: false, activeSpaceOnly: true)
            let hiddenControl = items.firstIndex(matching: .hiddenControlItem).map { items.remove(at: $0) }
            let alwaysHiddenControl = items.firstIndex(matching: .alwaysHiddenControlItem).map { items.remove(at: $0) }
            guard
                let hiddenControl,
                let current = items.first(where: { $0.windowID == drag.item.windowID })
            else {
                return
            }
            if
                let newSection = currentSection(
                    for: current,
                    hiddenControlItem: hiddenControl,
                    alwaysHiddenControlItem: alwaysHiddenControl
                ),
                newSection != drag.section
            {
                removeTempShownItemFromCache(with: current.info)
                rememberSection(of: current, section: newSection, among: items)
            }
            cachedItemWindowIDs.removeAll()
            await cacheItemsIfNeeded()
            appState?.menuBarManager.notchOverflowPanel.scheduleRefresh()
        }
    }
}
