import AppKit

/// Presents the standard macOS About panel for the footer menu's "About OrcUsage" item.
///
/// As a menu-bar accessory app, OpenUsage is not the active app while the popover is showing, so the
/// app is activated first — otherwise the panel would open behind whatever app currently owns the
/// foreground. The panel still pulls the app icon and name from the bundle; version and build
/// lines are suppressed (empty options) so the marketing version is not shown in the UI. Credits
/// name the maintainers and link the GitHub repo. CFBundleShortVersionString / CFBundleVersion
/// stay in Info.plist and are unchanged.
enum AboutPanel {
    @MainActor
    static func present() {
        NSApp.activate(ignoringOtherApps: true)
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationVersion: "",
            .version: "",
            .credits: credits,
        ])
    }

    /// Centered, secondary-styled credits with the same two links as the rest of the app: the author's
    /// page and the GitHub repo. The standard panel renders `.link`-attributed runs as clickable.
    private static var credits: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center

        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]

        let credits = NSMutableAttributedString()
        credits.append(NSAttributedString(string: "Created by ", attributes: base))
        credits.append(link("Robin Ebers", "https://itsbyrob.in/x", base: base))
        credits.append(NSAttributedString(string: "\nMaintained also by ", attributes: base))
        credits.append(link("Mert", "https://github.com/validatedev", base: base))
        credits.append(NSAttributedString(string: " & ", attributes: base))
        credits.append(link("David", "https://github.com/davidarny", base: base))
        credits.append(NSAttributedString(string: "\n\nOpen source on ", attributes: base))
        credits.append(link("GitHub", "https://github.com/robinebers/openusage", base: base))
        return credits
    }

    private static func link(_ text: String, _ urlString: String, base: [NSAttributedString.Key: Any]) -> NSAttributedString {
        var attributes = base
        if let url = URL(string: urlString) {
            attributes[.link] = url
        }
        return NSAttributedString(string: text, attributes: attributes)
    }
}
