import Foundation

/// TheOrcDev fork: mask emails and account identifiers in the UI so screenshots can be shared
/// without exposing logins. On by default; Settings can turn it off. An email becomes the first
/// three letters of the local part plus `***@***` (`bil***@***`); a username becomes `the***`.
/// If two accounts in the same family would look identical, the prefix grows until they don't.
enum AccountPrivacy {
    static let key = "fork.hideAccountEmails"
    static let didChangeNotification = Notification.Name("fork.hideAccountEmails.didChange")

    /// Default ON when the key has never been written.
    static var hideEmails: Bool {
        guard UserDefaults.standard.object(forKey: key) != nil else { return true }
        return UserDefaults.standard.bool(forKey: key)
    }

    static func notifyChanged() {
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// All registered providers, used to disambiguate masks per family. Set once at launch.
    /// Lock-backed so the local usage API (and tests) can read it off the main actor.
    private static let catalogLock = NSLock()
    nonisolated(unsafe) private static var catalogStorage: [Provider] = []
    static var catalog: [Provider] {
        get { catalogLock.lock(); defer { catalogLock.unlock() }; return catalogStorage }
        set { catalogLock.lock(); catalogStorage = newValue; catalogLock.unlock() }
    }

    /// Family used for uniqueness, matching the accordion sections (Claude Hub, Codex Hub, …).
    static func familyID(for providerID: String) -> String {
        if providerID == "claude" || providerID.hasPrefix("claudehub-") { return "claude" }
        if providerID == "codex" || providerID.hasPrefix("codexhub-") { return "codex" }
        return providerID
    }

    static func defaultLoginLabel(for providerID: String) -> String? {
        switch providerID {
        case "claude": return "~/.claude (default)"
        case "codex": return "~/.codex (default)"
        default: return nil
        }
    }

    /// The identifier a row would show with emails visible: the part after " · ", or a default-login path.
    static func rawAccountLabel(for provider: Provider) -> String {
        if let label = defaultLoginLabel(for: provider.id) { return label }
        let name = provider.displayName
        if let range = name.range(of: " · ") {
            return String(name[range.upperBound...])
        }
        return name
    }

    /// Whether this provider would otherwise show an email or login identifier.
    static func needsAlias(_ provider: Provider) -> Bool {
        if defaultLoginLabel(for: provider.id) != nil { return false }
        if provider.id.hasPrefix("claudehub-") || provider.id.hasPrefix("codexhub-") { return true }
        if containsIdentifier(rawAccountLabel(for: provider)) || containsIdentifier(provider.displayName) {
            return true
        }
        // "Family · identifier" masks the identifier even when it's a username, not an email.
        return provider.displayName.contains(" · ")
    }

    /// Short label for accordion rows and summaries (`bil***@***`, `~/.claude (default)`, "Cursor").
    static func rowLabel(for provider: Provider, among catalog: [Provider], hideEmails: Bool = hideEmails) -> String {
        if let label = defaultLoginLabel(for: provider.id) { return label }
        if hideEmails, let mask = maskedLabel(for: provider, among: catalog) {
            return mask
        }
        return rawAccountLabel(for: provider)
    }

    /// Full name for headers, settings, context menus, and the menu bar
    /// (`Claude · bil***@***`, or the original `Claude · email` when the setting is off).
    static func displayName(for provider: Provider, among catalog: [Provider], hideEmails: Bool = hideEmails) -> String {
        if !hideEmails { return provider.displayName }
        guard let mask = maskedLabel(for: provider, among: catalog) else {
            return provider.displayName
        }
        if let range = provider.displayName.range(of: " · ") {
            return String(provider.displayName[..<range.lowerBound]) + " · " + mask
        }
        return mask
    }

    /// Replace emails and known account identifiers in a plan, org label, tooltip, or error string.
    static func sanitize(_ text: String?, among catalog: [Provider], hideEmails: Bool = hideEmails) -> String? {
        guard let text, !text.isEmpty else { return nil }
        guard hideEmails else { return text }
        let redacted = redact(text, among: catalog)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return redacted.isEmpty ? nil : redacted
    }

    static func containsIdentifier(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return emailRegex.firstMatch(in: text, options: [], range: range) != nil
            || danglingAtRegex.firstMatch(in: text, options: [], range: range) != nil
    }

    // MARK: - Main-actor conveniences (UI call sites)

    @MainActor
    static func rowLabel(for provider: Provider) -> String {
        rowLabel(for: provider, among: catalog)
    }

    @MainActor
    static func displayName(for provider: Provider) -> String {
        displayName(for: provider, among: catalog)
    }

    @MainActor
    static func sanitize(_ text: String?) -> String? {
        sanitize(text, among: catalog)
    }

    // MARK: - Masking

    private struct Identifier {
        let local: String
        let isEmail: Bool
    }

    /// Visible source of an account identifier, preferring an email over a product name.
    static func identifierSource(for provider: Provider) -> String? {
        if defaultLoginLabel(for: provider.id) != nil { return nil }
        let raw = rawAccountLabel(for: provider)
        if containsIdentifier(raw) || raw.contains("@") { return raw }
        if containsIdentifier(provider.displayName) { return provider.displayName }
        if needsAlias(provider) { return raw }
        return nil
    }

    static func parseIdentifier(_ raw: String) -> (local: String, isEmail: Bool)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let at = trimmed.firstIndex(of: "@") {
            let local = String(trimmed[..<at])
            guard !local.isEmpty else { return nil }
            return (local, true)
        }
        // A bare username; skip generic product labels.
        guard trimmed.count >= 3 else { return nil }
        return (trimmed, false)
    }

    /// Collision-aware mask for one provider among its family, or nil when the name can stay as-is.
    static func maskedLabel(for provider: Provider, among catalog: [Provider]) -> String? {
        guard needsAlias(provider), identifierSource(for: provider) != nil else { return nil }
        let family = familyID(for: provider.id)
        let peers = catalog.filter { familyID(for: $0.id) == family && needsAlias($0) }
        return uniqueMasks(for: peers)[provider.id]
    }

    /// Prefix length starts at 3 (or the full local part if shorter). Colliding peers in the same
    /// family grow one letter at a time until the masks differ or the local part runs out.
    static func uniqueMasks(for providers: [Provider]) -> [String: String] {
        var entries: [(id: String, local: String, isEmail: Bool)] = []
        for provider in providers {
            guard let source = identifierSource(for: provider),
                  let parsed = parseIdentifier(source) else { continue }
            entries.append((provider.id, parsed.local, parsed.isEmail))
        }
        var length = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, min(3, $0.local.count)) })
        func masks() -> [String: String] {
            Dictionary(uniqueKeysWithValues: entries.map { entry in
                (entry.id, renderMask(local: entry.local, isEmail: entry.isEmail, prefixLength: length[entry.id]!))
            })
        }
        while true {
            let current = masks()
            let groups = Dictionary(grouping: entries, by: { current[$0.id]! })
            var progressed = false
            for peers in groups.values where peers.count > 1 {
                for peer in peers where length[peer.id]! < peer.local.count {
                    length[peer.id]! += 1
                    progressed = true
                }
            }
            if !progressed { break }
        }
        return masks()
    }

    static func renderMask(local: String, isEmail: Bool, prefixLength: Int) -> String {
        let count = min(max(prefixLength, 0), local.count)
        let prefix = String(local.prefix(count))
        return isEmail ? "\(prefix)***@***" : "\(prefix)***"
    }

    static func maskStandalone(_ raw: String, minimumPrefix: Int = 3) -> String? {
        guard let parsed = parseIdentifier(raw) else { return nil }
        return renderMask(local: parsed.local, isEmail: parsed.isEmail, prefixLength: minimumPrefix)
    }

    // MARK: - Redaction of free text (plans, errors, tooltips)

    private static let emailRegex = try! NSRegularExpression(
        pattern: #"[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}"#,
        options: [.caseInsensitive]
    )
    private static let danglingAtRegex = try! NSRegularExpression(
        pattern: #"[A-Z0-9._%+\-]+@"#,
        options: [.caseInsensitive]
    )

    /// Common mailbox local-parts we never treat as a unique username (too easy to collide with UI copy).
    private static let genericLocalParts: Set<String> = [
        "support", "billing", "feedback", "sponsors", "admin", "team", "info",
        "hello", "contact", "noreply", "no-reply", "sales", "help", "mail", "orc",
    ]

    private static func isDistinctiveLocalPart(_ local: String) -> Bool {
        let trimmed = local.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 6 else { return false }
        if genericLocalParts.contains(trimmed.lowercased()) { return false }
        return trimmed.count >= 8 || trimmed.contains(where: \.isNumber)
    }

    private static func redact(_ text: String, among catalog: [Provider]) -> String {
        var result = text
        let masksByID = Dictionary(uniqueKeysWithValues: catalog.compactMap { provider -> (String, String)? in
            uniqueMasks(for: catalog.filter { familyID(for: $0.id) == familyID(for: provider.id) && needsAlias($0) })[provider.id]
                .map { (provider.id, $0) }
        })

        func replace(_ regex: NSRegularExpression) {
            let range = NSRange(result.startIndex..., in: result)
            let matches = regex.matches(in: result, options: [], range: range).reversed()
            for match in matches {
                guard let swiftRange = Range(match.range, in: result) else { continue }
                let raw = String(result[swiftRange])
                let replacement = maskForRaw(raw, catalog: catalog, masksByID: masksByID)
                    ?? maskStandalone(raw)
                    ?? "***"
                result.replaceSubrange(swiftRange, with: replacement)
            }
        }
        replace(emailRegex)
        replace(danglingAtRegex)

        // Distinctive known usernames that aren't already email-shaped in the leftover text.
        var tokens: [(raw: String, mask: String)] = []
        for provider in catalog {
            guard let source = identifierSource(for: provider),
                  let parsed = parseIdentifier(source),
                  isDistinctiveLocalPart(parsed.local),
                  let mask = masksByID[provider.id] ?? maskStandalone(source)
            else { continue }
            tokens.append((parsed.local, parsed.isEmail ? String(mask.prefix(while: { $0 != "@" })) + (mask.contains("@") ? "" : "") : mask))
            // For emails, also offer a username-style mask (`the***`) when the local part appears bare.
            if parsed.isEmail {
                tokens.append((parsed.local, renderMask(local: parsed.local, isEmail: false, prefixLength: 3)))
            }
        }
        for token in tokens.sorted(by: { $0.raw.count > $1.raw.count }) {
            result = result.replacingOccurrences(of: token.raw, with: token.mask, options: [.caseInsensitive])
        }
        while result.contains("  ") {
            result = result.replacingOccurrences(of: "  ", with: " ")
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: " ·,;/-–—"))
    }

    private static func maskForRaw(_ raw: String, catalog: [Provider], masksByID: [String: String]) -> String? {
        let needle = raw.lowercased()
        for provider in catalog {
            guard let source = identifierSource(for: provider) else { continue }
            if source.lowercased() == needle || source.lowercased().hasPrefix(needle) || needle.hasPrefix(source.lowercased()) {
                return masksByID[provider.id] ?? maskStandalone(source)
            }
            if let parsed = parseIdentifier(source), (parsed.local + "@").lowercased() == needle {
                return masksByID[provider.id] ?? maskStandalone(source)
            }
        }
        return maskStandalone(raw)
    }
}
