//
//  MacOS27ProtectionIndicatorHider.swift
//  Ice
//
//  Hides macOS 27.3+ System & App Protection Override Live Activity pills and
//  the AXVisualSupportAgent fallback menu bar icon using user-space preferences.
//  Adapted from the MIT-licensed Disbar project (Copyright (c) 2026 Josh Stuible).
//

import Cocoa
import Combine
import Darwin
import Foundation
import notify
import OSLog
import SwiftUI

// MARK: - ProtectionOverridePillMode

/// Controls which apps have their macOS 27.3+ Protection Override Live Activity
/// pill hidden in the menu bar.
enum ProtectionOverridePillMode: Int, CaseIterable, Identifiable {
    case off = 0
    case iceOnly = 1
    case allApps = 2

    var id: Int { rawValue }

    var localized: LocalizedStringKey {
        switch self {
        case .off: "Off"
        case .iceOnly: "Ice Only"
        case .allApps: "All Apps"
        }
    }
}

// MARK: - MacOS27ProtectionIndicatorHider

@available(macOS 27.0, *)
@MainActor
final class MacOS27ProtectionIndicatorHider: ObservableObject {
    @Published private(set) var hasControlCenterAccess = false
    @Published private(set) var hasUniversalAccessWrite = false
    @Published private(set) var statusMessage: String?

    private weak var appState: AppState?
    private var cancellables = Set<AnyCancellable>()
    private var workspaceObservers = [NSObjectProtocol]()
    private var distributedObservers = [NSObjectProtocol]()
    private var eventTapNotifyToken: Int32 = NOTIFY_TOKEN_INVALID
    private var displayInUseObserver: DisplayInUseStateKVOObserver?
    private var lastObservedClientIDs: Set<String>?
    private var scopedResourceURLs = [URL]()
    private var flipTask: Task<Void, Never>?

    private let logger = Logger(category: "MacOS27ProtectionIndicatorHider")
    private let workQueue = DispatchQueue(label: "com.jordanbaird.Ice.ProtectionIndicatorHider", qos: .utility)

    private static let targetBundleID = "com.apple.accessibility.AXVisualSupportAgent"
    private static let statusItemKey = "NSStatusItem VisibleCC Item-0"
    private static let universalAccessDomain = "com.apple.universalaccess"
    private static let hiddenClientsKey = "APIUsageLiveActivityHiddenClients"
    private static let hiddenClientsChangedNotification =
        "com.apple.accessibility.api-usage.live-activity-hidden-clients.changed"

    private static let originalsHiddenClientsKey = "ProtectionIndicator.originalHiddenClients"
    private static let originalVisibleCurrentHostKey = "ProtectionIndicator.originalMenuVisibilityCurrentHost"
    private static let originalVisibleAnyHostKey = "ProtectionIndicator.originalMenuVisibilityAnyHost"
    private static let originalTrackedEntryKey = "ProtectionIndicator.originalTrackedEntry"
    private static let originalDuplicateEntriesKey = "ProtectionIndicator.originalDuplicateEntries"
    private static let controlCenterBookmarkKey = "ProtectionIndicator.bookmark.controlCenter"
    private static let universalAccessBookmarkKey = "ProtectionIndicator.bookmark.universalAccess"

    private static var homeURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    private static var controlCenterFolderURL: URL {
        homeURL.appendingPathComponent(
            "Library/Group Containers/group.com.apple.controlcenter/Library/Preferences",
            isDirectory: true
        )
    }

    private static var controlCenterDomainPath: String {
        homeURL.path + "/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter"
    }

    private static var universalAccessPlistURL: URL {
        homeURL.appendingPathComponent(
            "Library/Preferences/com.apple.universalaccess.plist",
            isDirectory: false
        )
    }

    // MARK: Private libAccessibility symbols

    private typealias SetHiddenFn = @convention(c) (CFString, Bool) -> Bool

    private static let setLiveActivityHiddenSymbol: SetHiddenFn? = {
        guard
            let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY),
            let symbol = dlsym(handle, "_AXAPIUsageSetLiveActivityHiddenForClient")
        else {
            return nil
        }
        return unsafeBitCast(symbol, to: SetHiddenFn.self)
    }()

    // MARK: Setup & Lifecycle

    func performSetup(with appState: AppState) {
        self.appState = appState
        restoreSecurityScopedBookmarks()
        refreshAccessStatus()
        configureCancellables()
        applyCurrentSettings(triggerFlip: true)
    }

    private func configureCancellables() {
        var c = Set<AnyCancellable>()
        guard let advanced = appState?.settings.advanced else { return }

        Publishers.CombineLatest(
            advanced.$protectionOverridePillMode.removeDuplicates(),
            advanced.$hideProtectionOverrideFallbackIcon.removeDuplicates()
        )
        .dropFirst()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _, _ in
            self?.applyCurrentSettings(triggerFlip: true)
        }
        .store(in: &c)

        cancellables = c
    }

    // MARK: Access & Bookmarks

    var needsControlCenterAccess: Bool {
        let advanced = appState?.settings.advanced
        let wantsCC = (advanced?.hideProtectionOverrideFallbackIcon == true) ||
            (advanced?.hideAppsWithoutOverflow == true)
        return wantsCC && !hasControlCenterAccess
    }

    var needsUniversalAccessWrite: Bool {
        appState?.settings.advanced.protectionOverridePillMode != .off && !hasUniversalAccessWrite
    }

    func refreshAccessStatus() {
        let domainPath = Self.controlCenterDomainPath
        workQueue.async { [weak self] in
            let ccReadable = Self.readTrackedArray(domainPath: domainPath) != nil
            let uaWritable = Self.probeUniversalAccessWritable()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasControlCenterAccess = ccReadable
                self.hasUniversalAccessWrite = uaWritable
            }
        }
    }

    private func restoreSecurityScopedBookmarks() {
        for key in [Self.controlCenterBookmarkKey, Self.universalAccessBookmarkKey] {
            guard let data = UserDefaults.standard.data(forKey: key) else { continue }
            var isStale = false
            guard let url = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) else {
                continue
            }
            if url.startAccessingSecurityScopedResource() {
                scopedResourceURLs.append(url)
            }
            if isStale, let refreshed = try? url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                UserDefaults.standard.set(refreshed, forKey: key)
            }
        }
    }

    /// Prompts the user via standard NSOpenPanel to grant scoped access to the
    /// preference file(s) needed by the currently enabled options.
    func requestRequiredFileAccess() {
        guard let advanced = appState?.settings.advanced else { return }
        var grantedAny = false

        if advanced.protectionOverridePillMode != .off && !hasUniversalAccessWrite {
            if requestAccess(
                to: Self.universalAccessPlistURL,
                isDirectory: false,
                bookmarkKey: Self.universalAccessBookmarkKey,
                message: appState?.settings.general.language.localized(
                    "Allow Ice to update com.apple.universalaccess.plist to hide the Protection Override Live Activity pill."
                ) ?? "Allow Ice to update com.apple.universalaccess.plist."
            ) {
                grantedAny = true
            }
        }

        if advanced.hideProtectionOverrideFallbackIcon || advanced.hideAppsWithoutOverflow {
            if !hasControlCenterAccess {
                if requestAccess(
                    to: Self.controlCenterFolderURL,
                    isDirectory: true,
                    bookmarkKey: Self.controlCenterBookmarkKey,
                    message: appState?.settings.general.language.localized(
                        "Allow Ice to access Control Center's Preferences folder to hide the fallback menu bar icon."
                    ) ?? "Allow Ice to access Control Center's Preferences folder."
                ) {
                    grantedAny = true
                }
            }
        }

        if grantedAny {
            refreshAccessStatus()
            applyCurrentSettings(triggerFlip: true)
            appState?.menuBarManager.syncNativeVisibility()
        }
    }

    private func requestAccess(
        to targetURL: URL,
        isDirectory: Bool,
        bookmarkKey: String,
        message: String
    ) -> Bool {
        let target = targetURL.standardizedFileURL
        NSApp.activate()
        if isDirectory {
            let fd = open(target.path, O_RDONLY)
            if fd >= 0 { close(fd) }
        }

        let delegate = ExactTargetPanelDelegate(targetPath: target.path)
        let panel = NSOpenPanel()
        panel.delegate = delegate
        panel.canChooseFiles = !isDirectory
        panel.canChooseDirectories = isDirectory
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.message = message
        panel.prompt = appState?.settings.general.language.localized("Allow") ?? "Allow"
        panel.directoryURL = isDirectory ? target : target.deletingLastPathComponent()

        guard panel.runModal() == .OK, let chosen = panel.url?.standardizedFileURL else {
            return false
        }
        _ = delegate
        guard chosen.path == target.path else {
            statusMessage = appState?.settings.general.language.localized(
                "Please select the pre-opened target file or folder without navigating away."
            )
            return false
        }

        if let data = try? chosen.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(data, forKey: bookmarkKey)
        }
        if chosen.startAccessingSecurityScopedResource() {
            scopedResourceURLs.append(chosen)
        }
        statusMessage = nil
        return true
    }

    // MARK: Applying & Restoring

    func reapplyNow() {
        applyCurrentSettings(triggerFlip: true)
    }

    private func applyCurrentSettings(triggerFlip: Bool) {
        guard let advanced = appState?.settings.advanced else { return }
        let pillMode = advanced.protectionOverridePillMode
        let hideFallback = advanced.hideProtectionOverrideFallbackIcon

        if pillMode == .off && !hideFallback {
            stopWatchers()
        } else {
            startWatchers()
        }

        // 1. Live Activity pill handling
        workQueue.async { [weak self] in
            let pillOK: Bool
            switch pillMode {
            case .off:
                pillOK = Self.restoreLiveActivityClients()
            case .iceOnly:
                _ = Self.restoreLiveActivityClients(except: [Constants.bundleIdentifier])
                pillOK = Self.hideLiveActivity(forClientIDs: [Constants.bundleIdentifier])
            case .allApps:
                var ids = Self.activeProtectionOverrideClientIDs()
                ids.insert(Constants.bundleIdentifier)
                pillOK = Self.hideLiveActivity(forClientIDs: Array(ids))
            }

            let uaWritable = Self.probeUniversalAccessWritable()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasUniversalAccessWrite = uaWritable
                if pillMode != .off && !pillOK {
                    self.statusMessage = self.appState?.settings.general.language.localized(
                        "Grant access to com.apple.universalaccess.plist to hide the Live Activity pill."
                    )
                }
            }
        }

        // 2. Fallback menu bar icon handling
        if hideFallback {
            if triggerFlip {
                scheduleFallbackIconFlip(delay: 0.25)
            }
        } else {
            flipTask?.cancel()
            flipTask = nil
            let domainPath = Self.controlCenterDomainPath
            workQueue.async { [weak self] in
                let restored = Self.restoreFallbackIcon(domainPath: domainPath)
                Task { @MainActor [weak self] in
                    if restored {
                        self?.logger.notice("Restored AXVisualSupportAgent fallback icon preferences")
                    }
                }
            }
        }
    }

    /// Performs the allowed (true) -> disallowed (false) transition that causes
    /// MenuBarAgent to withdraw AXVisualSupportAgent's fallback menu bar icon.
    private func scheduleFallbackIconFlip(delay: TimeInterval) {
        flipTask?.cancel()
        flipTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(Int((delay * 1000).rounded())))
            }
            guard !Task.isCancelled, let self else { return }
            guard self.appState?.settings.advanced.hideProtectionOverrideFallbackIcon == true else { return }

            let domainPath = Self.controlCenterDomainPath
            let result = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                self.workQueue.async {
                    let ok = Self.applyAndFlipFallbackIcon(domainPath: domainPath)
                    continuation.resume(returning: ok)
                }
            }
            guard !Task.isCancelled else { return }
            self.hasControlCenterAccess = result || (Self.readTrackedArray(domainPath: domainPath) != nil)
            if result {
                self.statusMessage = nil
                self.logger.notice("Applied AXVisualSupportAgent fallback icon flip")
            } else if !self.hasControlCenterAccess {
                self.statusMessage = self.appState?.settings.general.language.localized(
                    "Grant access to Control Center's Preferences folder to hide the fallback icon."
                )
            }
        }
    }

    // MARK: Event Watchers (Wake, Unlock, Agent Restart, New Clients)

    private func startWatchers() {
        guard workspaceObservers.isEmpty else { return }
        let wsCenter = NSWorkspace.shared.notificationCenter

        let wakeNames: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in wakeNames {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemTransition(delay: 2.5)
                }
            }
            workspaceObservers.append(obs)
        }

        let launchObs = wsCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let bundleID = app.bundleIdentifier
            else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if bundleID == "com.apple.MenuBarAgent" || bundleID == Self.targetBundleID {
                    self.handleSystemTransition(delay: 3.0)
                } else if self.appState?.settings.advanced.protectionOverridePillMode == .allApps {
                    self.applyCurrentSettings(triggerFlip: false)
                }
            }
        }
        workspaceObservers.append(launchObs)

        let unlockObs = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemTransition(delay: 2.0)
            }
        }
        distributedObservers.append(unlockObs)

        if eventTapNotifyToken == NOTIFY_TOKEN_INVALID {
            var token: Int32 = NOTIFY_TOKEN_INVALID
            let status = notify_register_dispatch(
                "com.apple.coregraphics.eventTapAdded",
                &token,
                .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.appState?.settings.advanced.protectionOverridePillMode == .allApps {
                        self.applyCurrentSettings(triggerFlip: false)
                    }
                    if self.appState?.settings.advanced.hideProtectionOverrideFallbackIcon == true {
                        self.scheduleFallbackIconFlip(delay: 1.5)
                    }
                }
            }
            if status == NOTIFY_STATUS_OK {
                eventTapNotifyToken = token
            }
        }

        if displayInUseObserver == nil, let uaDefaults = UserDefaults(suiteName: Self.universalAccessDomain) {
            lastObservedClientIDs = Self.extractClientIDs(from: uaDefaults.data(forKey: "DisplayInUseState"))
            displayInUseObserver = DisplayInUseStateKVOObserver(defaults: uaDefaults) { [weak self] stateData in
                Task { @MainActor [weak self] in
                    guard let self, let advanced = self.appState?.settings.advanced else { return }
                    let ids = Self.extractClientIDs(from: stateData)
                    let previous = self.lastObservedClientIDs ?? []
                    let current = ids ?? []
                    if let ids, ids == self.lastObservedClientIDs { return }
                    self.lastObservedClientIDs = ids

                    if advanced.protectionOverridePillMode == .allApps && !current.isEmpty {
                        self.applyCurrentSettings(triggerFlip: false)
                    }
                    // When clients become active (empty -> non-empty, or a new
                    // client appears), AXVisualSupportAgent creates a fresh
                    // fallback icon and MenuBarAgent ignores any pre-existing
                    // isAllowed=false until we perform a true -> false flip.
                    if advanced.hideProtectionOverrideFallbackIcon && (!current.isEmpty || !previous.isEmpty) {
                        if !current.isEmpty {
                            self.scheduleFallbackIconFlip(delay: 0.7)
                        }
                    }
                }
            }
        }
    }

    private func stopWatchers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wsCenter.removeObserver(obs) }
        workspaceObservers.removeAll()

        let distCenter = DistributedNotificationCenter.default()
        for obs in distributedObservers { distCenter.removeObserver(obs) }
        distributedObservers.removeAll()

        if eventTapNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(eventTapNotifyToken)
            eventTapNotifyToken = NOTIFY_TOKEN_INVALID
        }

        displayInUseObserver?.invalidate()
        displayInUseObserver = nil
        lastObservedClientIDs = nil
    }

    private func handleSystemTransition(delay: TimeInterval) {
        applyCurrentSettings(triggerFlip: false)
        if appState?.settings.advanced.hideProtectionOverrideFallbackIcon == true {
            scheduleFallbackIconFlip(delay: delay)
        }
    }

    // MARK: Live Activity Helpers (nonisolated, background queue)

    nonisolated private static func runDefaults(_ arguments: [String]) -> Data? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return proc.terminationStatus == 0 ? data : nil
    }

    nonisolated private static func probeUniversalAccessWritable() -> Bool {
        let probeKey = "IceUniversalAccessProbe"
        guard runDefaults(["write", universalAccessDomain, probeKey, "-bool", "true"]) != nil else {
            return false
        }
        _ = runDefaults(["delete", universalAccessDomain, probeKey])
        return true
    }

    nonisolated private static func persistedUniversalAccessDomain() -> [String: Any]? {
        guard let data = runDefaults(["export", universalAccessDomain, "-"]) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    nonisolated private static func persistedHiddenClients() -> [String]? {
        guard let domain = persistedUniversalAccessDomain() else { return nil }
        guard let value = domain[hiddenClientsKey] else { return [] }
        return value as? [String]
    }

    nonisolated private static func activeProtectionOverrideClientIDs() -> Set<String> {
        guard
            let domain = persistedUniversalAccessDomain(),
            let stateData = domain["DisplayInUseState"] as? Data
        else {
            return []
        }
        return extractClientIDs(from: stateData) ?? []
    }

    nonisolated private static func extractClientIDs(from stateData: Data?) -> Set<String>? {
        guard
            let stateData,
            let plist = try? PropertyListSerialization.propertyList(from: stateData, options: [], format: nil) as? [String: Any],
            let entries = plist["clients"] as? [[String: Any]]
        else {
            return nil
        }
        var ids = Set<String>()
        for entry in entries {
            if
                let client = entry["client"] as? [String: Any],
                let rawKey = client["identityKey"] as? String
            {
                let normalized: String
                if rawKey.hasPrefix("bundle:") {
                    normalized = String(rawKey.dropFirst("bundle:".count))
                } else if rawKey.hasPrefix("path:") {
                    normalized = String(rawKey.dropFirst("path:".count))
                } else {
                    normalized = rawKey
                }
                if !normalized.isEmpty {
                    ids.insert(normalized)
                }
            }
        }
        return ids
    }

    nonisolated private static func hideLiveActivity(forClientIDs ids: [String]) -> Bool {
        guard !ids.isEmpty, let before = persistedHiddenClients() else { return false }
        let pending = ids.filter { !before.contains($0) }
        guard !pending.isEmpty else { return true }

        var originals = UserDefaults.standard.dictionary(forKey: originalsHiddenClientsKey) as? [String: Bool] ?? [:]
        let newlyModified = pending.filter { originals[$0] == nil }

        guard let after = writeLiveActivityClients(ids, hidden: true, savedBefore: before) else {
            return false
        }
        let succeeded = pending.filter { after.contains($0) }
        if !newlyModified.isEmpty {
            for id in newlyModified where after.contains(id) {
                originals[id] = false
            }
            UserDefaults.standard.set(originals, forKey: originalsHiddenClientsKey)
        }
        return succeeded.count == pending.count
    }

    nonisolated private static func restoreLiveActivityClients(except keepingHidden: Set<String> = []) -> Bool {
        var originals = UserDefaults.standard.dictionary(forKey: originalsHiddenClientsKey) as? [String: Bool] ?? [:]
        let toUnhide = originals.compactMap { key, wasHidden -> String? in
            guard !wasHidden, !keepingHidden.contains(key) else { return nil }
            return key
        }
        guard !toUnhide.isEmpty else { return true }
        guard let before = persistedHiddenClients() else { return false }
        guard let after = writeLiveActivityClients(toUnhide, hidden: false, savedBefore: before) else {
            return false
        }
        for id in toUnhide where !after.contains(id) {
            originals.removeValue(forKey: id)
        }
        if originals.isEmpty {
            UserDefaults.standard.removeObject(forKey: originalsHiddenClientsKey)
        } else {
            UserDefaults.standard.set(originals, forKey: originalsHiddenClientsKey)
        }
        return true
    }

    nonisolated private static func writeLiveActivityClients(
        _ ids: [String],
        hidden: Bool,
        savedBefore: [String]
    ) -> [String]? {
        let pending = ids.filter { savedBefore.contains($0) != hidden }
        guard !pending.isEmpty else { return savedBefore }

        if let setter = setLiveActivityHiddenSymbol {
            for id in pending {
                _ = setter(id as CFString, hidden)
            }
        }

        guard let afterSetter = persistedHiddenClients() else { return nil }
        let unsaved = pending.filter { afterSetter.contains($0) != hidden }
        if unsaved.isEmpty {
            return afterSetter
        }

        var seen = Set<String>()
        let deduped = afterSetter.filter { seen.insert($0).inserted }
        let updated: [String]
        if hidden {
            updated = deduped + unsaved.filter { seen.insert($0).inserted }
        } else {
            let removing = Set(unsaved)
            updated = deduped.filter { !removing.contains($0) }
        }

        if runDefaults(["write", universalAccessDomain, hiddenClientsKey, "-array"] + updated) != nil {
            notify_post(hiddenClientsChangedNotification)
        }
        return persistedHiddenClients()
    }

    // MARK: Fallback Icon Helpers (CFPreferences + ControlCenter trackedApplications)

    nonisolated private static func applyAndFlipFallbackIcon(domainPath: String) -> Bool {
        guard let entries = readTrackedArray(domainPath: domainPath) else {
            return false
        }

        // 1. Set AXVisualSupportAgent's own NSStatusItem visibility to false (CurrentHost + AnyHost).
        let scopes: [(host: CFString, backupKey: String)] = [
            (kCFPreferencesCurrentHost, originalVisibleCurrentHostKey),
            (kCFPreferencesAnyHost, originalVisibleAnyHostKey),
        ]
        for scope in scopes {
            guard CFPreferencesSynchronize(targetBundleID as CFString, kCFPreferencesCurrentUser, scope.host) else {
                continue
            }
            let raw = CFPreferencesCopyValue(
                statusItemKey as CFString,
                targetBundleID as CFString,
                kCFPreferencesCurrentUser,
                scope.host
            )
            if raw as? Bool != false {
                if UserDefaults.standard.object(forKey: scope.backupKey) == nil {
                    UserDefaults.standard.set(raw == nil ? "missing" : "1", forKey: scope.backupKey)
                }
                _ = writeCFPreference(false, key: statusItemKey, domain: targetBundleID, host: scope.host)
            }
        }

        // 2. Save originals before modifying trackedApplications.
        saveTrackedEntryBackupIfNeeded(entries)

        // 3. Perform the true -> false transition so MenuBarAgent withdraws any live icon.
        let currentlyAllowed = permission(in: entries)
        if currentlyAllowed != true {
            guard let armed = setAllowed(true, in: entries) else { return false }
            _ = writeTrackedArray(armed, domainPath: domainPath)
            Thread.sleep(forTimeInterval: 0.35)
        }
        guard let latestEntries = readTrackedArray(domainPath: domainPath),
              let disallowed = setAllowed(false, in: latestEntries) else {
            return false
        }
        return writeTrackedArray(disallowed, domainPath: domainPath)
    }

    nonisolated private static func restoreFallbackIcon(domainPath: String) -> Bool {
        let defaults = UserDefaults.standard
        let first = defaults.array(forKey: originalTrackedEntryKey)
        let duplicates = defaults.array(forKey: originalDuplicateEntriesKey) ?? []

        if first != nil || !duplicates.isEmpty {
            guard var entries = readTrackedArray(domainPath: domainPath),
                  [nil, 0, 2].contains(first?.count),
                  duplicates.count.isMultiple(of: 2)
            else {
                return false
            }
            let matches = targetIndices(in: entries)
            for offset in stride(from: 0, to: duplicates.count, by: 2) {
                let pair = duplicates[offset...(offset + 1)]
                let matchIndex = 1 + offset / 2
                if matchIndex < matches.count {
                    entries.replaceSubrange(matches[matchIndex]..<(matches[matchIndex] + 2), with: pair)
                } else {
                    entries.append(contentsOf: pair)
                }
            }
            if let first {
                if let index = matches.first {
                    entries.replaceSubrange(index..<(index + 2), with: first)
                } else if !first.isEmpty {
                    entries.insert(contentsOf: first, at: 0)
                }
            }
            guard writeTrackedArray(entries, domainPath: domainPath) else { return false }
            defaults.removeObject(forKey: originalTrackedEntryKey)
            defaults.removeObject(forKey: originalDuplicateEntriesKey)
        }

        let scopes: [(host: CFString, backupKey: String)] = [
            (kCFPreferencesCurrentHost, originalVisibleCurrentHostKey),
            (kCFPreferencesAnyHost, originalVisibleAnyHostKey),
        ]
        for scope in scopes {
            guard let original = defaults.string(forKey: scope.backupKey) else { continue }
            let value: Bool? = (original == "missing") ? nil : (original == "1")
            guard writeCFPreference(value, key: statusItemKey, domain: targetBundleID, host: scope.host) else {
                return false
            }
            defaults.removeObject(forKey: scope.backupKey)
        }
        return true
    }

    nonisolated private static func writeCFPreference(
        _ value: Any?,
        key: String,
        domain: String,
        host: CFString
    ) -> Bool {
        CFPreferencesSetValue(
            key as CFString,
            value as CFPropertyList?,
            domain as CFString,
            kCFPreferencesCurrentUser,
            host
        )
        return CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, host)
    }

    nonisolated private static func readTrackedArray(domainPath: String) -> [Any]? {
        let domain = domainPath as CFString
        guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            return nil
        }
        guard let raw = CFPreferencesCopyValue(
            "trackedApplications" as CFString,
            domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else {
            guard
                let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost),
                CFArrayGetCount(keys) > 0
            else {
                return nil
            }
            return []
        }
        guard
            let data = raw as? Data,
            let entries = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [Any],
            entries.count.isMultiple(of: 2)
        else {
            return nil
        }
        return entries
    }

    nonisolated private static func writeTrackedArray(_ entries: [Any], domainPath: String) -> Bool {
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: entries,
            format: .binary,
            options: 0
        ) else {
            return false
        }
        return writeCFPreference(data, key: "trackedApplications", domain: domainPath, host: kCFPreferencesAnyHost)
    }

    nonisolated private static func targetIndices(in entries: [Any]) -> [Int] {
        stride(from: 0, to: entries.count, by: 2).filter { idx in
            guard
                let dict = entries[idx] as? [String: Any],
                let bundle = dict["bundle"] as? [String: Any],
                let id = bundle["_0"] as? String
            else {
                return false
            }
            return id == targetBundleID
        }
    }

    nonisolated private static func permission(in entries: [Any]) -> Bool? {
        let matches = targetIndices(in: entries)
        guard
            let first = matches.first,
            let allowed = (entries[first + 1] as? [String: Any])?["isAllowed"] as? Bool,
            matches.dropFirst().allSatisfy({ (entries[$0 + 1] as? [String: Any])?["isAllowed"] as? Bool == allowed })
        else {
            return nil
        }
        return allowed
    }

    nonisolated private static func setAllowed(_ allowed: Bool, in entries: [Any]) -> [Any]? {
        var updated = entries
        let matches = targetIndices(in: entries)
        for index in matches {
            guard var value = entries[index + 1] as? [String: Any] else { return nil }
            value["isAllowed"] = allowed
            updated[index + 1] = value
        }
        if matches.isEmpty {
            let key: [String: Any] = ["bundle": ["_0": targetBundleID]]
            let value: [String: Any] = [
                "isAllowed": allowed,
                "location": key,
                "menuItemLocations": [key],
            ]
            updated.insert(contentsOf: [key, value], at: 0)
        }
        return updated
    }

    nonisolated private static func saveTrackedEntryBackupIfNeeded(_ entries: [Any]) {
        let defaults = UserDefaults.standard
        let pairs = targetIndices(in: entries).map { [entries[$0], entries[$0 + 1]] }
        if defaults.object(forKey: originalTrackedEntryKey) == nil {
            defaults.set(pairs.first ?? [], forKey: originalTrackedEntryKey)
        }
        let saved = defaults.array(forKey: originalDuplicateEntriesKey) ?? []
        let added = pairs.dropFirst(1 + saved.count / 2)
        if !added.isEmpty {
            defaults.set(saved + added.joined(), forKey: originalDuplicateEntriesKey)
        }
    }
}

// MARK: - ExactTargetPanelDelegate

private final class ExactTargetPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    private let targetPath: String

    init(targetPath: String) {
        self.targetPath = targetPath
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        let candidate = url.standardizedFileURL.path
        if candidate == targetPath {
            return true
        }
        return targetPath.hasPrefix(candidate.hasSuffix("/") ? candidate : candidate + "/")
    }
}

// MARK: - DisplayInUseStateKVOObserver

private final class DisplayInUseStateKVOObserver: NSObject {
    private let defaults: UserDefaults
    private let onChange: @Sendable (Data?) -> Void
    private var isObserving = false

    init(defaults: UserDefaults, onChange: @escaping @Sendable (Data?) -> Void) {
        self.defaults = defaults
        self.onChange = onChange
        super.init()
        defaults.addObserver(self, forKeyPath: "DisplayInUseState", options: [.new], context: nil)
        isObserving = true
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard keyPath == "DisplayInUseState" else { return }
        onChange(change?[.newKey] as? Data)
    }

    func invalidate() {
        guard isObserving else { return }
        isObserving = false
        defaults.removeObserver(self, forKeyPath: "DisplayInUseState")
    }

    deinit {
        invalidate()
    }
}
