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
    const r = video.getBoundingClientRect();
    return [r.x, r.y, r.width, r.height, video.videoWidth, video.videoHeight];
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

        // Bottom right of the screen Dew is on, 400 points wide.
        let screen = (NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible })?.screen ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: 400, height: (400 / aspect).rounded())
        let frame = NSRect(x: area.maxX - size.width - 24, y: area.minY + 24, width: size.width, height: size.height)

        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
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
        let chrome = MiniPlayerChrome(frame: crop.bounds)
        chrome.autoresizingMask = [.width, .height]
        chrome.back = { [weak self] in self?.goBack?() }
        chrome.close = { [weak self] in self?.close(pausing: true) }
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        content.wantsLayer = true
        content.layer?.cornerRadius = 10
        content.layer?.masksToBounds = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        content.addSubview(crop)
        content.addSubview(chrome)
        panel.contentView = content
        panel.orderFrontRegardless()
        self.panel = panel
        self.crop = crop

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
        if pausing, let webView {
            Task { _ = try? await webView.callAsyncJavaScript("document.querySelector('video[data-dew-mini]')?.pause()", contentWorld: .defaultClient) }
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
        tab = nil
        webView = nil
    }

    func windowWillClose(_ notification: Notification) { close(pausing: true) }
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

/// The window's controls: Back to Tab and Close, shown while the pointer is over it; drag anywhere else on the
/// strip along the top to move the window.
private final class MiniPlayerChrome: NSView {
    var back: () -> Void = {}
    var close: () -> Void = {}
    private let strip = NSView()
    private var area: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        strip.wantsLayer = true
        strip.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        strip.autoresizingMask = [.width, .minYMargin]
        strip.frame = NSRect(x: 0, y: frame.height - 36, width: frame.width, height: 36)
        strip.alphaValue = 0
        addSubview(strip)
        let backButton = button("arrow.up.backward.and.arrow.down.forward", "Back to Tab", #selector(tapBack))
        backButton.frame = NSRect(x: 8, y: 4, width: 28, height: 28)
        backButton.autoresizingMask = [.maxXMargin]
        let closeButton = button("xmark", "Close", #selector(tapClose))
        closeButton.frame = NSRect(x: frame.width - 36, y: 4, width: 28, height: 28)
        closeButton.autoresizingMask = [.minXMargin]
        strip.addSubview(backButton)
        strip.addSubview(closeButton)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage(), target: self, action: action)
        button.isBordered = false
        button.contentTintColor = .white
        button.toolTip = label
        button.setAccessibilityLabel(label)
        return button
    }

    @objc private func tapBack() { back() }
    @objc private func tapClose() { close() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { NSAnimationContext.runAnimationGroup { _ in strip.animator().alphaValue = 1 } }
    override func mouseExited(with event: NSEvent) { NSAnimationContext.runAnimationGroup { _ in strip.animator().alphaValue = 0 } }

    /// Only the strip (when showing) takes clicks; the rest goes to the video beneath.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard strip.alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        guard strip.frame.contains(local) else { return nil }
        let hit = super.hitTest(point)
        return hit is NSButton ? hit : self
    }

    /// Dragging the strip (between the buttons) moves the window.
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}
