//
//  AdvancedSettingsPane.swift
//  Ice
//

import SwiftUI

struct AdvancedSettingsPane: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var settings: AdvancedSettings
    @State private var maxSliderLabelWidth: CGFloat = 0

    private var menuBarManager: MenuBarManager {
        appState.menuBarManager
    }

    private func formattedToSeconds(_ interval: TimeInterval) -> LocalizedStringKey {
        let formatted = interval.formatted()
        return if interval == 1 {
            LocalizedStringKey(formatted + " second")
        } else {
            LocalizedStringKey(formatted + " seconds")
        }
    }

    var body: some View {
        IceForm {
            IceSection("Menu Bar Sections") {
                enableAlwaysHiddenSection
                if #available(macOS 27.0, *) {
                    Toggle("Hide apps without system overflow (experimental)", isOn: $settings.hideAppsWithoutOverflow)
                        .disabled(!MacOS27AppHiding.isAvailable)
                        .annotation {
                            Text("Uses a private macOS interface to hide all icons of an app together. Hidden apps stay out of the system « menu. System icons remain managed by macOS. Notification Center may be unavailable while items are hidden. Turn this off to restore normal system behavior.")
                        }
                    if let error = menuBarManager.experimentalHidingError {
                        Text(error).foregroundStyle(.red)
                    }
                }
                if #unavailable(macOS 27.0) {
                    showAllSectionsOnUserDrag
                    sectionDividerStyle
                }
                wideScreenAutoExpandOptions
            }
            if #available(macOS 27.0, *) {
                IceSection("Protection Override Indicator") {
                    protectionOverrideOptions
                }
            }
            if #unavailable(macOS 27.0) {
                IceSection("Other") {
                    hideApplicationMenus
                    enableSecondaryContextMenu
                    showOnHoverDelay
                    tempShowInterval
                }
            }
            IceSection("Permissions") {
                allPermissions
            }
        }
    }

    @ViewBuilder
    private var enableAlwaysHiddenSection: some View {
        Toggle(
            "Enable the always-hidden section",
            isOn: $settings.enableAlwaysHiddenSection
        )
    }

    @available(macOS 27.0, *)
    @ViewBuilder
    private var protectionOverrideOptions: some View {
        IcePicker("Hide Live Activity pill", selection: $settings.protectionOverridePillMode) {
            ForEach(ProtectionOverridePillMode.allCases) { mode in
                Text(mode.localized).tag(mode)
            }
        }
        .annotation("Hide the macOS 27.3+ Protection Override Live Activity capsule for Ice only or for all apps.")

        Toggle(
            "Hide fallback menu bar icon",
            isOn: $settings.hideProtectionOverrideFallbackIcon
        )
        .annotation("Hide the system AXVisualSupportAgent fallback icon without disabling SIP. Turning this off restores original system settings.")

        if settings.protectionOverridePillMode != .off || settings.hideProtectionOverrideFallbackIcon {
            ProtectionIndicatorStatusRow(
                hider: appState.protectionIndicatorHider,
                settings: settings
            )
        }
    }

    @ViewBuilder
    private var wideScreenAutoExpandOptions: some View {
        Toggle(
            "Automatically expand hidden items on wide displays",
            isOn: $settings.showHiddenSectionWhenWidthGreaterThanEnabled
        )
        .annotation("Keep the hidden section expanded when the active display width meets the threshold.")

        if settings.showHiddenSectionWhenWidthGreaterThanEnabled {
            LabeledContent {
                IceSlider(
                    LocalizedStringKey("\(Int(settings.showHiddenSectionWhenWidthGreaterThan)) pt"),
                    value: $settings.showHiddenSectionWhenWidthGreaterThan,
                    in: 1200...4000,
                    step: 50
                )
            } label: {
                Text("Minimum display width")
            }
            .annotation("Logical display width (in points) above which hidden items expand automatically.")
        }
    }

    @ViewBuilder
    private var showAllSectionsOnUserDrag: some View {
        Toggle(
            "Show all sections when ⌘ Command + dragging menu bar items",
            isOn: $settings.showAllSectionsOnUserDrag
        )
    }

    @ViewBuilder
    private var sectionDividerStyle: some View {
        IcePicker("Section divider style", selection: $settings.sectionDividerStyle) {
            ForEach(SectionDividerStyle.allCases) { style in
                Text(style.localized).tag(style)
            }
        }
    }

    @ViewBuilder
    private var hideApplicationMenus: some View {
        Toggle(
            "Hide app menus when showing menu bar items",
            isOn: $settings.hideApplicationMenus
        )
        .annotation {
            Text(
                """
                Make more room in the menu bar by hiding the current app menus if \
                needed. macOS requires Ice to make itself visible in the Dock while \
                this setting is in effect.
                """
            )
            .padding(.trailing, 75)
        }
    }

    @ViewBuilder
    private var enableSecondaryContextMenu: some View {
        Toggle(
            "Enable secondary context menu",
            isOn: $settings.enableSecondaryContextMenu
        )
        .annotation {
            Text(
                """
                Right-click in an empty area of the menu bar to display a minimal \
                version of Ice's menu. Disable this setting if you encounter conflicts \
                with other apps.
                """
            )
            .padding(.trailing, 75)
        }
    }

    @ViewBuilder
    private var showOnHoverDelay: some View {
        LabeledContent {
            IceSlider(
                formattedToSeconds(settings.showOnHoverDelay),
                value: $settings.showOnHoverDelay,
                in: 0...1,
                step: 0.1
            )
        } label: {
            Text("Show on hover delay")
                .frame(minWidth: maxSliderLabelWidth, alignment: .leading)
                .onFrameChange { frame in
                    maxSliderLabelWidth = max(maxSliderLabelWidth, frame.width)
                }
        }
        .annotation("The amount of time to wait before showing on hover.")
    }

    @ViewBuilder
    private var tempShowInterval: some View {
        LabeledContent {
            IceSlider(
                formattedToSeconds(settings.tempShowInterval),
                value: $settings.tempShowInterval,
                in: 0...60,
                step: 1
            )
        } label: {
            Text("Temporarily shown item delay")
                .frame(minWidth: maxSliderLabelWidth, alignment: .leading)
                .onFrameChange { frame in
                    maxSliderLabelWidth = max(maxSliderLabelWidth, frame.width)
                }
        }
        .annotation("The amount of time to wait before hiding temporarily shown menu bar items.")
    }

    @ViewBuilder
    private var allPermissions: some View {
        ForEach(appState.permissions.allPermissions) { permission in
            LabeledContent {
                if permission.hasPermission {
                    Label {
                        Text("Permission Granted")
                    } icon: {
                        Image(systemName: "checkmark.circle")
                            .foregroundStyle(.green)
                    }
                } else {
                    Button("Grant Permission") {
                        permission.performRequest()
                    }
                }
            } label: {
                Text(permission.title)
            }
            .frame(height: 22)
        }
    }
}

// MARK: - ProtectionIndicatorStatusRow

@available(macOS 27.0, *)
private struct ProtectionIndicatorStatusRow: View {
    @ObservedObject var hider: MacOS27ProtectionIndicatorHider
    @ObservedObject var settings: AdvancedSettings

    private var needsAccess: Bool {
        hider.needsUniversalAccessWrite || hider.needsControlCenterAccess
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                HStack(spacing: 8) {
                    if needsAccess {
                        Button("Grant Settings File Access…") {
                            hider.requestRequiredFileAccess()
                        }
                    } else {
                        Label {
                            Text("Settings Access Granted")
                        } icon: {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(.green)
                        }
                    }
                    Button("Reapply") {
                        hider.reapplyNow()
                    }
                }
            } label: {
                Text("Preferences Access")
            }
            .frame(height: 22)

            if let message = hider.statusMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
        .onAppear {
            hider.refreshAccessStatus()
        }
    }
}
