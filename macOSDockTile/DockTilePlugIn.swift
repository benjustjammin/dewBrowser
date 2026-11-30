import AppKit

/// Loaded by the Dock (not by Dew), so Dew's tile keeps the app icon you chose while Dew isn't running. A running app
/// can change its Dock icon, but a closed one shows the icon in its bundle, which can't be changed without breaking
/// the app's signature. Dew posts `com.automate.dew.appIcon.<choice>` whenever the icon is set (at launch too); this
/// remembers it and draws it. "classic" goes back to the bundle's own icon.
@objc(DewDockTilePlugIn)
final class DewDockTilePlugIn: NSObject, NSDockTilePlugIn {
    private static let choices = ["classic", "ink", "mono", "haloLight", "haloDark", "spectrumLight", "spectrumDark", "spectrumHaloLight", "spectrumHaloDark"]
    /// The Dock's own preferences domain for this plug-in (the Dock isn't sandboxed; Dew can't write here).
    private let defaults = UserDefaults(suiteName: "com.automate.dew.docktile")
    private var tile: NSDockTile?

    func setDockTile(_ dockTile: NSDockTile?) {
        let center = DistributedNotificationCenter.default()
        center.removeObserver(self)
        tile = dockTile
        guard dockTile != nil else { return }
        for choice in Self.choices {
            center.addObserver(self, selector: #selector(iconChanged(_:)),
                               name: Notification.Name("com.automate.dew.appIcon." + choice), object: nil)
        }
        show(defaults?.string(forKey: "appIcon") ?? "classic")
    }

    @objc private func iconChanged(_ note: Notification) {
        let choice = String(note.name.rawValue.dropFirst("com.automate.dew.appIcon.".count))
        defaults?.set(choice, forKey: "appIcon")
        show(choice)
    }

    private func show(_ choice: String) {
        guard let tile else { return }
        // The plug-in sits at Dew.app/Contents/PlugIns/DewDock.docktileplugin; the icons are in Dew's asset catalog.
        let app = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let name = "AppIconPreview-" + choice.prefix(1).uppercased() + choice.dropFirst()
        if choice != "classic", let image = Bundle(url: app)?.image(forResource: name) {
            let view = NSImageView(image: image)
            view.imageScaling = .scaleProportionallyUpOrDown
            tile.contentView = view
        } else {
            tile.contentView = nil
        }
        tile.display()
    }
}
