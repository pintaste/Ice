//
//  MacOS27AppHiding.swift
//  Ice
//

import Cocoa
import Foundation
import OSLog

/// Optional, process-scoped alternative to putting hidden apps in native overflow.
///
/// Primary backend (when Control Center Preferences access is granted): toggles
/// `isAllowed` in `group.com.apple.controlcenter`'s `trackedApplications` list
/// (the same per-app denylist backing System Settings > Menu Bar > Allow in the
/// Menu Bar). This avoids collateral hiding of visible apps (e.g. ad-hoc apps in
/// `~/Applications`), keeps Notification Center working, and eliminates `«`.
///
/// Fallback backend (when Control Center Preferences access is not granted):
/// uses `MenuBarClientCore`'s `MBAssessmentModeAssertion`.
@MainActor
final class MacOS27AppHiding {
    private let logger = Logger(category: "MacOS27AppHiding")
    private var assertion: NSObject?
    private var pendingAssertion: NSObject?
    private var requestedBundles: Set<String>?
    private var generation: UInt = 0
    private var activationTimeout: Task<Void, Never>?
    private var delayedSecondFlipTask: Task<Void, Never>?
    var onFailure: ((String) -> Void)?

    /// Bundles currently concealed via Control Center `trackedApplications`.
    private var controlCenterHiddenBundles = Set<String>()

    private static let managedHiddenBundlesKey = "MacOS27AppHiding.controlCenterHiddenBundles"
    private static let originalAllowedByBundleKey = "MacOS27AppHiding.controlCenterOriginalAllowed"

    private static var controlCenterDomainPath: String {
        FileManager.default.homeDirectoryForCurrentUser.path +
            "/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter"
    }

    private static let framework = dlopen(
        "/System/Library/PrivateFrameworks/MenuBarClientCore.framework/MenuBarClientCore", RTLD_NOW
    )
    private static let initialize = NSSelectorFromString("initWithAllowedSystemItems:allowedBundleIdentifiers:")
    private static let activate = NSSelectorFromString("activateWithConfiguration:completionHandler:")
    private static let invalidate = NSSelectorFromString("invalidate")

    static var isAvailable: Bool {
        if readTrackedArray(domainPath: controlCenterDomainPath) != nil {
            return true
        }
        guard framework != nil,
              let configuration = NSClassFromString("MBAssessmentModeConfiguration") as? NSObject.Type,
              let assertion = NSClassFromString("MBAssessmentModeAssertion") as? NSObject.Type
        else { return false }
        return configuration.instancesRespond(to: initialize) &&
            assertion.instancesRespond(to: activate) && assertion.instancesRespond(to: invalidate)
    }

    init() {
        // Recover any bundles that were left hidden by an unclean exit.
        let persisted = Set(UserDefaults.standard.stringArray(forKey: Self.managedHiddenBundlesKey) ?? [])
        controlCenterHiddenBundles = persisted
    }

    func release() {
        generation &+= 1
        activationTimeout?.cancel()
        activationTimeout = nil
        delayedSecondFlipTask?.cancel()
        delayedSecondFlipTask = nil
        pendingAssertion?.perform(Self.invalidate)
        pendingAssertion = nil
        assertion?.perform(Self.invalidate)
        assertion = nil
        requestedBundles = nil
        restoreControlCenterHiddenBundles()
    }

    func hideApplications(_ hidden: Set<String>, running: Set<String>) {
        let sanitizedHidden = hidden.subtracting([Constants.bundleIdentifier])

        // Prefer Control Center's native per-app allowlist (denylist semantics:
        // only explicitly hidden apps are touched; visible apps like Odo, Ice's
        // own toggle, and Notification Center are never affected).
        if let entries = Self.readTrackedArray(domainPath: Self.controlCenterDomainPath) {
            releaseAssessmentAssertionOnly()
            applyControlCenterHiding(targetHidden: sanitizedHidden, currentEntries: entries)
            return
        }

        // Fallback to MBAssessmentModeAssertion when Control Center Preferences
        // access has not been granted yet.
        guard !sanitizedHidden.isEmpty else {
            release()
            return
        }
        let allowed = running.subtracting(sanitizedHidden).union([Constants.bundleIdentifier])
        guard requestedBundles != allowed else { return }
        guard Self.framework != nil,
              let configurationClass = NSClassFromString("MBAssessmentModeConfiguration") as? NSObject.Type,
              let assertionClass = NSClassFromString("MBAssessmentModeAssertion") as? NSObject.Type
        else {
            release()
            onFailure?("This macOS version does not provide the experimental app-hiding interface.")
            return
        }

        generation &+= 1
        let request = generation
        activationTimeout?.cancel()
        pendingAssertion?.perform(Self.invalidate)
        pendingAssertion = nil
        let systemItems = (0...255).map { NSNumber(value: $0) } as NSArray
        guard let allocated = (configurationClass as AnyObject).perform(
            NSSelectorFromString("alloc")
        )?.takeUnretainedValue(), let configuration = allocated.perform(
            Self.initialize, with: systemItems, with: allowed.sorted() as NSArray
        )?.takeRetainedValue() else {
            release()
            onFailure?("macOS could not create the experimental menu bar configuration.")
            return
        }
        let token = assertionClass.init()
        pendingAssertion = token
        requestedBundles = allowed
        typealias Activate = @convention(c) (
            AnyObject, Selector, AnyObject, @escaping @convention(block) (NSError?) -> Void
        ) -> Void
        let activate = unsafeBitCast(token.method(for: Self.activate), to: Activate.self)
        activate(token, Self.activate, configuration) { [weak self] error in
            Task { @MainActor in
                guard let self, request == self.generation else {
                    token.perform(Self.invalidate)
                    return
                }
                self.pendingAssertion = nil
                self.activationTimeout?.cancel()
                self.activationTimeout = nil
                if let error {
                    token.perform(Self.invalidate)
                    self.release()
                    self.logger.error("App hiding failed: \(error.localizedDescription, privacy: .public)")
                    self.onFailure?("macOS rejected experimental app hiding. All items have been released.")
                    return
                }
                self.assertion?.perform(Self.invalidate)
                self.assertion = token
                self.logger.notice("Applied assessment-mode app hiding to \(sanitizedHidden.count) applications")
            }
        }
        activationTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, request == self.generation, self.pendingAssertion != nil else { return }
            self.release()
            self.onFailure?("macOS did not confirm experimental app hiding. All items have been released.")
        }
    }

    // MARK: Control Center Allowlist Engine

    private func releaseAssessmentAssertionOnly() {
        activationTimeout?.cancel()
        activationTimeout = nil
        pendingAssertion?.perform(Self.invalidate)
        pendingAssertion = nil
        assertion?.perform(Self.invalidate)
        assertion = nil
        requestedBundles = nil
    }

    private func applyControlCenterHiding(targetHidden: Set<String>, currentEntries: [Any]) {
        delayedSecondFlipTask?.cancel()
        delayedSecondFlipTask = nil

        let previouslyHidden = controlCenterHiddenBundles
        let toRestore = previouslyHidden.subtracting(targetHidden)

        // Check whether anything actually needs changing.
        let needsHideWrite = targetHidden.contains { Self.permission(in: currentEntries, target: $0) != false }
        let needsRestoreWrite = !toRestore.isEmpty
        guard needsHideWrite || needsRestoreWrite else {
            return
        }

        let defaults = UserDefaults.standard
        var originals = defaults.dictionary(forKey: Self.originalAllowedByBundleKey) as? [String: Bool] ?? [:]
        var updated = currentEntries
        var insertedNewBundles = Set<String>()

        // 1. Restore any bundles that are no longer in the hidden set.
        for bundleID in toRestore {
            let originalAllowed = originals.removeValue(forKey: bundleID) ?? true
            if let next = Self.setAllowed(originalAllowed, in: updated, target: bundleID, insertIfMissing: false) {
                updated = next
            }
        }

        // 2. Hide all bundles in targetHidden.
        for bundleID in targetHidden {
            let existingPermission = Self.permission(in: updated, target: bundleID)
            if originals[bundleID] == nil {
                originals[bundleID] = existingPermission ?? true
            }
            if existingPermission == nil {
                // Newly inserted entries may need a brief true -> false flip so
                // MenuBarAgent treats the transition as an active removal.
                insertedNewBundles.insert(bundleID)
                if let next = Self.setAllowed(true, in: updated, target: bundleID, insertIfMissing: true) {
                    updated = next
                }
            } else if existingPermission != false {
                if let next = Self.setAllowed(false, in: updated, target: bundleID, insertIfMissing: true) {
                    updated = next
                }
            }
        }

        guard Self.writeTrackedArray(updated, domainPath: Self.controlCenterDomainPath) else {
            logger.error("Failed to write Control Center trackedApplications for app hiding")
            return
        }

        controlCenterHiddenBundles = targetHidden
        if targetHidden.isEmpty {
            defaults.removeObject(forKey: Self.managedHiddenBundlesKey)
        } else {
            defaults.set(Array(targetHidden).sorted(), forKey: Self.managedHiddenBundlesKey)
        }
        if originals.isEmpty {
            defaults.removeObject(forKey: Self.originalAllowedByBundleKey)
        } else {
            defaults.set(originals, forKey: Self.originalAllowedByBundleKey)
        }

        logger.notice("Applied Control Center allowlist hiding: hidden=\(targetHidden.count), restored=\(toRestore.count)")

        // Complete the true -> false flip for any newly created entries.
        if !insertedNewBundles.isEmpty {
            let bundlesToFinalize = insertedNewBundles
            delayedSecondFlipTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self else { return }
                let stillHidden = bundlesToFinalize.intersection(self.controlCenterHiddenBundles)
                guard !stillHidden.isEmpty,
                      var entries = Self.readTrackedArray(domainPath: Self.controlCenterDomainPath)
                else {
                    return
                }
                for bundleID in stillHidden {
                    if let next = Self.setAllowed(false, in: entries, target: bundleID, insertIfMissing: true) {
                        entries = next
                    }
                }
                _ = Self.writeTrackedArray(entries, domainPath: Self.controlCenterDomainPath)
            }
        }
    }

    private func restoreControlCenterHiddenBundles() {
        let defaults = UserDefaults.standard
        let persisted = Set(defaults.stringArray(forKey: Self.managedHiddenBundlesKey) ?? [])
        let toRestore = controlCenterHiddenBundles.union(persisted)
        guard !toRestore.isEmpty else { return }

        guard var entries = Self.readTrackedArray(domainPath: Self.controlCenterDomainPath) else {
            return
        }

        var originals = defaults.dictionary(forKey: Self.originalAllowedByBundleKey) as? [String: Bool] ?? [:]
        for bundleID in toRestore {
            let originalAllowed = originals.removeValue(forKey: bundleID) ?? true
            if let next = Self.setAllowed(originalAllowed, in: entries, target: bundleID, insertIfMissing: false) {
                entries = next
            }
        }

        if Self.writeTrackedArray(entries, domainPath: Self.controlCenterDomainPath) {
            controlCenterHiddenBundles.removeAll()
            defaults.removeObject(forKey: Self.managedHiddenBundlesKey)
            if originals.isEmpty {
                defaults.removeObject(forKey: Self.originalAllowedByBundleKey)
            } else {
                defaults.set(originals, forKey: Self.originalAllowedByBundleKey)
            }
            logger.notice("Restored \(toRestore.count) applications in Control Center allowlist")
        }
    }

    // MARK: Control Center CFPreferences Helpers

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
        let domain = domainPath as CFString
        CFPreferencesSetValue(
            "trackedApplications" as CFString,
            data as CFPropertyList,
            domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    nonisolated private static func indices(in entries: [Any], target: String) -> [Int] {
        stride(from: 0, to: entries.count, by: 2).filter { idx in
            guard
                let dict = entries[idx] as? [String: Any],
                let bundle = dict["bundle"] as? [String: Any],
                let id = bundle["_0"] as? String
            else {
                return false
            }
            return id == target
        }
    }

    nonisolated private static func permission(in entries: [Any], target: String) -> Bool? {
        let matches = indices(in: entries, target: target)
        guard
            let first = matches.first,
            let allowed = (entries[first + 1] as? [String: Any])?["isAllowed"] as? Bool,
            matches.dropFirst().allSatisfy({ (entries[$0 + 1] as? [String: Any])?["isAllowed"] as? Bool == allowed })
        else {
            return nil
        }
        return allowed
    }

    nonisolated private static func setAllowed(
        _ allowed: Bool,
        in entries: [Any],
        target: String,
        insertIfMissing: Bool
    ) -> [Any]? {
        var updated = entries
        let matches = indices(in: entries, target: target)
        for index in matches {
            guard var value = entries[index + 1] as? [String: Any] else { return nil }
            value["isAllowed"] = allowed
            updated[index + 1] = value
        }
        if matches.isEmpty, insertIfMissing {
            let key: [String: Any] = ["bundle": ["_0": target]]
            let value: [String: Any] = [
                "isAllowed": allowed,
                "location": key,
                "menuItemLocations": [key],
            ]
            updated.insert(contentsOf: [key, value], at: 0)
        }
        return updated
    }
}
