import AppKit
import WebKit

/// Dew's own Picture in Picture window (Mac), as in Arc and Dia: when you leave a tab while a video plays, the video
/// carries on in a small floating window you can move and resize, above other windows and on every desktop. Its
/// buttons (shown on hover) are Dew's own, so they always do what they say: Back to Tab, and Close (which pauses).
///
/// It shows the tab's real page, at the size it had, enlarged and cropped to the video (a bounds transform on the
/// view holding it), so the video plays on untouched and clicking it still plays or pauses. The video's place on
/// the page is checked twice a second, in case the page moves it.
@MainActor
final class MiniPlayer: NSObject, NSWindowDelegate {
    static let shared = MiniPlayer()

    /// The tab whose video is in the window.
    private(set) weak var tab: BrowserTab?
    private weak var webView: WKWebView?
    private var panel: NSPanel?
    private var crop: CropView?
    private var chrome: MiniPlayerChrome?
    private var tracker: Timer?
    private var goBack: (() -> Void)?

    /// The page's video playing with sound (the biggest; not a muted background loop, nor a tiny one), marked so
    /// it can be found again; returns its place on the page.
    private static let findVideo = """
    const playing = [...document.querySelectorAll('video')].filter((v) => !v.paused && !v.ended && v.readyState > 2
      && !v.muted && v.volume > 0 && v.videoWidth > 0 && v.getBoundingClientRect().width >= 200);
    const video = playing.sort((a, b) => b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight)[0];
    if (!video) return null;
    document.querySelectorAll('video[data-dew-mini]').forEach((v) => v.removeAttribute('data-dew-mini'));
    video.setAttribute('data-dew-mini', '');
    // Only the video shows: everything else on the page (menus, pop-ups, the player's own overlays) is hidden
    // while it's in the window, as it would be in the system's Picture in Picture.
    if (!document.getElementById('dew-mini-style')) {
      const style = document.createElement('style');
      style.id = 'dew-mini-style';
      style.textContent = 'html, body { background: #000 !important; } body * { visibility: hidden !important; } video[data-dew-mini] { visibility: visible !important; }';
      document.documentElement.appendChild(style);
    }
    const r = video.getBoundingClientRect();
    return [r.x, r.y, r.width, r.height, video.videoWidth, video.videoHeight];
    """

    /// The page as it was.
    private static let restorePage = """
    document.getElementById('dew-mini-style')?.remove();
    document.querySelectorAll('video[data-dew-mini]').forEach((v) => v.removeAttribute('data-dew-mini'));
    """

    private static let whereIsVideo = """
    const video = document.querySelector('video[data-dew-mini]');
    if (!video) return null;
    const r = video.getBoundingClientRect();
    return [r.x, r.y, r.width, r.height, video.paused ? 1 : 0];
    """

    /// Opens the window for `tab`'s video if one is playing. `back` goes to the tab.
    func open(_ tab: BrowserTab, back: @escaping () -> Void) async {
        guard let webView = tab.loadedWebView,
              let found = (try? await webView.callAsyncJavaScript(Self.findVideo, contentWorld: .defaultClient)) as? [Double],
              found.count == 6, webView.window == nil || webView.window === panel else { return }
        close(pausing: false)
        self.tab = tab
        self.webView = webView
        self.goBack = back
        let video = CGRect(x: found[0], y: found[1], width: found[2], height: found[3])
        let aspect = found[4] > 0 && found[5] > 0 ? found[4] / found[5] : video.width / max(video.height, 1)

        // Where you last left it, at the width you made it (its height follows this video's shape); the first time,
        // or if that place is off every screen now, bottom right of the screen Dew is on, 400 points wide.
        let screen = (NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible })?.screen ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let saved = UserDefaults.standard.string(forKey: Self.placeKey).map(NSRectFromString)
        let width = min(max(saved?.width ?? 400, 220), area.width)
        let size = NSSize(width: width, height: (width / aspect).rounded())
        var frame = NSRect(x: area.maxX - size.width - 24, y: area.minY + 24, width: size.width, height: size.height)
        if let saved {
            // Keeps the top-left corner where it was (the height may differ with this video's shape).
            let placed = NSRect(x: saved.minX, y: saved.maxY - size.height, width: size.width, height: size.height)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(placed.insetBy(dx: 40, dy: 40)) }) { frame = placed }
        }

        // A real window with its title bar hidden: the system's rounded corners, shadow and resize edges.
        let panel = NSPanel(contentRect: frame, styleMask: [.titled, .resizable, .fullSizeContentView, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { panel.standardWindowButton(button)?.isHidden = true }
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.hasShadow = true
        panel.backgroundColor = .black
        panel.contentAspectRatio = size
        panel.minSize = NSSize(width: 220, height: 220 / aspect)
        panel.delegate = self

        let crop = CropView(frame: NSRect(origin: .zero, size: size))
        crop.autoresizingMask = [.width, .height]
        crop.place(webView, showing: video)
        let chrome = MiniPlayerChrome(frame: NSRect(origin: .zero, size: size))   // the window's size (crop's bounds are the video's place)
        chrome.autoresizingMask = [.width, .height]
        chrome.back = { [weak self] in self?.goBack?() }
        chrome.close = { [weak self] in self?.close(pausing: true) }
        chrome.playPause = { [weak self] in self?.togglePlaying() }
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        content.addSubview(crop)
        content.addSubview(chrome)
        panel.contentView = content
        panel.orderFrontRegardless()
        self.panel = panel
        self.crop = crop
        self.chrome = chrome
        chrome.flash()   // the controls show for a moment, so you know they're there

        tracker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow() }
        }
    }

    /// The page moved or resized the video: keep showing just it. Gone from the page: close.
    private func follow() {
        guard let webView, let crop else { return close(pausing: false) }
        Task {
            guard let place = (try? await webView.callAsyncJavaScript(Self.whereIsVideo, contentWorld: .defaultClient)) as? [Double],
                  place.count == 5, place[2] > 0, place[3] > 0 else { return close(pausing: false) }
            crop.show(CGRect(x: place[0], y: place[1], width: place[2], height: place[3]))
            self.chrome?.isPaused = place[4] == 1
        }
    }

    private func togglePlaying() {
        guard let webView else { return }
        Task {
            let paused = (try? await webView.callAsyncJavaScript("""
            const v = document.querySelector('video[data-dew-mini]'); if (!v) return null;
            if (v.paused) await v.play(); else v.pause(); return v.paused;
            """, contentWorld: .defaultClient)) as? Bool
            if let paused { chrome?.isPaused = paused }
        }
    }

    /// The tab is being shown again: the window closes and the page goes back (the tab's view takes it).
    func tabShown(_ shown: BrowserTab?) {
        guard let tab, shown === tab else { return }
        close(pausing: false, release: false)
    }

    /// Closes the window. `pausing`: its Close button (the video stops). `release`: hand the page back loose
    /// (when its tab is showing, Dew's window takes it instead).
    func close(pausing: Bool, release: Bool = true) {
        tracker?.invalidate()
        tracker = nil
        if let webView {
            let script = (pausing ? "document.querySelector('video[data-dew-mini]')?.pause();\n" : "") + Self.restorePage
            Task { _ = try? await webView.callAsyncJavaScript(script, contentWorld: .defaultClient) }
        }
        if let webView, webView.superview === crop {
            webView.removeFromSuperview()
            crop?.reset(webView)
        }
        _ = release
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
        crop = nil
        chrome = nil
        tab = nil
        webView = nil
    }

    func windowWillClose(_ notification: Notification) { close(pausing: true) }

    /// Remembered whenever you move or resize it.
    private static let placeKey = "miniPlayerFrame"
    func windowDidMove(_ notification: Notification) { remember() }
    func windowDidResize(_ notification: Notification) { remember() }
    private func remember() {
        guard let panel else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: Self.placeKey)
    }
}

/// Holds the page at its own size and shows only the video, enlarged to fill (by setting its bounds to the
/// video's place on the page).
private final class CropView: NSView {
    private var pageSize = NSSize(width: 1280, height: 800)
    override var isFlipped: Bool { true }   // the page's coordinates: top left is 0,0

    func place(_ webView: WKWebView, showing video: CGRect) {
        if webView.frame.width > 100 { pageSize = webView.frame.size }
        webView.autoresizingMask = []
        webView.frame = NSRect(origin: .zero, size: pageSize)
        addSubview(webView)
        show(video)
    }

    func show(_ video: CGRect) {
        guard video.width > 1, video.height > 1, bounds != video else { return }
        bounds = video
    }

    /// Back to normal before the page goes back to Dew's window.
    func reset(_ webView: WKWebView) {
        webView.autoresizingMask = [.width, .height]
    }
}

/// The window's controls, like the system's Picture in Picture: round see-through buttons, Close and Back to Tab at
/// the top left and play/pause in the middle. They show for a moment when the window opens and whenever the pointer
/// is over it; drag anywhere else to move the window.
private final class MiniPlayerChrome: NSView {
    var back: () -> Void = {}
    var close: () -> Void = {}
    var playPause: () -> Void = {}
    var isPaused = false { didSet { if isPaused != oldValue { updatePlayIcon() } } }
    private let controls = NSView()
    private var closeButton: NSButton!
    private var backButton: NSButton!
    private var playButton: NSButton!
    private var area: NSTrackingArea?
    private var hideTimer: Timer?
    private var inside = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        controls.frame = bounds
        controls.autoresizingMask = [.width, .height]
        controls.wantsLayer = true
        controls.alphaValue = 0
        addSubview(controls)
        closeButton = round("xmark", "Close", size: 28, #selector(tapClose))
        backButton = round("pip.exit", "Back to Tab", size: 28, #selector(tapBack))
        playButton = round("pause.fill", "Play or Pause", size: 48, #selector(tapPlay))
        [closeButton, backButton, playButton].forEach { controls.addSubview($0!) }
        layoutButtons()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func round(_ symbol: String, _ label: String, size: CGFloat, _ action: Selector) -> NSButton {
        let config = NSImage.SymbolConfiguration(pointSize: size * 0.4, weight: .semibold)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(config) ?? NSImage()
        let button = FirstClickButton(image: image, target: self, action: action)
        button.isBordered = false
        button.contentTintColor = .white
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
        button.layer?.cornerRadius = size / 2
        button.frame.size = NSSize(width: size, height: size)
        return button
    }

    private func layoutButtons() {
        let top = bounds.height - 10 - 28
        closeButton.frame.origin = NSPoint(x: 10, y: top)
        backButton.frame.origin = NSPoint(x: 10 + 28 + 8, y: top)
        playButton.frame.origin = NSPoint(x: (bounds.width - 48) / 2, y: (bounds.height - 48) / 2)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        layoutButtons()
    }

    private func updatePlayIcon() {
        let config = NSImage.SymbolConfiguration(pointSize: 48 * 0.4, weight: .semibold)
        playButton.image = NSImage(systemSymbolName: isPaused ? "play.fill" : "pause.fill", accessibilityDescription: "Play or Pause")?
            .withSymbolConfiguration(config)
    }

    @objc private func tapBack() { back() }
    @objc private func tapClose() { close() }
    @objc private func tapPlay() { playPause() }

    /// Shown for a few seconds (on opening), then hidden unless the pointer is over the window.
    func flash() {
        show(true)
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { if self?.inside == false { self?.show(false) } }
        }
    }

    private func show(_ visible: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            controls.animator().alphaValue = visible ? 1 : 0
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { inside = true; show(true) }
    override func mouseMoved(with event: NSEvent) { if controls.alphaValue < 1 { show(true) } }
    override func mouseExited(with event: NSEvent) { inside = false; show(false) }

    /// Buttons take their clicks; anywhere else drags the window (as with the system's window).
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit is NSButton && controls.alphaValue > 0.05 ? hit : self
    }

    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Works on the first click, while Dew isn't the app in front (the window floats over others).
private final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
