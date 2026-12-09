import SwiftUI
import WebKit
import Observation
#if os(macOS)
import AppKit
#else
import UIKit
import WidgetKit
#endif

/// The app icon (Settings → Appearance): the classic blue drop, or one of the alternatives. The same set, on the same
/// warm tiles, as Dew Mail's.
enum AppIconChoice: String, CaseIterable, Identifiable {
    case classic, ink, mono, haloLight, haloDark, spectrumLight, spectrumDark, spectrumHaloLight, spectrumHaloDark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .haloDark: "Halo Dark"
        case .haloLight: "Halo Light"
        case .spectrumLight: "Spectrum"
        case .spectrumDark: "Spectrum Dark"
        case .spectrumHaloLight: "Spectrum Halo"
        case .spectrumHaloDark: "Spectrum Halo Dark"
        default: rawValue.capitalized
        }
    }
    /// Asset name part: "Ink", "HaloDark"…
    private var assetName: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    /// The iOS alternate icon set (nil: the primary icon).
    var iconName: String? { self == .classic ? nil : "AppIcon-\(assetName)" }
    /// Picker image (on the Mac, also the Dock icon).
    var previewName: String { "AppIconPreview-\(assetName)" }
    /// The matching drop for the new tab page and welcome screen.
    var markStyle: DewMark.Style { DewMark.Style(appIcon: rawValue) }
}

/// Light, dark, or following the system (Settings → Appearance).
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

struct HistoryEntry: Codable, Identifiable {
    var id: String { "\(spaceID)|\(url.absoluteString)" }
    let spaceID: UUID
    let url: URL
    var title: String
    var lastVisited: Date
    var visitCount: Int
}

struct CommandBarState: Identifiable {
    let id = UUID()
    var text: String = ""
    var opensInNewTab: Bool
}

enum Suggestion: Identifiable {
    case go(URL, label: String, isSearch: Bool)
    case tab(BrowserTab)
    case history(HistoryEntry)
    case bookmark(Bookmark)

    var id: String {
        switch self {
        case .go(let url, _, _): "go|\(url.absoluteString)"
        case .tab(let tab): "tab|\(tab.id)"
        case .history(let entry): "history|\(entry.id)"
        case .bookmark(let bookmark): "bookmark|\(bookmark.id)"
        }
    }
}

/// All browser state: spaces, tabs, selection, history. Persisted as a single small JSON file.
@MainActor @Observable
final class BrowserStore {
    var spaces: [Space] = []
    private(set) var tabs: [BrowserTab] = []
    private(set) var selectedSpaceID = UUID() { didSet { selectionMoved() } }
    private var selectedTabIDs: [UUID: UUID] = [:] { didSet { selectionMoved() } }
    /// The tab on screen a moment ago, so a playing video can follow any change of tab (clicked, closed, ⌘1…, a space).
    @ObservationIgnored private var lastShownTabID: UUID?

    private func selectionMoved() {
        let now = selectedTab?.id
        guard now != lastShownTabID else { return }
        let left = lastShownTabID.flatMap { id in tabs.first { $0.id == id } }
        lastShownTabID = now
        videoFollows(from: left)
    }
    /// Kept in its own file (it can be large), written only when it changes.
    private(set) var history: [HistoryEntry] = [] {
        didSet { historyChanged = true; completionSites = nil }
    }
    @ObservationIgnored private var historyChanged = false
    @ObservationIgnored private var historyWrite: Task<Void, Never>?
    private(set) var bookmarks: [Bookmark] = [] {
        didSet {
            cloudSync.bookmarksChanged = true   // iCloud only fetches and merges when there's something to merge
            completionSites = nil
        }
    }
    private(set) var splits: [TabSplit] = []
    /// Tab groups (see TabGroups.swift; change them through its functions).
    var groups: [TabGroup] = []
    /// The group whose name/colour editor is open (a new group asks for a name).
    var editingGroupID: UUID?

    var commandBar: CommandBarState?
    var spaceEditor: SpaceEditorState?
    var isEditingAddress = false
    /// Bumped by ⌘L, so the address field takes the keyboard even if it's already showing.
    var addressFocusRequest = 0
    var isManagingSpaces = false
    var isImporting = false
    /// Asks the app to open Settings at a tab (Mac); iOS shows its settings sheet.
    @ObservationIgnored var openSettingsTab: ((String) -> Void)?

    /// iOS: the browser layout on screen, so Settings can offer the right options (e.g. Duo side buttons).
    var activeLayout: BrowserLayout = .toolbar

    /// The first-run welcome is showing.
    var showsWelcome = false

    /// New users see the welcome once; anyone with saved data already (an update) doesn't.
    /// Debug: `-DewShowWelcome YES` shows it anyway.
    private func decideWelcome(firstRun: Bool) {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "DewShowWelcome") { showsWelcome = true; return }
        guard !Self.isDemo, !defaults.bool(forKey: "hasSeenWelcome") else { return }
        if firstRun { showsWelcome = true } else { defaults.set(true, forKey: "hasSeenWelcome") }
    }

    func finishWelcome() {
        showsWelcome = false
        UserDefaults.standard.set(true, forKey: "hasSeenWelcome")
    }

    /// iOS: the page Settings should open at (consumed when it opens), e.g. "spaces".
    var settingsPage: String?

    /// Opens Settings at its top level, or at a page ("general", "appearance", "spaces", "passwords", "privacy", "ai").
    func openSettings(_ page: String? = nil) {
        if let openSettingsTab {
            openSettingsTab(page ?? "general")   // Mac: the Settings window
        } else {
            settingsPage = page
            isManagingSpaces = true
        }
    }

    func showPasswordSettings() { openSettings("passwords") }
    /// What's under the pointer in the tab strip / bookmarks bar, for middle-click handling.
    @ObservationIgnored var hoveredTabID: UUID?
    @ObservationIgnored var hoveredBookmarkID: UUID?
    @ObservationIgnored var isPointerInTabStrip = false
    /// Mac: the pointer is over the space pill (a sideways swipe there switches space).
    @ObservationIgnored var isPointerOnSpacePill = false
    static let historyLimit = 20_000
    let downloads = DownloadManager()
    let contentBlocker = ContentBlocker()
    let passwords = PasswordStore()
    /// Saved cards and addresses, for checkout and delivery forms.
    let autofill = AutofillStore()
    let cloudSync = CloudSync()
    /// The Chat panel's conversation (one per window; never saved).
    let chat = ChatSession()
    var isChatOpen = false
    var pendingLogin: PendingLogin?
    /// A card or address a form just sent: "Save card?" / "Save address?".
    var pendingAutofill: PendingAutofill?

    /// iOS: where the address bar goes (automatic = toolbar on iPhone Duo and iPad, bottom bar on iPhone).
    var addressBarPosition = AddressBarPosition(rawValue: UserDefaults.standard.string(forKey: "addressBarPosition") ?? "") ?? .automatic {
        didSet { UserDefaults.standard.set(addressBarPosition.rawValue, forKey: "addressBarPosition") }
    }

    /// iPhone Duo: draw the page under the right-edge status strip (the clock and buttons float over it).
    var pageUnderStatusStrip = UserDefaults.standard.bool(forKey: "pageUnderStatusStrip") {
        didSet { UserDefaults.standard.set(pageUnderStatusStrip, forKey: "pageUnderStatusStrip") }
    }

    /// Ask the search engine for suggestions as you type (Google and DuckDuckGo).
    var searchSuggestionsEnabled = UserDefaults.standard.object(forKey: "searchSuggestions") as? Bool ?? true {
        didSet { UserDefaults.standard.set(searchSuggestionsEnabled, forKey: "searchSuggestions") }
    }

    /// Cookie banners: leave them, or click Reject / Accept automatically.
    var cookieBannerMode = CookieBannerMode(rawValue: UserDefaults.standard.string(forKey: "cookieBannerMode") ?? "") ?? .reject {
        didSet {
            UserDefaults.standard.set(cookieBannerMode.rawValue, forKey: "cookieBannerMode")
            reinstallUserScripts()
        }
    }

    let defaultBrowser = DefaultBrowser()

    /// Mac: middle-clicking a link adds its tab to the current tab's group (making one if needed) instead of
    /// opening a plain new tab.
    var middleClickAddsToGroup = UserDefaults.standard.bool(forKey: "middleClickAddsToGroup") {
        didSet { UserDefaults.standard.set(middleClickAddsToGroup, forKey: "middleClickAddsToGroup") }
    }

    /// Two-finger swipe (trackpad) or one-finger swipe (Magic Mouse) goes back and forward. On by default.
    var swipeToNavigate = UserDefaults.standard.object(forKey: "swipeToNavigate") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(swipeToNavigate, forKey: "swipeToNavigate")
            for tab in tabs { tab.loadedWebView?.allowsBackForwardNavigationGestures = swipeToNavigate }
        }
    }

    /// Close tabs when Dew quits (pinned tabs stay). Off by default. On iOS, where apps aren't quit as such, it happens
    /// when Dew next starts fresh.
    var closeTabsOnQuit = UserDefaults.standard.bool(forKey: "closeTabsOnQuit") {
        didSet { UserDefaults.standard.set(closeTabsOnQuit, forKey: "closeTabsOnQuit") }
    }

    /// Closes every unpinned tab, in every space (Close tabs when Dew quits).
    func closeUnpinnedTabs() {
        for tab in tabs where !tab.isPinned { close(tab, remember: false) }
    }

    /// Mac: tabs stay hidden until the pointer reaches the window's left edge (sidebar) or top edge (strip).
    var autoHideTabs = UserDefaults.standard.bool(forKey: "autoHideTabs") {
        didSet { UserDefaults.standard.set(autoHideTabs, forKey: "autoHideTabs") }
    }

    /// Mac: tabs down the left instead of across the top (Settings → Appearance, ⌘S).
    var tabsInSidebar = UserDefaults.standard.bool(forKey: "tabsInSidebar") {
        didSet { UserDefaults.standard.set(tabsInSidebar, forKey: "tabsInSidebar") }
    }

    var showBookmarksBar = UserDefaults.standard.object(forKey: "showBookmarksBar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showBookmarksBar, forKey: "showBookmarksBar") }
    }

    /// Dia-style clean bar: favicons only, names in tooltips.
    var bookmarksIconsOnly = UserDefaults.standard.object(forKey: "bookmarksIconsOnly") as? Bool ?? true {
        didSet { UserDefaults.standard.set(bookmarksIconsOnly, forKey: "bookmarksIconsOnly") }
    }

    /// iOS Search widget: the space it opens in (a space's ID), or nil for whichever space you're in.
    var widgetSpaceID: UUID? = UserDefaults.standard.string(forKey: "widgetSpaceID").flatMap(UUID.init(uuidString:)) {
        didSet { UserDefaults.standard.set(widgetSpaceID?.uuidString, forKey: "widgetSpaceID") }
    }

    /// `dew://search` (the Search widget): a new tab with the search box ready, in the widget's space.
    func handleAppURL(_ url: URL) {
        guard url.host() == "search" else { return }
        if let id = widgetSpaceID, spaces.contains(where: { $0.id == id }) {
            selectSpace(id)
        } else if isPrivate {
            exitPrivate()   // "current space" never means private browsing from a widget
        }
        isChatOpen = false
        isManagingSpaces = false
        showCommandBar(newTab: true)
    }

    #if os(iOS)
    /// The Search widget's capsule was tapped (OpenSearchIntent): a new tab with the search box ready. Requests more
    /// than half a minute old (Dew was opened some other way since) are dropped.
    func handleWidgetSearchRequest() {
        let defaults = Self.appearanceDefaults
        let tapped = defaults.double(forKey: OpenSearchIntent.requestKey)
        guard tapped > 0 else { return }
        defaults.removeObject(forKey: OpenSearchIntent.requestKey)
        if Date().timeIntervalSince1970 - tapped < 30 { handleAppURL(URL(string: "dew://search")!) }
    }
    #endif

    /// Light or dark, or follow the system. Applies to the whole app, including web pages that have a dark version.
    var appearanceMode = AppearanceMode(rawValue: BrowserStore.appearanceDefaults.string(forKey: "appearanceMode")
                                        ?? UserDefaults.standard.string(forKey: "appearanceMode") ?? "") ?? .system {
        didSet {
            Self.appearanceDefaults.set(appearanceMode.rawValue, forKey: "appearanceMode")
            applyAppearance()
        }
    }

    /// Where the appearance choice is kept: on iOS the App Group shared with the Search widget (where earlier
    /// builds' widget buttons saved it), on the Mac the app's own settings.
    static let appearanceDefaults: UserDefaults = {
        #if os(iOS)
        UserDefaults(suiteName: "group.com.automate.dew") ?? .standard
        #else
        .standard
        #endif
    }()

    /// iOS: re-reads the saved choice when Dew comes to the front.
    func reloadAppearance() {
        let saved = AppearanceMode(rawValue: Self.appearanceDefaults.string(forKey: "appearanceMode") ?? "") ?? .system
        if saved != appearanceMode { appearanceMode = saved } else { applyAppearance() }
    }

    /// The app icon. iOS changes the Home Screen icon; the Mac can only change the Dock icon while Dew runs.
    var appIcon: AppIconChoice = {
        #if os(iOS)
        let current = UIApplication.shared.alternateIconName   // iOS remembers it; follow that
        if current == "AppIcon-Bead" { return .mono }          // Bead was retired; Mono is the nearest
        return AppIconChoice.allCases.first { $0.iconName == current } ?? .classic
        #else
        let saved = UserDefaults.standard.string(forKey: "appIcon") ?? ""
        return AppIconChoice(rawValue: saved == "bead" ? "mono" : saved) ?? .classic
        #endif
    }() {
        didSet {
            guard appIcon != oldValue else { return }
            UserDefaults.standard.set(appIcon.rawValue, forKey: "appIcon")
            applyAppIcon()
        }
    }

    /// Mac: shows the chosen icon in the Dock (call at launch too). iOS: switches the Home Screen icon.
    func applyAppIcon() {
        #if os(macOS)
        NSApp.applicationIconImage = appIcon == .classic ? nil : NSImage(named: appIcon.previewName)
        // Tells Dew's Dock tile plug-in, which keeps showing this icon once Dew has quit.
        DistributedNotificationCenter.default().postNotificationName(.init("com.automate.dew.appIcon." + appIcon.rawValue),
                                                                     object: nil, userInfo: nil, deliverImmediately: true)
        #else
        // The Search widget draws the same drop as the app icon.
        if Self.appearanceDefaults.string(forKey: "appIcon") != appIcon.rawValue {
            Self.appearanceDefaults.set(appIcon.rawValue, forKey: "appIcon")
            WidgetCenter.shared.reloadAllTimelines()
        }
        guard UIApplication.shared.supportsAlternateIcons, UIApplication.shared.alternateIconName != appIcon.iconName else { return }
        UIApplication.shared.setAlternateIconName(appIcon.iconName)
        #endif
    }

    /// When Dew is dark, show light pages (ones without their own dark mode) dark too. Updates open tabs in place.
    /// Picture in Picture: a video playing (with sound) when you switch to another tab or space carries on in a
    /// floating window you can move and resize, as in Dia; coming back to its tab puts it back in the page.
    var autoPictureInPicture = UserDefaults.standard.object(forKey: "autoPictureInPicture") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoPictureInPicture, forKey: "autoPictureInPicture") }
    }

    /// After any change of tab: the tab left behind sends its playing video to Picture in Picture; the tab arrived at
    /// takes back one it sent there.
    private func videoFollows(from left: BrowserTab?) {
        let arrived = selectedTab
        guard left !== arrived else { return }
        #if os(macOS)
        // Dew's own floating window (its buttons always do what they say; the system's can't be told apart).
        MiniPlayer.shared.tabShown(arrived)
        guard autoPictureInPicture, let left, !visibleTabIDs.contains(left.id) else { return }
        Task { await MiniPlayer.shared.open(left) { [weak self] in self?.select(left); NSApp.activate() } }
        #else
        if let view = arrived?.loadedWebView {
            Task { _ = try? await view.callAsyncJavaScript(Self.videoBackInPage, contentWorld: .defaultClient) }
        }
        guard autoPictureInPicture, let left, let view = left.loadedWebView, !visibleTabIDs.contains(left.id) else { return }
        Task { _ = try? await view.callAsyncJavaScript(Self.videoToPictureInPicture, contentWorld: .defaultClient) }
        #endif
    }

    /// The biggest video playing with sound (not a muted background loop, nor a tiny one), into Picture in Picture.
    private static let videoToPictureInPicture = """
    if (document.pictureInPictureElement) return false;
    const playing = [...document.querySelectorAll('video')].filter((v) => !v.paused && !v.ended && v.readyState > 2
      && !v.muted && v.volume > 0 && v.videoWidth > 0 && v.getBoundingClientRect().width >= 200);
    const video = playing.sort((a, b) => b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight)[0];
    if (!video) return false;
    try { await video.requestPictureInPicture(); }
    catch (e) { try { video.webkitSetPresentationMode('picture-in-picture'); } catch (e) { return false; } }
    video.dataset.dewPip = '1';
    // The window's "back to the page" button: the video keeps playing, so Dew goes to its tab (its close button
    // pauses it, and nothing happens). Dew taking it back itself is marked, so that doesn't count.
    // Decided the moment the window hands it back: still playing means "back to the page" (handing it back to a
    // page that's off screen can pause it a moment later, so waiting would read that as the close button).
    const left = () => {
      const playing = !video.paused;
      if (video.dataset.dewPipLeaving) { delete video.dataset.dewPipLeaving; return; }
      delete video.dataset.dewPip;
      if (playing) window.webkit.messageHandlers.dewPip.postMessage('return');
    };
    video.addEventListener('leavepictureinpicture', left, { once: true });
    return true;
    """

    /// Back in the page, if Dew put it in Picture in Picture (one you popped out yourself stays out).
    private static let videoBackInPage = """
    const video = document.pictureInPictureElement || [...document.querySelectorAll('video')].find((v) => v.webkitPresentationMode === 'picture-in-picture');
    if (!video || video.dataset.dewPip !== '1') return false;
    delete video.dataset.dewPip;
    // Marks this hand-back as Dew's own (not the window's button) only for a moment, so a leftover mark can never
    // swallow a later press of the button.
    video.dataset.dewPipLeaving = '1';
    setTimeout(() => { delete video.dataset.dewPipLeaving; }, 1000);
    try { await document.exitPictureInPicture(); } catch (e) { try { video.webkitSetPresentationMode('inline'); } catch (e) {} }
    return true;
    """

    var darkenPages = UserDefaults.standard.bool(forKey: "darkenPages") {
        didSet {
            UserDefaults.standard.set(darkenPages, forKey: "darkenPages")
            reinstallUserScripts()   // pages loaded from now on
            let enabled = darkenPages
            for tab in tabs {
                guard let webView = tab.loadedWebView else { continue }
                Task {
                    _ = try? await webView.callAsyncJavaScript("window.__dewDarkSet && window.__dewDarkSet(v)",
                                                               arguments: ["v": enabled], contentWorld: .defaultClient)
                }
            }
        }
    }

    /// Applies `appearanceMode` app-wide: the Mac's app appearance (every window, menu and web view), or on iOS
    /// each window's interface style (so sheets follow too). Private browsing stays dark either way.
    func applyAppearance() {
        #if os(macOS)
        NSApp.appearance = switch appearanceMode {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
        #else
        let style: UIUserInterfaceStyle = switch appearanceMode {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { window.overrideUserInterfaceStyle = style }
        }
        #endif
    }

    /// Colour the selected tab and toolbar to match the website, like Dia.
    var matchSiteColor = UserDefaults.standard.object(forKey: "matchSiteColor") as? Bool ?? true {
        didSet { UserDefaults.standard.set(matchSiteColor, forKey: "matchSiteColor") }
    }

    /// Release the web views of tabs you haven't looked at for this long (they reload when you return).
    var tabSuspension = TabSuspension(rawValue: UserDefaults.standard.integer(forKey: "tabSuspensionMinutes")) ?? .never {
        didSet {
            UserDefaults.standard.set(tabSuspension.rawValue, forKey: "tabSuspensionMinutes")
            startSuspensionTimer()
        }
    }

    /// The selected tab's site colour, if matching is on and the page has reported one.
    var siteColor: RGBColor? { matchSiteColor ? selectedTab?.themeColor : nil }

    @ObservationIgnored private lazy var themeHandler = ThemeColorHandler(store: self)
    @ObservationIgnored private lazy var autofillHandler = PasswordAutofillHandler(store: self)
    @ObservationIgnored private lazy var formHandler = FormAutofillHandler(store: self)
    @ObservationIgnored private lazy var pipHandler = PictureInPictureHandler(store: self)

    private(set) var closedTabs: [TabRecord] = []
    @ObservationIgnored private var dataStores: [UUID: WKWebsiteDataStore] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    /// Debug: `-DewDemo YES` starts with example spaces, tabs and bookmarks for screenshots. Nothing is loaded
    /// from or saved to disk, websites get private (non-persistent) storage, and iCloud sync stays off, so
    /// your real browsing is never shown or touched.
    static let isDemo = UserDefaults.standard.bool(forKey: "DewDemo")

    init() {
        if Self.isDemo { loadDemo() } else {
            load()
            if closeTabsOnQuit { closeUnpinnedTabs() }   // also covers a force quit or iOS closing Dew
            startOffPinned()
        }
        decideWelcome(firstRun: spaces.isEmpty)
        if spaces.isEmpty {
            spaces = Space.makeDefault()
            selectedSpaceID = spaces[0].id
        }
        if !spaces.contains(where: { $0.id == selectedSpaceID }) { selectedSpaceID = spaces[0].id }
        passwords.loadIfNeeded()
        chat.store = self
        isChatOpen = UserDefaults.standard.bool(forKey: "DewOpenChat")   // debug: `-DewOpenChat YES`
        if UserDefaults.standard.bool(forKey: "DewChatSample") { chat.loadSample() }
        cloudSync.snapshot = { [weak self] in self?.syncSnapshot() ?? [] }
        cloudSync.reconcileBookmarks = { [weak self] remote in self?.reconcileBookmarks(remote: remote) }
        cloudSync.commitBookmarkKeys = { [weak self] keys in self?.commitSyncedBookmarkKeys(keys) }
        if !Self.isDemo { cloudSync.start() }
        defaultBrowser.refresh()
        #if os(macOS)
        _ = extensions   // starts loading installed extensions before any page does
        #endif
        contentBlocker.onChange = { [weak self] reload in self?.applyContentBlocking(reload: reload) }
        startSuspensionTimer()
        Task {
            await runAutoClear(.launch)
            await contentBlocker.start()
        }
    }

    // MARK: Queries

    var currentSpace: Space {
        if isPrivate { return Self.privateSpace }
        return spaces.first { $0.id == selectedSpaceID } ?? spaces[0]
    }

    // MARK: Private browsing

    /// Private browsing is a built-in space that's never saved: its tabs use an in-memory WebKit store
    /// (wiped when the last private tab closes), and it records no history or recently closed tabs.
    static let privateSpaceID = UUID(uuidString: "00000000-0000-0000-0000-00000000DE00")!
    static let privateSpace = Space(id: privateSpaceID, name: "Private", colorHex: "#48484A", symbol: "eye.slash")

    var isPrivate: Bool { selectedSpaceID == Self.privateSpaceID }
    func isPrivate(_ spaceID: UUID) -> Bool { spaceID == Self.privateSpaceID }
    var hasPrivateTabs: Bool { tabs.contains { isPrivate($0.spaceID) } }

    @ObservationIgnored private var lastNormalSpaceID: UUID?

    /// Switches to private browsing, opening a blank private tab if there isn't one.
    func enterPrivate() {
        if !isPrivate { lastNormalSpaceID = selectedSpaceID }
        selectedSpaceID = Self.privateSpaceID
        commandBar = nil
        if !hasPrivateTabs { newTab(url: nil, in: Self.privateSpaceID) }
    }

    func exitPrivate() {
        selectSpace(lastNormalSpaceID.flatMap { id in spaces.first { $0.id == id }?.id } ?? spaces[0].id)
    }

    /// Closes every private tab, which also wipes private cookies and site data.
    func closeAllPrivateTabs() {
        for tab in tabs where isPrivate(tab.spaceID) { close(tab) }
        if isPrivate { exitPrivate() }
    }

    func orderedTabs(in spaceID: UUID) -> [BrowserTab] {
        let inSpace = tabs.filter { $0.spaceID == spaceID }
        return inSpace.filter(\.isPinned) + inSpace.filter { !$0.isPinned }
    }

    var orderedTabs: [BrowserTab] { orderedTabs(in: selectedSpaceID) }
    var pinnedTabs: [BrowserTab] { tabs.filter { $0.spaceID == selectedSpaceID && $0.isPinned } }
    var unpinnedTabs: [BrowserTab] { tabs.filter { $0.spaceID == selectedSpaceID && !$0.isPinned } }

    var selectedTab: BrowserTab? {
        guard let id = selectedTabIDs[selectedSpaceID] else { return nil }
        return tabs.first { $0.id == id }
    }

    func isSelected(_ tab: BrowserTab) -> Bool { selectedTabIDs[tab.spaceID] == tab.id && tab.spaceID == selectedSpaceID }

    func suggestions(for query: String) -> [Suggestion] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            return history.lazy.filter { $0.spaceID == self.selectedSpaceID }.prefix(6).map(Suggestion.history)
        }
        var results: [Suggestion] = []
        if let resolved = URLInput.resolve(query) {
            let label = resolved.isSearch ? query : resolved.url.absoluteString
            results.append(.go(resolved.url, label: label, isSearch: resolved.isSearch))
        }
        let matches = { (title: String, url: URL?) in
            title.localizedCaseInsensitiveContains(query) || (url?.absoluteString.localizedCaseInsensitiveContains(query) ?? false)
        }
        let openTabs = orderedTabs.filter { matches($0.title, $0.url) }.prefix(4)
        results += openTabs.map(Suggestion.tab)
        var openURLs = Set(openTabs.compactMap(\.url))
        let marks = currentBookmarks.filter { !openURLs.contains($0.url) && matches($0.title, $0.url) }.prefix(4)
        results += marks.map(Suggestion.bookmark)
        openURLs.formUnion(marks.map(\.url))
        // History is newest first: the 200 most recent matches are plenty to rank (a short query matches nearly
        // everything, and this runs on every keystroke).
        let past = history.lazy
            .filter { $0.spaceID == self.selectedSpaceID && !openURLs.contains($0.url) && matches($0.title, $0.url) }
            .prefix(200)
            .sorted { ($0.visitCount, $0.lastVisited) > ($1.visitCount, $1.lastVisited) }
            .prefix(6)
        results += past.map(Suggestion.history)
        return results
    }

    // MARK: Tabs

    @discardableResult
    func newTab(url: URL?, in spaceID: UUID? = nil, after anchor: BrowserTab? = nil, select: Bool = true) -> BrowserTab {
        let tab = BrowserTab(spaceID: spaceID ?? selectedSpaceID, url: url, store: self)
        insert(tab, after: anchor)
        if select { self.select(tab) }
        setNeedsSave()
        return tab
    }

    /// Opening Dew doesn't land on a pinned tab (whatever you opened next would replace its page): an empty tab
    /// instead, one already open if there is one.
    private func startOffPinned() {
        guard let tab = selectedTab, tab.isPinned else { return }
        if let empty = unpinnedTabs.first(where: isBlank) { select(empty) } else { newTab(url: nil) }
    }

    /// Opens Dew's new tab page in a fresh tab (or stays on the current one if it's already blank).
    func newBlankTab() {
        commandBar = nil
        if let tab = selectedTab, tab.url == nil, tab.loadedWebView == nil { return }
        newTab(url: nil)
    }

    /// The guide (GIFs and how-tos), from GitHub Pages: updating it there updates it in the app, with no new build.
    static let guideURL = URL(string: "https://benjustjammin.github.io/dewBrowser/guide.html")!

    /// Dew's own History page, shown in a tab (Mac).
    static let historyURL = URL(string: "dew://history")!

    /// ⌘Y: the History tab of the current space, opened if there isn't one.
    func showHistory() {
        if let tab = orderedTabs.first(where: { $0.url == Self.historyURL }) { select(tab); return }
        newTab(url: Self.historyURL, after: selectedTab)
    }

    func isBlank(_ tab: BrowserTab?) -> Bool {
        guard let tab else { return true }
        return tab.url == nil && tab.loadedWebView == nil
    }

    func openPopup(configuration: WKWebViewConfiguration, from opener: BrowserTab) -> BrowserTab {
        let tab = BrowserTab(spaceID: opener.spaceID, url: nil, store: self, popupConfiguration: configuration)
        tab.openerID = opener.id
        insert(tab, after: opener)
        select(tab)
        return tab
    }

    private func insert(_ tab: BrowserTab, after anchor: BrowserTab?) {
        if let anchor, let index = tabs.firstIndex(where: { $0 === anchor }) {
            tabs.insert(tab, at: index + 1)
        } else {
            tabs.append(tab)
        }
        #if os(macOS)
        extensions.didOpen(tab)
        #endif
    }

    // MARK: Tab suspension

    @ObservationIgnored private var suspensionTask: Task<Void, Never>?

    private func startSuspensionTimer() {
        suspensionTask?.cancel()
        guard let limit = tabSuspension.interval else { return }
        suspensionTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.suspendIdleTabs(olderThan: limit)
            }
        }
    }

    /// Tabs being shown right now: the selected tab, plus the rest of its split.
    private var visibleTabIDs: Set<UUID> {
        guard let tab = selectedTab else { return [] }
        return Set(split(containing: tab.id)?.tabIDs ?? [tab.id])
    }

    func suspendIdleTabs(olderThan limit: TimeInterval) async {
        let now = Date()
        let visible = visibleTabIDs
        for tab in tabs where tab.loadedWebView != nil {
            if visible.contains(tab.id) { tab.lastActive = now; continue }
            guard now.timeIntervalSince(tab.lastActive) > limit else { continue }
            await tab.suspendIfIdle()
        }
    }

    func select(_ tab: BrowserTab) {
        // The tabs being left count as active until now, so the idle clock starts from here.
        let leaving = visibleTabIDs
        for other in tabs where leaving.contains(other.id) { other.lastActive = Date() }
        #if os(macOS)
        let previous = selectedTab
        #endif
        if selectedSpaceID != tab.spaceID { selectedSpaceID = tab.spaceID }
        selectedTabIDs[tab.spaceID] = tab.id
        #if os(macOS)
        if previous !== tab { extensions.didActivate(tab, previous: previous) }
        #endif
        isEditingAddress = false
        setNeedsSave()
    }

    /// A pinned tab keeps its page: anything opened from it goes in a new tab.
    func open(_ url: URL, inNewTab: Bool) {
        if !inNewTab, let tab = selectedTab, !tab.isPinned { tab.load(url) } else { newTab(url: url) }
        commandBar = nil
        isEditingAddress = false
    }

    /// Closes a tab. A pinned tab isn't removed, like Dia's: it's put away (unloaded, back at the page it was pinned
    /// on) and stays pinned; unpin it to remove it.
    func close(_ tab: BrowserTab, remember: Bool = true) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        #if os(macOS)
        if MiniPlayer.shared.tab === tab { MiniPlayer.shared.close(pausing: false) }   // its video goes with it
        #endif
        if tab.isPinned {
            moveSelection(awayFrom: tab, splitMates: [])
            tab.putAway()
            setNeedsSave()
            return
        }
        let splitMates = split(containing: tab.id)?.tabIDs.filter { $0 != tab.id } ?? []
        removeFromSplit(tab)
        detachFromGroup(tab)
        moveSelection(awayFrom: tab, splitMates: splitMates)
        if remember && tab.url != nil && !isPrivate(tab.spaceID) {
            closedTabs.append(tab.record)
            if closedTabs.count > 50 { closedTabs.removeFirst() }
        }
        tabs.remove(at: index)
        #if os(macOS)
        extensions.didClose(tab)
        #endif
        tab.tearDown()
        // Last private tab closed: drop the in-memory store, so the next private tab starts clean.
        // Closing the last one also leaves private browsing, like closing a private window.
        if isPrivate(tab.spaceID) && !hasPrivateTabs {
            dataStores[Self.privateSpaceID] = nil
            if isPrivate { exitPrivate() }
        }
        setNeedsSave()
    }

    /// What to show instead of `tab`: its split partner, the tab that opened it, or a neighbour. A pinned tab being
    /// put away hands over to an unpinned tab, or the new tab page, rather than waking another pinned one.
    private func moveSelection(awayFrom tab: BrowserTab, splitMates: [UUID]) {
        guard selectedTabIDs[tab.spaceID] == tab.id else { return }
        if let mate = splitMates.first { selectedTabIDs[tab.spaceID] = mate; return }
        let ordered = orderedTabs(in: tab.spaceID).filter { $0 === tab || !tab.isPinned || !$0.isPinned }
        let position = ordered.firstIndex { $0 === tab } ?? 0
        let opener = tab.openerID.flatMap { id in ordered.first { $0.id == id && $0 !== tab } }
        let neighbour = ordered.indices.contains(position + 1) ? ordered[position + 1]
            : ordered.indices.contains(position - 1) ? ordered[position - 1] : nil
        selectedTabIDs[tab.spaceID] = (opener ?? neighbour)?.id
    }

    func closeSelectedTab() {
        if commandBar != nil { commandBar = nil } else if let tab = selectedTab { close(tab) }
    }

    func reopenClosedTab() {
        while let record = closedTabs.popLast() {
            guard spaces.contains(where: { $0.id == record.spaceID }) else { continue }
            let tab = BrowserTab(record: record, store: self)
            tabs.append(tab)
            select(tab)
            return
        }
    }

    /// Brings back particular closed tabs (Chat's Undo), in place of reopening the most recent one.
    func reopen(_ records: [TabRecord]) {
        for record in records {
            guard spaces.contains(where: { $0.id == record.spaceID }), !tabs.contains(where: { $0.id == record.id }) else { continue }
            closedTabs.removeAll { $0.id == record.id }
            tabs.append(BrowserTab(record: record, store: self))
        }
        setNeedsSave()
    }

    func togglePin(_ tab: BrowserTab) {
        removeFromSplit(tab)
        detachFromGroup(tab)
        tab.isPinned.toggle()
        setNeedsSave()
    }

    func duplicate(_ tab: BrowserTab) {
        newTab(url: tab.url, in: tab.spaceID, after: tab)
    }

    /// Spaces don't share cookies, so "moving" a tab means reopening its URL in the other space.
    func open(_ tab: BrowserTab, inSpace spaceID: UUID) {
        newTab(url: tab.url, in: spaceID)
    }

    func selectTab(number: Int) {
        let ordered = orderedTabs
        guard !ordered.isEmpty else { return }
        select(number >= 9 ? ordered[ordered.count - 1] : ordered[min(number, ordered.count) - 1])
    }

    func selectAdjacentTab(_ offset: Int) {
        let ordered = orderedTabs
        guard !ordered.isEmpty else { return }
        let current = selectedTab.flatMap { tab in ordered.firstIndex { $0 === tab } } ?? 0
        select(ordered[(current + offset + ordered.count) % ordered.count])
    }

    func moveTab(_ tab: BrowserTab, before target: BrowserTab) {
        guard tab !== target, let from = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: from)
        let to = tabs.firstIndex { $0 === target } ?? tabs.count
        tabs.insert(tab, at: to)
        tab.isPinned = target.isPinned
        regroupAfterMove(tab, before: target)
        setNeedsSave()
    }

    /// A tab dragged past the last one: to the end of the unpinned tabs, out of any group.
    func moveTabToEnd(_ tab: BrowserTab) {
        guard let from = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: from)
        let last = tabs.lastIndex { $0.spaceID == tab.spaceID } ?? tabs.count - 1
        tabs.insert(tab, at: min(last + 1, tabs.count))
        tab.isPinned = false
        detachFromGroup(tab)
        setNeedsSave()
    }

    /// Moves `tab` to just after `anchor` in the tab order (used to keep groups together).
    func place(_ tab: BrowserTab, after anchor: BrowserTab) {
        guard tab !== anchor, let from = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: from)
        let to = (tabs.firstIndex { $0 === anchor } ?? tabs.count - 1) + 1
        tabs.insert(tab, at: min(to, tabs.count))
    }

    // MARK: Split view

    func split(containing tabID: UUID) -> TabSplit? {
        splits.first { $0.tabIDs.contains(tabID) }
    }

    /// The split being shown (the one containing the selected tab), with its tabs in order.
    var selectedSplit: (split: TabSplit, tabs: [BrowserTab])? {
        guard let tab = selectedTab, let split = split(containing: tab.id) else { return nil }
        let members = split.tabIDs.compactMap { id in tabs.first { $0.id == id } }
        return members.count >= 2 ? (split, members) : nil
    }

    func canSplit(_ tab: BrowserTab, beside anchor: BrowserTab?) -> Bool {
        guard let anchor, tab !== anchor, tab.spaceID == anchor.spaceID, !anchor.isPinned else { return false }
        if let existing = split(containing: anchor.id) {
            return !existing.tabIDs.contains(tab.id) && existing.tabIDs.count < TabSplit.maxPanes
        }
        return true
    }

    /// Shows `tab` beside `anchor` (joining the anchor's split, or making a new one) and focuses it.
    func addToSplit(_ tab: BrowserTab, beside anchor: BrowserTab) {
        guard canSplit(tab, beside: anchor) else { return }
        removeFromSplit(tab)
        tab.isPinned = false
        if let index = splits.firstIndex(where: { $0.tabIDs.contains(anchor.id) }) {
            let position = (splits[index].tabIDs.firstIndex(of: anchor.id) ?? splits[index].tabIDs.count - 1) + 1
            splits[index].tabIDs.insert(tab.id, at: position)
            splits[index].fractions = TabSplit.equal(splits[index].tabIDs.count)
        } else {
            splits.append(TabSplit(tabIDs: [anchor.id, tab.id], fractions: TabSplit.equal(2)))
        }
        // Keep the split's tabs next to each other in the strip.
        if let from = tabs.firstIndex(where: { $0 === tab }) {
            tabs.remove(at: from)
            let to = (tabs.firstIndex { $0 === anchor } ?? tabs.count - 1) + 1
            tabs.insert(tab, at: min(to, tabs.count))
        }
        select(tab)
        setNeedsSave()
    }

    func removeFromSplit(_ tab: BrowserTab) {
        guard let index = splits.firstIndex(where: { $0.tabIDs.contains(tab.id) }) else { return }
        splits[index].tabIDs.removeAll { $0 == tab.id }
        if splits[index].tabIDs.count < 2 {
            splits.remove(at: index)
        } else {
            splits[index].fractions = TabSplit.equal(splits[index].tabIDs.count)
        }
        setNeedsSave()
    }

    func separateSplit(containing tab: BrowserTab) {
        splits.removeAll { $0.tabIDs.contains(tab.id) }
        setNeedsSave()
    }

    /// Opens a blank tab beside the current one.
    func newSplitTab() {
        guard let anchor = selectedTab, !anchor.isPinned else { newBlankTab(); return }
        let tab = BrowserTab(spaceID: anchor.spaceID, url: nil, store: self)
        tabs.append(tab)
        addToSplit(tab, beside: anchor)
    }

    func setFractions(_ fractions: [Double], for splitID: UUID) {
        guard let index = splits.firstIndex(where: { $0.id == splitID }) else { return }
        splits[index].fractions = fractions
        setNeedsSave()
    }

    // MARK: iCloud tabs & Handoff

    /// This device's open tabs per space, for iCloud (private browsing is never included).
    func syncSnapshot() -> [DeviceSession.SpaceTabs] {
        spaces.compactMap { space in
            let tabs = orderedTabs(in: space.id).compactMap { tab -> DeviceSession.SyncedTab? in
                guard let url = tab.url, url.scheme?.hasPrefix("http") == true else { return nil }
                return DeviceSession.SyncedTab(url: url, title: tab.displayTitle, faviconURL: tab.faviconURL)
            }
            return tabs.isEmpty ? nil : DeviceSession.SpaceTabs(name: space.name, colorHex: space.colorHex, tabs: tabs)
        }
    }

    /// Where a tab from another device opens: the space with the same name here, else the current one.
    private func spaceID(matching name: String) -> UUID {
        if isPrivate { return selectedSpaceID }
        return spaces.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }?.id ?? selectedSpaceID
    }

    func openRemote(_ tab: DeviceSession.SyncedTab, fromSpace spaceName: String) {
        let target = spaceID(matching: spaceName)
        let new = newTab(url: tab.url, in: target)
        new.title = tab.title
        new.faviconURL = tab.faviconURL
    }

    /// Opens a whole space's tabs from another device.
    func openAll(_ space: DeviceSession.SpaceTabs) {
        let target = spaceID(matching: space.name)
        var last: BrowserTab?
        for tab in space.tabs {
            let new = newTab(url: tab.url, in: target, select: false)
            new.title = tab.title
            new.faviconURL = tab.faviconURL
            last = new
        }
        if let last { select(last) }
    }

    /// The page to offer via Handoff (never in private browsing).
    var handoffURL: URL? {
        guard !isPrivate, let url = selectedTab?.url, url.scheme?.hasPrefix("http") == true else { return nil }
        return url
    }

    static let handoffActivityType = "com.local.dew.page"

    // MARK: iCloud bookmark sync

    /// Bookmarks as iCloud sees them, keyed by space name + URL (space IDs differ between devices).
    private func syncedBookmarks() -> [SyncedBookmark] {
        var result: [SyncedBookmark] = []
        for space in spaces {
            for (order, bookmark) in bookmarks.filter({ $0.spaceID == space.id }).enumerated() {
                result.append(SyncedBookmark(spaceName: space.name, spaceColor: space.colorHex, spaceSymbol: space.symbol,
                                             title: bookmark.title, url: bookmark.url, faviconURL: bookmark.faviconURL,
                                             order: Double(order), modified: bookmark.modified ?? .distantPast))
            }
        }
        return result
    }

    /// Bookmarks known to be in iCloud, per iCloud environment (see CloudSync.environment): a bookmark missing from
    /// iCloud is only taken as deleted elsewhere if this environment had it before.
    private var syncedBookmarkKeys: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "syncedBookmarkKeys-" + CloudSync.environment) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "syncedBookmarkKeys-" + CloudSync.environment) }
    }

    /// Merges iCloud's bookmarks with ours. A bookmark missing on one side counts as deleted only if
    /// this device had already confirmed syncing it (`syncedBookmarkKeys`); otherwise it's new and is
    /// copied across. Returns what to upload/delete and the keys to remember once that succeeds.
    func reconcileBookmarks(remote: [SyncedBookmark]) -> (save: [SyncedBookmark], delete: [String], keys: Set<String>) {
        // An iCloud with no bookmarks at all is a new or reset store, not "everything was deleted elsewhere":
        // this device's bookmarks go up rather than being removed.
        let known = remote.isEmpty ? [] : syncedBookmarkKeys
        // Sync never removes many bookmarks at once by itself (a reset iCloud, or a device that lost its data, looks
        // just like "everything was deleted"): those are held, and you're asked (`bookmarkSyncQuestion`).
        let approved = approvedCloudDeletes
        approvedCloudDeletes = []
        let localNow = Dictionary(syncedBookmarks().map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let remoteNow = Dictionary(remote.map { ($0.key, $0) }, uniquingKeysWith: { a, b in a.modified >= b.modified ? a : b })
        let goneThere = localNow.filter { remoteNow[$0.key] == nil && known.contains($0.key) }.map(\.value)
        let goneHere = remoteNow.filter { localNow[$0.key] == nil && known.contains($0.key) && !approved.contains($0.key) }.map(\.value)
        func isMass(_ count: Int, of total: Int) -> Bool { count >= 5 || (count >= 2 && count == total) }
        let holdThere = isMass(goneThere.count, of: localNow.count)
        let holdHere = isMass(goneHere.count, of: remoteNow.count)
        if (holdThere || holdHere) && bookmarkSyncQuestion == nil {
            bookmarkSyncQuestion = BookmarkSyncQuestion(goneElsewhere: holdThere ? goneThere : [], goneHere: holdHere ? goneHere : [])
        }
        let held = Set((holdThere ? goneThere : []).map(\.key) + (holdHere ? goneHere : []).map(\.key))
        if !goneThere.isEmpty && !holdThere { backUpBookmarks(force: true) }   // before sync removes any here
        let remoteByKey = Dictionary(remote.map { ($0.key, $0) }, uniquingKeysWith: { a, b in a.modified >= b.modified ? a : b })
        var localByKey = Dictionary(syncedBookmarks().map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var save: [SyncedBookmark] = []
        var delete: [String] = []
        var changed = false

        for item in remoteByKey.values.sorted(by: { $0.order < $1.order }) {
            if let local = localByKey[item.key] {
                guard local.title != item.title || local.faviconURL != item.faviconURL else { continue }
                if item.modified > local.modified {
                    updateLocalBookmark(item)
                    localByKey[item.key] = item
                    changed = true
                } else {
                    save.append(local)
                }
            } else if held.contains(item.key) {
                continue                                  // waiting for your answer
            } else if known.contains(item.key) {
                delete.append(item.key)                  // deleted on this device
            } else {
                addLocalBookmark(item)                    // new from another device
                localByKey[item.key] = item
                changed = true
            }
        }
        for (key, local) in localByKey where remoteByKey[key] == nil {
            if held.contains(key) {
                continue                                  // waiting for your answer
            } else if known.contains(key) {
                removeLocalBookmark(local)                // deleted on another device
                localByKey[key] = nil
                changed = true
            } else {
                save.append(local)                        // new here
            }
        }
        if changed { setNeedsSave() }
        // Held ones stay "known", so they're asked about again rather than quietly resolved.
        return (save, delete, Set(localByKey.keys).union(held))
    }

    /// iCloud would remove many bookmarks at once: what, waiting for you to say Remove or Keep.
    var bookmarkSyncQuestion: BookmarkSyncQuestion?
    /// Cloud deletions you approved, carried out at the next sync.
    @ObservationIgnored private var approvedCloudDeletes: Set<String> = []

    /// Your answer to `bookmarkSyncQuestion`. Remove applies the deletions (after a backup); Keep brings everything
    /// back on both sides.
    func answerBookmarkSync(remove: Bool) {
        guard let question = bookmarkSyncQuestion else { return }
        bookmarkSyncQuestion = nil
        if remove {
            backUpBookmarks(force: true)
            question.goneElsewhere.forEach(removeLocalBookmark)
            approvedCloudDeletes = Set(question.goneHere.map(\.key))
        } else {
            question.goneHere.forEach(addLocalBookmark)                                       // back on this device
            syncedBookmarkKeys.subtract(question.goneElsewhere.map(\.key))                   // re-uploaded as new
        }
        cloudSync.bookmarksChanged = true
        setNeedsSave()
    }

    func commitSyncedBookmarkKeys(_ keys: Set<String>) { syncedBookmarkKeys = keys }


    // MARK: Bookmark backups

    /// Snapshots of your bookmarks (newest 10), taken at most hourly while they change, and always before sync removes
    /// any. Settings › General › Restore Bookmarks adds back whatever's missing from one.
    struct BookmarkBackup: Codable, Identifiable {
        struct Entry: Codable { var spaceID: UUID; var spaceName: String; var title: String; var url: URL; var faviconURL: URL? }
        var date: Date
        var entries: [Entry]
        var id: Date { date }
    }

    private static var backupFolder: URL { stateURL.deletingLastPathComponent().appending(path: "Bookmark Backups", directoryHint: .isDirectory) }

    func bookmarkBackups() -> [BookmarkBackup] {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.backupFolder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { try? JSONDecoder().decode(BookmarkBackup.self, from: Data(contentsOf: $0)) }.sorted { $0.date > $1.date }
    }

    func backUpBookmarks(force: Bool = false) {
        guard !Self.isDemo, !bookmarks.isEmpty else { return }
        let entries = bookmarks.map { bookmark in
            BookmarkBackup.Entry(spaceID: bookmark.spaceID, spaceName: spaces.first { $0.id == bookmark.spaceID }?.name ?? "",
                                 title: bookmark.title, url: bookmark.url, faviconURL: bookmark.faviconURL)
        }
        let existing = bookmarkBackups()
        if let latest = existing.first {
            let same = Set(latest.entries.map { "\($0.spaceID)|\($0.url)" }) == Set(entries.map { "\($0.spaceID)|\($0.url)" })
            if same || (!force && Date().timeIntervalSince(latest.date) < 3600) { return }
        }
        try? FileManager.default.createDirectory(at: Self.backupFolder, withIntermediateDirectories: true)
        let backup = BookmarkBackup(date: .now, entries: entries)
        let name = "\(Int(backup.date.timeIntervalSince1970)).json"
        try? JSONEncoder().encode(backup).write(to: Self.backupFolder.appending(path: name), options: .atomic)
        for old in existing.dropFirst(9) {
            try? FileManager.default.removeItem(at: Self.backupFolder.appending(path: "\(Int(old.date.timeIntervalSince1970)).json"))
        }
    }

    /// Adds back the bookmarks from `backup` that aren't here now (in their space, or the current one if it's gone).
    /// Returns how many came back.
    @discardableResult
    func restore(_ backup: BookmarkBackup) -> Int {
        var added = 0
        for entry in backup.entries {
            let space = spaces.first { $0.id == entry.spaceID }
                ?? spaces.first { $0.name.localizedCaseInsensitiveCompare(entry.spaceName) == .orderedSame } ?? currentSpace
            guard !bookmarks.contains(where: { $0.spaceID == space.id && $0.url == entry.url }) else { continue }
            bookmarks.append(Bookmark(spaceID: space.id, title: entry.title, url: entry.url, faviconURL: entry.faviconURL, modified: .now))
            added += 1
        }
        if added > 0 { setNeedsSave() }
        return added
    }

    private func space(named name: String, color: String, symbol: String) -> Space {
        if let existing = spaces.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) { return existing }
        let space = Space(name: name, colorHex: color, symbol: symbol)
        spaces.append(space)
        return space
    }

    private func addLocalBookmark(_ item: SyncedBookmark) {
        let target = space(named: item.spaceName, color: item.spaceColor, symbol: item.spaceSymbol)
        bookmarks.append(Bookmark(spaceID: target.id, title: item.title, url: item.url,
                                  faviconURL: item.faviconURL, modified: item.modified))
    }

    private func updateLocalBookmark(_ item: SyncedBookmark) {
        guard let space = spaces.first(where: { $0.name.localizedCaseInsensitiveCompare(item.spaceName) == .orderedSame }),
              let index = bookmarks.firstIndex(where: { $0.spaceID == space.id && $0.url == item.url }) else { return }
        bookmarks[index].title = item.title
        bookmarks[index].faviconURL = item.faviconURL ?? bookmarks[index].faviconURL
        bookmarks[index].modified = item.modified
    }

    private func removeLocalBookmark(_ item: SyncedBookmark) {
        guard let space = spaces.first(where: { $0.name.localizedCaseInsensitiveCompare(item.spaceName) == .orderedSame }) else { return }
        bookmarks.removeAll { $0.spaceID == space.id && $0.url == item.url }
    }

    // MARK: Command bar

    func showCommandBar(newTab: Bool) {
        let text = newTab ? "" : selectedTab?.url?.absoluteString ?? ""
        commandBar = CommandBarState(text: text, opensInNewTab: newTab || selectedTab == nil)
    }

    func focusAddress() {
        if selectedTab == nil { showCommandBar(newTab: true); return }
        isEditingAddress = true
        addressFocusRequest += 1
    }

    // MARK: Address completion

    /// This space's sites, most visited first (history, bookmarks and open tabs), built when first needed and
    /// dropped when history, bookmarks or the space change.
    @ObservationIgnored private var completionSites: (space: UUID, sites: [String])?

    /// The site to complete what's typed to ("git" → "github.com"), or nil for searches, paths and full addresses.
    func addressCompletion(for typed: String) -> String? {
        let text = typed.lowercased()
        guard !text.isEmpty, !text.contains(" "), !text.contains("/"), !text.contains(":") else { return nil }
        let www = text.hasPrefix("www.")
        let bare = www ? String(text.dropFirst(4)) : text
        guard !bare.isEmpty, let site = sitesForCompletion().first(where: { $0.hasPrefix(bare) && $0.count > bare.count })
        else { return nil }
        return www ? "www." + site : site
    }

    /// Forgets the site list (call when editing starts, so newly opened tabs count).
    func refreshCompletions() { completionSites = nil }

    private func sitesForCompletion() -> [String] {
        if let cached = completionSites, cached.space == selectedSpaceID { return cached.sites }
        var score: [String: Int] = [:]
        func add(_ url: URL?, _ weight: Int) {
            guard let url, url.scheme?.hasPrefix("http") == true, var host = url.host()?.lowercased() else { return }
            if host.hasPrefix("www.") { host.removeFirst(4) }
            score[host, default: 0] += weight
        }
        for entry in history where entry.spaceID == selectedSpaceID { add(entry.url, entry.visitCount) }
        for bookmark in bookmarks where bookmark.spaceID == selectedSpaceID { add(bookmark.url, 5) }
        for tab in orderedTabs { add(tab.url, 3) }
        let sites = score.sorted { $0.value > $1.value }.map(\.key)
        completionSites = (selectedSpaceID, sites)
        return sites
    }

    // MARK: Spaces

    func selectSpace(_ id: UUID) {
        guard spaces.contains(where: { $0.id == id }) || isPrivate(id) else { return }
        if isPrivate(id) && !isPrivate { lastNormalSpaceID = selectedSpaceID }
        selectedSpaceID = id
        commandBar = nil
        isEditingAddress = false
        setNeedsSave()
    }

    func selectAdjacentSpace(_ offset: Int) {
        guard let index = spaces.firstIndex(where: { $0.id == selectedSpaceID }) else {
            selectSpace(spaces[0].id)   // from private browsing, go back to the first space
            return
        }
        selectSpace(spaces[(index + offset + spaces.count) % spaces.count].id)
    }

    func rename(_ spaceID: UUID, to name: String) {
        guard let index = spaces.firstIndex(where: { $0.id == spaceID }) else { return }
        spaces[index].name = name
        setNeedsSave()
    }

    func moveSpaces(from source: IndexSet, to destination: Int) {
        spaces.move(fromOffsets: source, toOffset: destination)
        setNeedsSave()
    }

    func tab(for webView: WKWebView) -> BrowserTab? {
        tabs.first { $0.loadedWebView === webView }
    }

    func selectSpace(number: Int) {
        guard spaces.indices.contains(number - 1) else { return }
        selectSpace(spaces[number - 1].id)
    }

    func beginNewSpace() {
        let color = Space.palette.first { hex in !spaces.contains { $0.colorHex == hex } } ?? Space.palette[0]
        spaceEditor = SpaceEditorState(space: Space(name: "", colorHex: color, symbol: "star.fill"), isNew: true)
    }

    func beginEditing(_ space: Space) {
        spaceEditor = SpaceEditorState(space: space, isNew: false)
    }

    func save(_ space: Space) {
        if let index = spaces.firstIndex(where: { $0.id == space.id }) {
            spaces[index] = space
        } else {
            spaces.append(space)
            selectSpace(space.id)
        }
        setNeedsSave()
    }

    /// Deletes the space, its tabs and history, and wipes its cookies/logins from disk.
    func delete(_ space: Space) {
        guard spaces.count > 1 else { return }
        for tab in tabs where tab.spaceID == space.id {
            #if os(macOS)
            extensions.didClose(tab)
            #endif
            tab.tearDown()
        }
        let removedIDs = Set(tabs.filter { $0.spaceID == space.id }.map(\.id))
        splits.removeAll { !removedIDs.isDisjoint(with: $0.tabIDs) }
        groups.removeAll { $0.spaceID == space.id }
        tabs.removeAll { $0.spaceID == space.id }
        history.removeAll { $0.spaceID == space.id }
        bookmarks.removeAll { $0.spaceID == space.id }
        passwords.deleteAll(in: space.id)
        closedTabs.removeAll { $0.spaceID == space.id }
        selectedTabIDs[space.id] = nil
        spaces.removeAll { $0.id == space.id }
        if selectedSpaceID == space.id { selectedSpaceID = spaces[0].id }
        dataStores[space.id] = nil
        setNeedsSave()
        Task {
            // The store can only be removed once no web view uses it; give WebKit a moment to release it.
            try? await Task.sleep(for: .seconds(1))
            try? await WKWebsiteDataStore.remove(forIdentifier: space.id)
        }
    }

    func dataStore(for spaceID: UUID) -> WKWebsiteDataStore {
        if let store = dataStores[spaceID] { return store }
        let store = isPrivate(spaceID) || Self.isDemo ? WKWebsiteDataStore.nonPersistent() : WKWebsiteDataStore(forIdentifier: spaceID)
        dataStores[spaceID] = store
        return store
    }

    #if os(macOS)
    /// Chrome extensions (Mac).
    @ObservationIgnored lazy var extensions = ExtensionManager(store: self)
    #endif

    func makeConfiguration(for spaceID: UUID) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        #if os(macOS)
        if !isPrivate(spaceID) { configuration.webExtensionController = extensions.controller }
        #endif
        configuration.websiteDataStore = dataStore(for: spaceID)
        configuration.applicationNameForUserAgent = Self.safariUserAgentSuffix
        configuration.preferences.isElementFullscreenEnabled = true
        #if os(macOS)
        // Picture in Picture is off in a Mac app's web views unless turned on (not public API, so asked for carefully):
        // sites' own PiP buttons, and Dew's for videos left playing.
        if configuration.preferences.responds(to: NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")) {
            configuration.preferences.setValue(true, forKey: "allowsPictureInPictureMediaPlayback")
        }
        #else
        configuration.allowsPictureInPictureMediaPlayback = true
        #endif
        let content = WKUserContentController()
        installUserScripts(into: content)
        content.add(themeHandler, contentWorld: .defaultClient, name: ThemeColorHandler.name)
        content.add(autofillHandler, contentWorld: .defaultClient, name: PasswordAutofillHandler.name)
        content.add(formHandler, contentWorld: .defaultClient, name: FormAutofillHandler.name)
        content.add(pipHandler, contentWorld: .defaultClient, name: PictureInPictureHandler.name)
        #if os(macOS)
        content.add(ContextLinkHandler(), contentWorld: .defaultClient, name: ContextLinkHandler.name)
        #endif
        if let list = contentBlocker.activeRuleList { content.add(list) }
        configuration.userContentController = content
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        return configuration
    }

    /// Dew's page scripts (site colour, password autofill, cookie banners), all in Dew's own JS world.
    private func installUserScripts(into content: WKUserContentController) {
        // JSON responses shown pretty-printed (does nothing on other pages).
        content.addUserScript(WKUserScript(source: JSONViewer.script, injectionTime: .atDocumentEnd,
                                           forMainFrameOnly: true, in: .defaultClient))
        content.addUserScript(WKUserScript(source: ThemeColorHandler.script, injectionTime: .atDocumentEnd,
                                           forMainFrameOnly: true, in: .defaultClient))
        content.addUserScript(WKUserScript(source: PasswordAutofillHandler.script, injectionTime: .atDocumentEnd,
                                           forMainFrameOnly: true, in: .defaultClient))
        // Cards and addresses: every frame, as card fields often sit in the payment provider's (Stripe's…).
        content.addUserScript(WKUserScript(source: FormAutofillHandler.script, injectionTime: .atDocumentEnd,
                                           forMainFrameOnly: false, in: .defaultClient))
        // Darken pages: at document start, so it's ready before the page first paints.
        content.addUserScript(WKUserScript(source: DarkPages.script(enabled: darkenPages), injectionTime: .atDocumentStart,
                                           forMainFrameOnly: true, in: .defaultClient))
        #if os(macOS)
        // All frames, so links inside iframes get Dew's right-click actions too.
        content.addUserScript(WKUserScript(source: ContextLinkHandler.script, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: false, in: .defaultClient))
        #endif
        if let cookies = CookieBanners.script(mode: cookieBannerMode) {
            // All frames: some consent banners live in iframes. From the start, so banners are answered as they appear.
            content.addUserScript(WKUserScript(source: cookies, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: false, in: .defaultClient))
        }
    }

    /// Applies a changed cookie-banner setting to open tabs (from their next page load).
    private func reinstallUserScripts() {
        for tab in tabs {
            guard let content = tab.loadedWebView?.configuration.userContentController else { continue }
            content.removeAllUserScripts()
            installUserScripts(into: content)
        }
    }

    /// Without "Version/x Safari/x" some sites (Google sign-in among them) treat WKWebView as an unsupported browser.
    private static let safariUserAgentSuffix: String = {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        #if os(macOS)
        let safari = major >= 26 ? major : major + 3
        #else
        let safari = major
        #endif
        return "Version/\(safari).0 Safari/605.1.15"
    }()

    // MARK: History

    func recordVisit(_ tab: BrowserTab) {
        guard !isPrivate(tab.spaceID), let url = tab.url, url.scheme?.hasPrefix("http") == true else { return }
        if let index = history.firstIndex(where: { $0.spaceID == tab.spaceID && $0.url == url }) {
            var entry = history.remove(at: index)
            entry.title = tab.title.isEmpty ? entry.title : tab.title
            entry.lastVisited = .now
            entry.visitCount += 1
            history.insert(entry, at: 0)
        } else {
            history.insert(HistoryEntry(spaceID: tab.spaceID, url: url, title: tab.title, lastVisited: .now, visitCount: 1), at: 0)
            if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
        }
        setNeedsSave()
    }

    var recentlyClosed: [TabRecord] { closedTabs.reversed().filter { $0.spaceID == selectedSpaceID } }

    func reopen(_ record: TabRecord) {
        closedTabs.removeAll { $0.id == record.id }
        let tab = BrowserTab(record: record, store: self, isPinned: false)
        tabs.append(tab)
        select(tab)
    }

    func history(in spaceID: UUID, matching query: String = "", limit: Int = .max) -> [HistoryEntry] {
        let query = query.trimmingCharacters(in: .whitespaces)
        var results: [HistoryEntry] = []
        for entry in history where entry.spaceID == spaceID {
            if query.isEmpty || entry.title.localizedCaseInsensitiveContains(query)
                || entry.url.absoluteString.localizedCaseInsensitiveContains(query) {
                results.append(entry)
                if results.count >= limit { break }
            }
        }
        return results
    }

    func deleteHistory(_ entry: HistoryEntry) {
        history.removeAll { $0.id == entry.id }
        setNeedsSave()
    }

    // MARK: Import

    /// Adds imported bookmarks and history to a space (creating it when `spaceID` is nil).
    @discardableResult
    func importData(_ data: ImportedProfileData, into spaceID: UUID?, newSpaceName: String) -> (bookmarks: Int, history: Int) {
        let targetID: UUID
        if let spaceID, spaces.contains(where: { $0.id == spaceID }) {
            targetID = spaceID
        } else {
            let color = Space.palette.first { hex in !spaces.contains { $0.colorHex == hex } } ?? Space.palette[0]
            let space = Space(name: newSpaceName, colorHex: color, symbol: "person.fill")
            spaces.append(space)
            targetID = space.id
        }

        var addedBookmarks = 0
        var existingBookmarks = Set(bookmarks.filter { $0.spaceID == targetID }.map(\.url))
        // Re-importing also fixes icons on bookmarks you already have.
        for item in data.bookmarks where existingBookmarks.contains(item.url) {
            guard let icon = item.faviconURL, icon != item.url.faviconGuess,
                  let index = bookmarks.firstIndex(where: { $0.spaceID == targetID && $0.url == item.url }) else { continue }
            bookmarks[index].faviconURL = icon
        }
        for item in data.bookmarks where !existingBookmarks.contains(item.url) {
            bookmarks.append(Bookmark(spaceID: targetID, title: item.title, url: item.url, faviconURL: item.faviconURL, modified: .now))
            existingBookmarks.insert(item.url)
            addedBookmarks += 1
        }

        var positions = Dictionary(history.enumerated().filter { $0.element.spaceID == targetID }.map { ($0.element.url, $0.offset) },
                                   uniquingKeysWith: { first, _ in first })
        for item in data.history {
            if let index = positions[item.url] {
                history[index].visitCount += item.visitCount
                history[index].lastVisited = max(history[index].lastVisited, item.lastVisited)
            } else {
                history.append(HistoryEntry(spaceID: targetID, url: item.url, title: item.title,
                                            lastVisited: item.lastVisited, visitCount: item.visitCount))
                positions[item.url] = history.count - 1
            }
        }
        history.sort { $0.lastVisited > $1.lastVisited }
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
        setNeedsSave()
        return (addedBookmarks, data.history.count)
    }

    func clearHistory(for spaceID: UUID) {
        history.removeAll { $0.spaceID == spaceID }
        closedTabs.removeAll { $0.spaceID == spaceID }
        setNeedsSave()
    }

    /// Removes cookies, logins, local storage, caches etc. for one space only, then reloads its open tabs.
    func clearWebsiteData(for spaceID: UUID) async {
        await dataStore(for: spaceID).removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        for tab in tabs where tab.spaceID == spaceID { tab.loadedWebView?.reload() }
    }

    func updatePrivacy(of spaceID: UUID, _ change: (inout PrivacySettings) -> Void) {
        guard let index = spaces.firstIndex(where: { $0.id == spaceID }) else { return }
        var settings = spaces[index].privacySettings
        let oldSchedule = settings.schedule
        change(&settings)
        // A new period starts counting from now.
        if settings.schedule != oldSchedule { settings.lastCleared = .now }
        spaces[index].privacySettings = settings
        setNeedsSave()
    }

    enum AutoClearTrigger { case launch, quit, periodic }

    var needsClearOnQuit: Bool {
        spaces.contains { $0.privacySettings.schedule == .onQuit }
    }

    /// Applies each space's automatic clearing. "When Dew quits" also runs at launch, so it still
    /// happens if the app was force-quit or (on iOS) closed by the system.
    func runAutoClear(_ trigger: AutoClearTrigger) async {
        let now = Date()
        var cleared = false
        for space in spaces {
            let settings = space.privacySettings
            let due: Bool
            switch settings.schedule {
            case .never: due = false
            case .onQuit: due = trigger != .periodic
            case .daily, .weekly, .monthly:
                due = now.timeIntervalSince(settings.lastCleared ?? now) >= settings.schedule.interval ?? .infinity
            }
            guard due, settings.clearHistory || settings.clearCookies else { continue }
            cleared = true
            if settings.clearHistory { clearHistory(for: space.id) }
            if settings.clearCookies { await clearWebsiteData(for: space.id) }
            if let index = spaces.firstIndex(where: { $0.id == space.id }) { spaces[index].privacySettings.lastCleared = now }
        }
        if cleared { saveNow() }
    }

    // MARK: Ad blocking

    func applyContentBlocking(reload: Bool) {
        for tab in tabs {
            guard let controller = tab.loadedWebView?.configuration.userContentController else { continue }
            controller.removeAllContentRuleLists()
            if let list = contentBlocker.activeRuleList { controller.add(list) }
        }
        if reload, selectedTab?.url != nil { selectedTab?.loadedWebView?.reload() }
    }

    // MARK: Passwords

    func fill(_ login: SavedLogin, in tab: BrowserTab) async {
        guard let webView = tab.loadedWebView else { return }
        _ = try? await webView.callAsyncJavaScript("window.__dewFill && window.__dewFill(u, p)",
                                                   arguments: ["u": login.username, "p": login.password],
                                                   contentWorld: .defaultClient)
        passwords.markUsed(login)
    }

    /// Usernames (only) for the page's suggestion dropdown.
    func sendSuggestions(_ logins: [SavedLogin], to tab: BrowserTab, pageHost: String? = nil) async {
        guard let webView = tab.loadedWebView else { return }
        let page = PasswordStore.normalize(pageHost ?? webView.url?.host() ?? "")
        // The site label is only shown when the login belongs to a different subdomain, like Dia.
        let list = logins.map { login -> [String: String] in
            let site = PasswordStore.normalize(login.host)
            return ["id": login.id.uuidString, "username": login.username, "site": site == page ? "" : site]
        }
        _ = try? await webView.callAsyncJavaScript("window.__dewSetLogins && window.__dewSetLogins(list)",
                                                   arguments: ["list": list], contentWorld: .defaultClient)
    }

    func resolvePendingAutofill(save: Bool) {
        guard let pending = pendingAutofill else { return }
        if save {
            switch pending.item {
            case .card(let card): autofill.save(card, fromForm: true)
            case .address(let address): autofill.save(address, fromForm: true)
            }
        }
        pendingAutofill = nil
    }

    func resolvePendingLogin(save: Bool, never: Bool = false) {
        guard let pending = pendingLogin else { return }
        if save {
            passwords.save(host: pending.host, username: pending.username, password: pending.password, spaceID: pending.spaceID)
            if let tab = tabs.first(where: { $0.id == pending.tabID }) {
                let logins = passwords.logins(forHost: pending.host, in: pending.spaceID)
                Task { await sendSuggestions(logins, to: tab) }
            }
        } else if never {
            passwords.neverSave(host: pending.host, spaceID: pending.spaceID)
        }
        pendingLogin = nil
    }

    // MARK: Bookmarks

    var currentBookmarks: [Bookmark] { bookmarks.filter { $0.spaceID == selectedSpaceID } }

    func bookmark(for url: URL?, in spaceID: UUID) -> Bookmark? {
        guard let url else { return nil }
        return bookmarks.first { $0.spaceID == spaceID && $0.url == url }
    }

    func isBookmarked(_ tab: BrowserTab?) -> Bool {
        guard let tab else { return false }
        return bookmark(for: tab.url, in: tab.spaceID) != nil
    }

    func toggleBookmark(for tab: BrowserTab?) {
        guard let tab, let url = tab.url, !isPrivate(tab.spaceID) else { return }
        if let existing = bookmark(for: url, in: tab.spaceID) {
            removeBookmark(existing)
        } else {
            addBookmark(for: tab)
        }
    }

    func addBookmark(for tab: BrowserTab, before target: Bookmark? = nil) {
        guard let url = tab.url, bookmark(for: url, in: tab.spaceID) == nil else { return }
        let bookmark = Bookmark(spaceID: tab.spaceID, title: tab.displayTitle, url: url, faviconURL: tab.faviconURL, modified: .now)
        if let target, let index = bookmarks.firstIndex(where: { $0.id == target.id }) {
            bookmarks.insert(bookmark, at: index)
        } else {
            bookmarks.append(bookmark)
        }
        setNeedsSave()
    }

    /// When a page's real icon is found, give it to bookmarks for the same site (scheme, host and port).
    /// Fixes icons that need a login to fetch (e.g. Radarr), which the bookmark couldn't get on its own.
    func learnFavicon(_ icon: URL, for pageURL: URL, in spaceID: UUID) {
        guard let origin = pageURL.originURL else { return }
        var changed = false
        for index in bookmarks.indices where bookmarks[index].spaceID == spaceID
            && bookmarks[index].url.originURL == origin && bookmarks[index].faviconURL != icon {
            bookmarks[index].faviconURL = icon
            changed = true
        }
        if changed { setNeedsSave() }
    }

    func removeBookmark(_ bookmark: Bookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        setNeedsSave()
    }

    func renameBookmark(_ bookmark: Bookmark, to title: String) {
        guard let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) else { return }
        bookmarks[index].title = title
        bookmarks[index].modified = .now
        setNeedsSave()
    }

    func moveBookmark(_ bookmark: Bookmark, before target: Bookmark) {
        guard bookmark.id != target.id, let from = bookmarks.firstIndex(where: { $0.id == bookmark.id }) else { return }
        let moved = bookmarks.remove(at: from)
        let to = bookmarks.firstIndex { $0.id == target.id } ?? bookmarks.count
        bookmarks.insert(moved, at: to)
        setNeedsSave()
    }

    func open(_ bookmark: Bookmark, inNewTab: Bool = false, select: Bool = true) {
        if inNewTab || selectedTab == nil || selectedTab?.isPinned == true {
            newTab(url: bookmark.url, in: bookmark.spaceID, select: select)
        } else {
            selectedTab?.load(bookmark.url)
        }
    }

    // MARK: Persistence

    private struct SavedState: Codable {
        var spaces: [Space]
        var tabs: [TabRecord]
        var selectedSpaceID: UUID
        var selectedTabIDs: [UUID: UUID]
        /// Only in files from before history got its own (read once, to move it there).
        var history: [HistoryEntry]?
        var bookmarks: [Bookmark]?
        var splits: [TabSplit]?
        var groups: [TabGroup]?
    }

    private static var stateURL: URL {
        let directory = URL.applicationSupportDirectory.appending(path: "Dew", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: "state.json")
    }

    private static var historyFileURL: URL { stateURL.deletingLastPathComponent().appending(path: "history.json") }

    /// Example content for screenshots (see `isDemo`).
    private func loadDemo() {
        let personal = Space(name: "Personal", colorHex: "#D6336C", symbol: "person.fill")
        let work = Space(name: "Work", colorHex: "#1C7ED6", symbol: "briefcase.fill")
        spaces = [personal, work]
        selectedSpaceID = personal.id
        func open(_ address: String, _ title: String, in space: Space) -> BrowserTab {
            let tab = BrowserTab(spaceID: space.id, url: URL(string: address), title: title, store: self)
            tabs.append(tab)
            return tab
        }
        let dew = open("https://en.wikipedia.org/wiki/Dew", "Dew - Wikipedia", in: personal)
        let apple = open("https://www.apple.com/", "Apple", in: personal)
        _ = open("https://www.python.org/", "Welcome to Python.org", in: personal)
        let repo = open("https://github.com/benjustjammin/dewBrowser", "dewBrowser", in: work)
        _ = open("https://developer.apple.com/documentation/webkit", "WebKit | Apple Developer", in: work)
        selectedTabIDs[personal.id] = dew.id
        selectedTabIDs[work.id] = repo.id
        // `-DewDemoGroups YES`: the first two tabs in a "Reading" group.
        if UserDefaults.standard.bool(forKey: "DewDemoGroups") {
            if let id = newGroup(with: [dew, apple], name: "Reading"),   // the real path, so it's exercised
               UserDefaults.standard.bool(forKey: "DewDemoCollapsed") {
                updateGroup(id) { $0.isCollapsed = true }
                selectedTabIDs[personal.id] = tabs.first { $0.spaceID == personal.id && group(containing: $0.id) == nil }?.id
            }
        }
        // `-DewDemoTab 2` shows the space's third tab instead (Python.org: a coloured page, so the toolbar matches it).
        let pick = UserDefaults.standard.integer(forKey: "DewDemoTab")
        let personalTabs = tabs.filter { $0.spaceID == personal.id }
        if personalTabs.indices.contains(pick) { selectedTabIDs[personal.id] = personalTabs[pick].id }
        // `-DewDemoURL <address>` adds a tab and shows it (to pick a page with a strong colour for screenshots).
        if let address = UserDefaults.standard.string(forKey: "DewDemoURL") {
            selectedTabIDs[personal.id] = open(address, "", in: personal).id
        }
        let marks: [(String, String, Space)] = [
            ("Wikipedia", "https://en.wikipedia.org/", personal), ("YouTube", "https://www.youtube.com/", personal),
            ("Apple", "https://www.apple.com/", personal), ("Python", "https://www.python.org/", personal),
            ("GitHub", "https://github.com/", work), ("Apple Developer", "https://developer.apple.com/", work),
        ]
        bookmarks = marks.map { Bookmark(spaceID: $0.2.id, title: $0.0, url: URL(string: $0.1)!, modified: .now) }
        let visits: [(String, String, Double)] = [
            ("Dew - Wikipedia", "https://en.wikipedia.org/wiki/Dew", 0.2), ("Apple", "https://www.apple.com/", 1.1),
            ("Welcome to Python.org", "https://www.python.org/", 2.5), ("Hacker News", "https://news.ycombinator.com/", 26),
            ("The Swift Programming Language", "https://docs.swift.org/swift-book/", 27.5), ("YouTube", "https://www.youtube.com/", 30),
        ]
        history = visits.map { HistoryEntry(spaceID: personal.id, url: URL(string: $0.1)!, title: $0.0,
                                            lastVisited: .now.addingTimeInterval(-$0.2 * 3600), visitCount: 1) }
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.stateURL),
              let state = try? JSONDecoder().decode(SavedState.self, from: data), !state.spaces.isEmpty else { return }
        spaces = state.spaces
        selectedSpaceID = state.selectedSpaceID
        selectedTabIDs = state.selectedTabIDs
        if let data = try? Data(contentsOf: Self.historyFileURL), let saved = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            history = saved
            historyChanged = false
        } else {
            history = state.history ?? []   // an older state file: moved to history.json at the next save
        }
        bookmarks = state.bookmarks ?? []
        // Repair icons saved by an older version that dropped the port (http://192.168.1.20/favicon.ico).
        for index in bookmarks.indices where bookmarks[index].faviconURL != nil
            && bookmarks[index].faviconURL == bookmarks[index].url.legacyFaviconGuess {
            bookmarks[index].faviconURL = bookmarks[index].url.faviconGuess
        }
        tabs = state.tabs.map { BrowserTab(record: $0, store: self) }
        // Splits are checked against the restored tabs, so this must come after them.
        let tabIDs = Set(tabs.map(\.id))
        splits = (state.splits ?? []).compactMap { split in
            var split = split
            split.tabIDs = split.tabIDs.filter(tabIDs.contains)
            guard split.tabIDs.count >= 2 else { return nil }
            if split.fractions.count != split.tabIDs.count { split.fractions = TabSplit.equal(split.tabIDs.count) }
            return split
        }
        groups = (state.groups ?? []).compactMap { group in
            var group = group
            group.tabIDs = group.tabIDs.filter(tabIDs.contains)
            return group.tabIDs.isEmpty ? nil : group
        }
    }

    func setNeedsSave() {
        guard !Self.isDemo else { return }
        cloudSync.setNeedsPush()
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    /// Writes the state (spaces, tabs, bookmarks: small) and, when it changed, history in the background. `final`
    /// (quitting, or going to the background on iOS) writes history straight away.
    func saveNow(final: Bool = false) {
        guard !Self.isDemo else { return }
        saveTask?.cancel()
        if historyChanged {
            historyChanged = false
            let entries = history, url = Self.historyFileURL
            if final {
                historyWrite?.cancel()
                try? JSONEncoder().encode(entries).write(to: url, options: .atomic)
            } else {
                let previous = historyWrite
                historyWrite = Task.detached(priority: .utility) {
                    await previous?.value   // in order, so an older copy never lands last
                    try? JSONEncoder().encode(entries).write(to: url, options: .atomic)
                }
            }
        }
        // Private browsing is never written to disk.
        let savedTabs = tabs.filter { !isPrivate($0.spaceID) }
        let state = SavedState(spaces: spaces, tabs: savedTabs.map(\.record),
                               selectedSpaceID: isPrivate ? (lastNormalSpaceID ?? spaces[0].id) : selectedSpaceID,
                               selectedTabIDs: selectedTabIDs.filter { !isPrivate($0.key) }, history: nil,
                               bookmarks: bookmarks, splits: splits.filter { split in savedTabs.contains { split.tabIDs.contains($0.id) } },
                               groups: groups.filter { !isPrivate($0.spaceID) })
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: Self.stateURL, options: .atomic)
        backUpBookmarks()
    }
}

// MARK: - Site colour

/// Receives the colour sampled from the top of each page by `script` (runs in an isolated JS world).
@MainActor
final class ThemeColorHandler: NSObject, WKScriptMessageHandler {
    static let name = "dewTheme"
    private weak var store: BrowserStore?

    init(store: BrowserStore) { self.store = store }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let webView = message.webView,
              let values = message.body as? [NSNumber], values.count == 3,
              let tab = store?.tab(for: webView) else { return }
        let color = RGBColor(r: values[0].doubleValue, g: values[1].doubleValue, b: values[2].doubleValue)
        if tab.themeColor != color { tab.themeColor = color }
    }

    /// Samples the background at the very top of the page (left, middle, right; majority wins),
    /// walking up from the element under each point until something has an opaque background.
    static let script = """
    (() => {
      let last = '';
      const parse = (c) => {
        const m = c && c.match(/rgba?\\(([^)]+)\\)/);
        if (!m) return null;
        const p = m[1].split(/[\\s,\\/]+/).filter(Boolean).map(parseFloat);
        if (p.length >= 4 && p[3] < 0.85) return null;
        return p.slice(0, 3);
      };
      const colorAt = (x, y) => {
        let el = document.elementFromPoint(x, y);
        while (el && el !== document.documentElement) {
          const c = parse(getComputedStyle(el).backgroundColor);
          if (c) return c;
          el = el.parentElement;
        }
        return parse(getComputedStyle(document.documentElement).backgroundColor)
          || (matchMedia('(prefers-color-scheme: dark)').matches && getComputedStyle(document.documentElement).colorScheme.includes('dark') ? [30, 30, 30] : [255, 255, 255]);
      };
      const sample = () => {
        if (!document.body) return;
        const w = innerWidth;
        const keys = [0.08, 0.5, 0.92].map(f => colorAt(w * f, 1).map(Math.round).join(','));
        const counts = {};
        keys.forEach(k => counts[k] = (counts[k] || 0) + 1);
        let best = keys.slice().sort((a, b) => counts[b] - counts[a])[0];
        // Darkened page (Darken pages): match the colour as it now appears, with its lightness flipped.
        if (document.getElementById('__dew_dark_pages')) best = darkened(best.split(',').map(Number)).join(',');
        if (best !== last) {
          last = best;
          window.webkit.messageHandlers.\(name).postMessage(best.split(',').map(Number));
        }
      };
      // Same hue and saturation, lightness flipped: what invert + hue-rotate(180°) does to a colour.
      const darkened = ([r, g, b]) => {
        r /= 255; g /= 255; b /= 255;
        const max = Math.max(r, g, b), min = Math.min(r, g, b), l = (max + min) / 2, d = max - min;
        let h = 0, s = 0;
        if (d) {
          s = d / (1 - Math.abs(2 * l - 1));
          h = max === r ? ((g - b) / d) % 6 : max === g ? (b - r) / d + 2 : (r - g) / d + 4;
        }
        const L = 1 - l, C = (1 - Math.abs(2 * L - 1)) * s, X = C * (1 - Math.abs(h % 2 - 1)), m = L - C / 2;
        const [r1, g1, b1] = h < 1 ? [C, X, 0] : h < 2 ? [X, C, 0] : h < 3 ? [0, C, X] : h < 4 ? [0, X, C] : h < 5 ? [X, 0, C] : [C, 0, X];
        return [r1 + m, g1 + m, b1 + m].map(v => Math.round(Math.max(0, Math.min(1, v)) * 255));
      };
      let pending = false;
      const schedule = () => {
        if (pending) return;
        pending = true;
        setTimeout(() => { pending = false; sample(); }, 120);
      };
      window.__dewThemeResample = schedule;   // Darken pages calls this when it turns on or off
      sample();
      setTimeout(sample, 600);
      addEventListener('load', schedule);
      addEventListener('scroll', schedule, { passive: true });
      addEventListener('resize', schedule);
      addEventListener('popstate', schedule);
      matchMedia('(prefers-color-scheme: dark)').addEventListener('change', schedule);
    })();
    """
}

// MARK: - Downloads

@MainActor @Observable
final class DownloadManager: NSObject, WKDownloadDelegate {
    struct Item: Identifiable, Codable {
        var id = UUID()
        var filename: String
        var fileURL: URL
        var progress: Double = 0
        var finished = false
        var failed = false
    }

    /// Finished downloads are remembered across launches (like Dia); ones whose file is gone are dropped.
    /// Saved when a download finishes, fails or is cleared (not on every progress tick).
    private(set) var items: [Item] = []

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: "downloads"),
           let saved = try? JSONDecoder().decode([Item].self, from: data) {
            items = saved.filter { $0.finished && FileManager.default.fileExists(atPath: $0.fileURL.path) }
        }
    }

    private func save() {
        let finished = items.filter(\.finished).prefix(50)
        UserDefaults.standard.set(try? JSONEncoder().encode(Array(finished)), forKey: "downloads")
    }
    @ObservationIgnored private var itemIDs: [ObjectIdentifier: UUID] = [:]
    @ObservationIgnored private var progressObservations: [UUID: NSKeyValueObservation] = [:]

    nonisolated static var directory: URL {
        #if os(macOS)
        URL.downloadsDirectory
        #else
        URL.documentsDirectory
        #endif
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let destination = Self.uniqueURL(for: suggestedFilename)
        let item = Item(filename: destination.lastPathComponent, fileURL: destination)
        items.insert(item, at: 0)
        itemIDs[ObjectIdentifier(download)] = item.id
        progressObservations[item.id] = download.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let fraction = progress.fractionCompleted
            Task { @MainActor in
                // Whole percents are plenty for the progress bar.
                self?.update(item.id) { if fraction - $0.progress >= 0.01 { $0.progress = fraction } }
            }
        }
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let id = itemIDs.removeValue(forKey: ObjectIdentifier(download)) else { return }
        finished(id)
    }

    #if os(macOS)
    /// Fetches a download itself (see BrowserTab.fetchDownload for why), into Downloads like WebKit's. Cookies are sent by
    /// hand and nothing is kept, so spaces never share them.
    func fetch(_ url: URL, named filename: String?, cookies: [HTTPCookie], referrer: URL?) {
        var request = URLRequest(url: url)
        let host = url.host()?.lowercased() ?? ""
        let matching = cookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            let domainMatches = domain.hasPrefix(".") ? host == domain.dropFirst() || host.hasSuffix(domain) : host == domain
            return domainMatches && url.path().hasPrefix(cookie.path) && (!cookie.isSecure || url.scheme == "https")
        }
        for (field, value) in HTTPCookie.requestHeaderFields(with: matching) { request.setValue(value, forHTTPHeaderField: field) }
        if let referrer { request.setValue(referrer.absoluteString, forHTTPHeaderField: "Referer") }

        let item = Item(filename: filename ?? url.lastPathComponent, fileURL: Self.directory.appending(path: filename ?? url.lastPathComponent))
        items.insert(item, at: 0)
        let id = item.id
        let task = Self.session.downloadTask(with: request) { [weak self] temp, response, error in
            // The temporary file goes when this returns, so it's moved here.
            var saved: URL?
            if let temp, error == nil, ((response as? HTTPURLResponse)?.statusCode ?? 200) < 400 {
                let destination = Self.uniqueURL(for: filename ?? response?.suggestedFilename ?? url.lastPathComponent)
                if (try? FileManager.default.moveItem(at: temp, to: destination)) != nil { saved = destination }
            }
            Task { @MainActor in
                guard let self else { return }
                self.progressObservations[id] = nil
                if let saved {
                    self.update(id) { $0.fileURL = saved; $0.filename = saved.lastPathComponent }
                    self.finished(id)
                } else {
                    self.update(id) { $0.failed = true }
                }
            }
        }
        progressObservations[id] = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let fraction = progress.fractionCompleted
            Task { @MainActor in self?.update(id) { if fraction - $0.progress >= 0.01 { $0.progress = fraction } } }
        }
        task.resume()
    }

    /// No cookie jar or cache of its own: each download gets exactly its space's cookies for the site.
    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
    #endif

    private func finished(_ id: UUID) {
        progressObservations[id] = nil
        update(id) { $0.finished = true; $0.progress = 1 }
        save()
        #if os(macOS)
        if let item = items.first(where: { $0.id == id }) {
            // Makes the Downloads stack in the Dock bounce, like Safari.
            DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: item.fileURL.path)
        }
        #endif
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let id = itemIDs.removeValue(forKey: ObjectIdentifier(download)) else { return }
        progressObservations[id] = nil
        update(id) { $0.failed = true }
    }

    func clearFinished() {
        items.removeAll { $0.finished || $0.failed }
        save()
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private nonisolated static func uniqueURL(for filename: String) -> URL {
        let name = filename.isEmpty ? "download" : filename
        var url = directory.appending(path: name)
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appending(path: ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)")
            counter += 1
        }
        return url
    }
}

/// Bookmarks and history read from another browser profile.
struct ImportedProfileData: Sendable {
    struct Item: Sendable {
        let title: String
        let url: URL
        let faviconURL: URL?
    }

    struct Visit: Sendable {
        let url: URL
        let title: String
        let visitCount: Int
        let lastVisited: Date
    }

    var bookmarks: [Item] = []
    var history: [Visit] = []
}

extension URL {
    /// Best-effort icon for a page we haven't loaded: the site's /favicon.ico.
    var faviconGuess: URL? {
        guard let origin = originURL else { return nil }
        return URL(string: "/favicon.ico", relativeTo: origin)?.absoluteURL
    }

    /// scheme://host[:port]/ — e.g. http://192.168.1.20:7878/ (the port matters for local devices).
    var originURL: URL? {
        guard let scheme, scheme.hasPrefix("http"), let host else { return nil }
        let portPart = port.map { ":\($0)" } ?? ""
        return URL(string: "\(scheme)://\(host)\(portPart)/")
    }

    /// The old, port-less guess (used to repair bookmarks saved before the fix).
    var legacyFaviconGuess: URL? {
        guard let scheme, scheme.hasPrefix("http"), let host, port != nil else { return nil }
        return URL(string: "\(scheme)://\(host)/favicon.ico")
    }
}

/// iOS browser layouts: iPhone Duo (buttons in the side column), iPhone bottom bar, or toolbar at the top.
enum BrowserLayout { case duo, bottomBar, toolbar }

enum TabSuspension: Int, CaseIterable, Identifiable {
    case never = 0, fifteenMinutes = 15, thirtyMinutes = 30, oneHour = 60, fourHours = 240, oneDay = 1440

    var id: Int { rawValue }
    var interval: TimeInterval? { self == .never ? nil : TimeInterval(rawValue * 60) }
    var title: String {
        switch self {
        case .never: "Never"
        case .fifteenMinutes: "After 15 minutes"
        case .thirtyMinutes: "After 30 minutes"
        case .oneHour: "After 1 hour"
        case .fourHours: "After 4 hours"
        case .oneDay: "After 1 day"
        }
    }
}

/// Tabs shown side by side, like Dia's split view.
struct TabSplit: Codable, Identifiable, Equatable {
    static let maxPanes = 4
    static let minFraction = 0.15

    var id = UUID()
    var tabIDs: [UUID]
    /// Width of each pane as a fraction of the total; same order as `tabIDs`.
    var fractions: [Double]

    static func equal(_ count: Int) -> [Double] { Array(repeating: 1 / Double(count), count: count) }
}

enum AddressBarPosition: String, CaseIterable, Identifiable {
    case automatic, top, bottom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .top: "Top"
        case .bottom: "Bottom"
        }
    }
}

/// The Picture in Picture window's "back to the page" button: Dew goes to that video's tab (and comes to the front).
@MainActor
final class PictureInPictureHandler: NSObject, WKScriptMessageHandler {
    static let name = "dewPip"
    private weak var store: BrowserStore?

    init(store: BrowserStore) { self.store = store }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.body as? String == "return" else { return }
        guard message.frameInfo.isMainFrame, let store, let webView = message.webView, let tab = store.tab(for: webView) else { return }
        store.select(tab)
        // Handing it back to a page that wasn't on screen can pause it: carry on playing.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            _ = try? await webView.callAsyncJavaScript("const v = [...document.querySelectorAll('video')].find((v) => v.paused && v.currentTime > 0 && !v.ended); if (v) await v.play();", contentWorld: .defaultClient)
        }
        #if os(macOS)
        NSApp.activate()
        (webView.window ?? NSApp.windows.first { $0.isVisible })?.makeKeyAndOrderFront(nil)
        #endif
    }
}

