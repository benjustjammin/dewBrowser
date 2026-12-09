import SwiftUI

struct GeneralSettingsView: View {
    @Environment(BrowserStore.self) private var store
    @State private var restoredCount: Int?
    @AppStorage(SearchEngine.defaultsKey) private var searchEngine = SearchEngine.google.rawValue

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                LabeledContent("Default browser") {
                    if store.defaultBrowser.isDefault == true {
                        Label("Dew", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Make Dew the Default") { store.defaultBrowser.makeDefault() }
                    }
                }
            } footer: {
                #if os(iOS)
                Text("Opens Settings, where you choose Dew under Default Browser App.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            }
            Section {
                Picker("Search engine", selection: $searchEngine) {
                    ForEach(SearchEngine.allCases) { Text($0.name).tag($0.rawValue) }
                }
                Toggle("Search engine suggestions", isOn: $store.searchSuggestionsEnabled)
            }
            #if os(iOS)
            Section {
                Picker("Opens in", selection: $store.widgetSpaceID) {
                    Text("Current space").tag(UUID?.none)
                    ForEach(store.spaces) { space in
                        Label(space.name, systemImage: space.symbol).tag(UUID?.some(space.id))
                    }
                }
            } header: {
                Text("Search widget")
            } footer: {
                Text("The Search widget on your Home Screen or Lock Screen opens a new tab ready to search, in this space. Add it by touching and holding the Home Screen, then tapping Edit → Add Widget → Dew.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #endif
            Section {
                Toggle("Close tabs when Dew quits", isOn: $store.closeTabsOnQuit)
                Toggle("Picture in Picture for videos", isOn: $store.autoPictureInPicture)
                    .help("A video playing when you switch to another tab or space carries on in a floating window you can move and resize.")
            } footer: {
                #if os(macOS)
                Text("Every unpinned tab closes when you quit, so Dew starts fresh next time. Pinned tabs stay. Picture in Picture: a video playing when you switch tab or space carries on in a floating window you can move and resize, and goes back into the page when you return.")
                    .font(.footnote).foregroundStyle(.secondary)
                #else
                Text("Every unpinned tab closes when Dew starts fresh (after you swipe it away, or iOS closes it), not just when you switch apps. Pinned tabs stay. Picture in Picture: a video playing when you switch tab or space carries on in a floating window, and goes back into the page when you return.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            }
            Section {
                Picker("Suspend unused tabs", selection: $store.tabSuspension) {
                    ForEach(TabSuspension.allCases) { Text($0.title).tag($0) }
                }
            } footer: {
                Text("Frees the memory of tabs you haven't looked at for a while. They stay in the tab bar and reload, with their history, when you go back to them. Tabs playing audio or video, or using the camera or microphone, are never suspended.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #if os(macOS)
            Section {
                Toggle("Swipe to go back and forward", isOn: $store.swipeToNavigate)
            } footer: {
                Text("Swipe left or right with two fingers on the trackpad, or one finger on a Magic Mouse. It follows System Settings › Trackpad › More Gestures › Swipe between pages.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Picker("Middle-click a link or bookmark", selection: $store.middleClickAddsToGroup) {
                    Text("Opens a new tab").tag(false)
                    Text("Adds a tab to its group").tag(true)
                }
            } footer: {
                Text("Adds a tab to its group: the link or bookmark opens in a background tab in the current tab's group, or starts a group with both tabs. ⌘-click always opens a plain new tab.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Bookmarks and history") {
                    Button("Import from Dia…") { store.isImporting = true }
                }
            }
            #endif
            Section {
                let backups = store.bookmarkBackups()
                Menu("Restore Bookmarks") {
                    ForEach(backups) { backup in
                        Button("\(backup.date.formatted(date: .abbreviated, time: .shortened)) · \(backup.entries.count) bookmarks") {
                            restoredCount = store.restore(backup)
                        }
                    }
                    if backups.isEmpty { Text("No backups yet") }
                }
                if let restoredCount {
                    Text(restoredCount == 0 ? "Nothing to restore: those bookmarks are all here." : "Restored \(restoredCount) bookmark\(restoredCount == 1 ? "" : "s").")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Dew keeps the last 10 copies of your bookmarks. Restoring adds back any that are missing; nothing is removed.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show tabs from my other devices", isOn: Bindable(store.cloudSync).isEnabled)
                Toggle("Sync bookmarks and spaces", isOn: Bindable(store.cloudSync).syncBookmarks)
                    .disabled(!store.cloudSync.isEnabled)
                if let status = store.cloudSync.status {
                    Text(status).font(.footnote).foregroundStyle(.orange)
                } else if let lastSync = store.cloudSync.lastSync, store.cloudSync.isEnabled {
                    Text("Synced \(lastSync.formatted(.relative(presentation: .named)))" +
                         (store.cloudSync.remoteDevices.isEmpty ? "; no other devices yet" :
                            " · \(store.cloudSync.remoteDevices.count) other device\(store.cloudSync.remoteDevices.count == 1 ? "" : "s")"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("iCloud")
            } footer: {
                Text("Shares your open tabs (never private ones) and bookmarks through your iCloud account, so they're on all your devices. Bookmarks are matched by space name. Handoff also offers the page you're viewing.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// How Dew looks and where things sit: website colour, the bookmarks bar (Mac), and on iOS the address bar
/// and the iPhone Duo's side column.
struct AppearanceSettingsView: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                Picker("Appearance", selection: $store.appearanceMode) {
                    ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                if store.appearanceMode != .light {
                    Toggle("Darken pages", isOn: $store.darkenPages)
                }
            } footer: {
                Text(store.appearanceMode == .light
                     ? "System follows your device's light or dark setting. Private browsing is always dark."
                     : "System follows your device's light or dark setting. When Dew is dark, Darken pages also shows websites that have no dark mode of their own in dark colours (photos and videos keep theirs).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 14)], spacing: 12) {
                    ForEach(AppIconChoice.allCases) { choice in
                        AppIconTile(choice: choice, isSelected: store.appIcon == choice) { store.appIcon = choice }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            } header: {
                Text("App icon")
            } footer: {
                #if os(macOS)
                Text("Shown in the Dock while Dew is open. When Dew isn't running, the Dock and Finder show the classic icon.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            }
            Section {
                Toggle("Match toolbar to website colour", isOn: $store.matchSiteColor)
            } footer: {
                Text("The selected tab and address bar take on the colour at the top of the page.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #if os(macOS)
            Section {
                Picker("Tabs", selection: $store.tabsInSidebar) {
                    Text("Top").tag(false)
                    Text("Side").tag(true)
                }
                .pickerStyle(.segmented)
                Toggle("Auto-hide tabs", isOn: $store.autoHideTabs)
            } footer: {
                Text("Side shows tabs, splits and groups down the left of the window; ⌘S switches. Auto-hide gives the page the room: move the pointer to the window's left edge (side) or top edge (top) to show the tabs; ⌥⌘S switches.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show bookmarks bar", isOn: $store.showBookmarksBar)
                Toggle("Bookmark icons only", isOn: $store.bookmarksIconsOnly)
                    .disabled(!store.showBookmarksBar)
            } header: {
                Text("Bookmarks bar")
            }
            #else
            Section {
                Picker("Address bar", selection: $store.addressBarPosition) {
                    ForEach(AddressBarPosition.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("Layout")
            } footer: {
                Text("Automatic puts the address bar at the top on iPhone Duo and iPad, and at the bottom on iPhone.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            switch store.activeLayout {
            case .duo:
                Section {
                    NavigationLink("Side Buttons") { SideButtonsSettingsView(placement: .side) }
                    Toggle("Show page under the side status bar", isOn: $store.pageUnderStatusStrip)
                } header: {
                    Text("Buttons")
                } footer: {
                    Text("Choose which buttons show in the side column, and their order. The page can also fill the side edge, with the clock and buttons floating over it.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            case .bottomBar:
                Section {
                    NavigationLink("Bottom Bar Buttons") { SideButtonsSettingsView(placement: .bottom) }
                } header: {
                    Text("Buttons")
                } footer: {
                    Text("Choose which buttons show in the bar at the bottom of the screen, and their order.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            case .toolbar:
                EmptyView()   // the system toolbar arranges its own buttons
            }
            #endif
        }
        .formStyle(.grouped)
    }
}

/// One app icon choice: its picture, its name, and a ring when it's the current one.
private struct AppIconTile: View {
    let choice: AppIconChoice
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(choice.previewName)
                    .resizable()
                    .frame(width: 64, height: 64)
                    .padding(3)
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2.5))
                Text(choice.title).font(.caption).foregroundStyle(isSelected ? .primary : .secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(choice.title) icon")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct PrivacySettingsView: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        @Bindable var store = store
        Form {
            AdBlockSection(blocker: store.contentBlocker)
            Section {
                Picker("Cookie banners", selection: $store.cookieBannerMode) {
                    ForEach(CookieBannerMode.allCases) { Text($0.title).tag($0) }
                }
            } footer: {
                Text("Dew clicks the banner's Reject (or Accept) button for you on most sites. With Reject, it never accepts.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(store.spaces) { space in
                SpacePrivacySection(space: space)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AdBlockSection: View {
    @Bindable var blocker: ContentBlocker

    var body: some View {
        Section {
            Toggle("Block ads and trackers", isOn: $blocker.isEnabled)
            if blocker.isEnabled {
                HStack {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if blocker.isUpdating {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Update Now") { Task { await blocker.update() } }
                            .buttonStyle(.borderless)
                    }
                }
            }
        } footer: {
            Text("Uses EasyList and EasyPrivacy, refreshed weekly. Turn this off if a site doesn't work properly.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var status: String {
        if let error = blocker.lastError, blocker.lastUpdated == nil { return "Using built-in list (\(error))" }
        let rules = "\(blocker.ruleCount.formatted()) rules"
        guard let updated = blocker.lastUpdated else { return "Built-in list · \(rules)" }
        return "Updated \(updated.formatted(.relative(presentation: .named))) · \(rules)"
    }
}

private struct SpacePrivacySection: View {
    @Environment(BrowserStore.self) private var store
    let space: Space
    @State private var confirmingHistory = false
    @State private var confirmingCookies = false

    var body: some View {
        let settings = space.privacySettings
        Section {
            Picker("Clear automatically", selection: binding(\.schedule)) {
                ForEach(AutoClearSchedule.allCases) { Text($0.title).tag($0) }
            }
            if settings.schedule != .never {
                Toggle("History", isOn: binding(\.clearHistory))
                Toggle("Cookies and site data", isOn: binding(\.clearCookies))
            }
            HStack(spacing: 16) {
                Button("Clear History…") { confirmingHistory = true }
                Button("Clear Cookies…") { confirmingCookies = true }
                Spacer()
            }
            .buttonStyle(.borderless)
        } header: {
            HStack(spacing: 8) {
                SpaceBadge(space: space, size: 18)
                Text(space.name)
            }
        }
        .confirmationDialog("Clear history for “\(space.name)”?", isPresented: $confirmingHistory) {
            Button("Clear History", role: .destructive) { store.clearHistory(for: space.id) }
        }
        .confirmationDialog("Clear cookies and site data for “\(space.name)”?", isPresented: $confirmingCookies) {
            Button("Clear Cookies", role: .destructive) { Task { await store.clearWebsiteData(for: space.id) } }
        } message: {
            Text("You'll be signed out of every site in this space. Other spaces aren't affected.")
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<PrivacySettings, Value>) -> Binding<Value> {
        Binding {
            store.spaces.first { $0.id == space.id }?.privacySettings[keyPath: keyPath] ?? space.privacySettings[keyPath: keyPath]
        } set: { value in
            store.updatePrivacy(of: space.id) { $0[keyPath: keyPath] = value }
        }
    }
}
