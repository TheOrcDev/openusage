import SwiftUI

/// Stable per-account colors so a hub login uses the same slice/ring color in the summary donut,
/// the provider donut, and the row rings. Assignment is by sorted provider id, not display order,
/// so hiding emails or reordering rows doesn't shuffle the palette.
enum AccountPalette {
    static let swatches: [Color] = [
        Color(red: 0.20, green: 0.51, blue: 0.93),
        Color(red: 0.62, green: 0.35, blue: 0.86),
        Color(red: 0.15, green: 0.68, blue: 0.64),
        Color(red: 0.91, green: 0.45, blue: 0.18),
        Color(red: 0.35, green: 0.34, blue: 0.84),
        Color(red: 0.90, green: 0.27, blue: 0.54),
        Color(red: 0.30, green: 0.69, blue: 0.31),
        Color(red: 0.64, green: 0.47, blue: 0.29),
        Color(red: 0.18, green: 0.67, blue: 0.84),
        Color(red: 0.80, green: 0.62, blue: 0.12)
    ]

    static let claude = Color(red: 0.85, green: 0.45, blue: 0.22)
    static let codex = Color(red: 0.10, green: 0.58, blue: 0.48)
    static let antigravity = Color(red: 0.80, green: 0.62, blue: 0.12)
    static let cursor = Color(red: 0.35, green: 0.34, blue: 0.84)
    static let mac = Color(red: 0.20, green: 0.51, blue: 0.93)
    static let ogre = Color(red: 0.55, green: 0.33, blue: 0.80)

    static func color(for id: String, in ids: [String]) -> Color {
        let sorted = Array(Set(ids)).sorted()
        let index = sorted.firstIndex(of: id) ?? 0
        return swatches[index % swatches.count]
    }

    static func provider(_ name: String) -> Color {
        switch name.lowercased() {
        case "claude", "claude hub": return claude
        case "codex", "codex hub": return codex
        case "antigravity": return antigravity
        case "cursor": return cursor
        case "mac": return mac
        case "ogre": return ogre
        default: return color(for: name.lowercased(), in: [name.lowercased()])
        }
    }
}
