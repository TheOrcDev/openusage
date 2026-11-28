import Foundation

/// One quota bucket inside an Antigravity quota group (weekly or 5-hour), as reported by
/// `agy /usage` and `RetrieveUserQuotaSummary`.
struct AntigravityQuotaBucket: Sendable, Equatable {
    var id: String?
    var name: String
    var window: String?
    var remainingFraction: Double
    var resetTime: Date?
}

/// A shared quota pool (e.g. "Gemini Models" or "Claude and GPT models").
struct AntigravityQuotaGroup: Sendable, Equatable {
    var name: String
    var description: String?
    var buckets: [AntigravityQuotaBucket]
}

extension AntigravityUsageMapper {
    static let geminiWeeklyLabel = "Gemini Weekly"
    static let geminiFiveHourLabel = "Gemini 5-hour"
    static let claudeWeeklyLabel = "Claude & GPT Weekly"
    static let claudeFiveHourLabel = "Claude & GPT 5-hour"

    /// `agy -p "/usage" --output-format json` wraps the summary in `command.data`.
    static func parseUsageCommandJSON(_ data: Data) -> [AntigravityQuotaGroup]? {
        parseQuotaSummary(data)
    }

    /// Accepts the CLI wrapper, a bare `{groups:[…]}`, or `{quotaSummary:{groups:[…]}}`.
    static func parseQuotaSummary(_ data: Data) -> [AntigravityQuotaGroup]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let payload = unwrapQuotaPayload(root)
        guard let rawGroups = payload["groups"] as? [[String: Any]], !rawGroups.isEmpty else {
            return nil
        }
        let groups = rawGroups.compactMap(parseGroup)
        return groups.isEmpty ? nil : groups
    }

    static func usesNeonHigh(_ groups: [AntigravityQuotaGroup]) -> Bool {
        groups.contains { group in
            let haystack = "\(group.name) \(group.description ?? "")".lowercased()
            return haystack.contains("gemini") && haystack.contains("neon")
        }
    }

    /// Plan badge: keep the tier (Ultra/Pro) and mention Neon High when that model shares the Gemini pool.
    static func planWithHighlight(_ plan: String?, groups: [AntigravityQuotaGroup]) -> String? {
        if usesNeonHigh(groups) {
            if let plan, !plan.lowercased().contains("neon") { return "\(plan) · Neon High" }
            return plan ?? "Neon High"
        }
        return plan
    }

    /// One meter per bucket, Gemini first, weekly before the 5-hour window.
    static func buildSummaryLines(_ groups: [AntigravityQuotaGroup]) -> [MetricLine] {
        var lines: [(sort: String, line: MetricLine)] = []
        for group in groups {
            let family = groupFamily(group.name)
            for bucket in group.buckets {
                let window = bucketWindow(bucket)
                let label = lineLabel(family: family, window: window)
                let period = window == .weekly ? MetricPeriod.weekMs : quotaPeriodMs
                let reset = sanitizedReset(bucket.resetTime)
                lines.append((
                    sort: (family == .gemini ? "0" : "1") + (window == .weekly ? "a" : "b"),
                    line: line(pool: label, fraction: bucket.remainingFraction, resetTime: reset, periodDurationMs: period)
                ))
            }
        }
        return lines.sorted { $0.sort < $1.sort }.map(\.line)
    }

    static func line(pool: String, fraction: Double, resetTime: Date?, periodDurationMs: Int) -> MetricLine {
        let clamped = max(0, min(1, fraction))
        let used = (1 - clamped) * 100
        return .progress(
            label: pool,
            used: used.rounded(),
            limit: 100,
            format: .percent,
            resetsAt: resetTime,
            periodDurationMs: periodDurationMs
        )
    }

    // MARK: - Parsing helpers

    private static func unwrapQuotaPayload(_ root: [String: Any]) -> [String: Any] {
        if let command = root["command"] as? [String: Any], let data = command["data"] as? [String: Any] {
            return data
        }
        if let summary = root["quotaSummary"] as? [String: Any] ?? root["quota_summary"] as? [String: Any] {
            return summary
        }
        return root
    }

    private static func parseGroup(_ raw: [String: Any]) -> AntigravityQuotaGroup? {
        let name = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard let name else { return nil }
        let description = (raw["description"] as? String)?.nilIfEmpty
        let rawBuckets = raw["buckets"] as? [[String: Any]] ?? []
        let buckets = rawBuckets.compactMap(parseBucket)
        guard !buckets.isEmpty else { return nil }
        return AntigravityQuotaGroup(name: name, description: description, buckets: buckets)
    }

    private static func parseBucket(_ raw: [String: Any]) -> AntigravityQuotaBucket? {
        let remaining = number(raw["remaining_fraction"]) ?? number(raw["remainingFraction"])
        guard let remaining else { return nil }
        let name = (raw["name"] as? String)?.nilIfEmpty ?? (raw["id"] as? String) ?? "Quota"
        let resetRaw = (raw["reset_time"] as? String) ?? (raw["resetTime"] as? String)
        return AntigravityQuotaBucket(
            id: raw["id"] as? String,
            name: name,
            window: raw["window"] as? String,
            remainingFraction: remaining,
            resetTime: resetRaw.flatMap(OpenUsageISO8601.date(from:))
        )
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? Int { return Double(n) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private enum Family { case gemini, claude }
    private enum Window { case weekly, fiveHour }

    private static func groupFamily(_ name: String) -> Family {
        name.lowercased().contains("gemini") ? .gemini : .claude
    }

    private static func bucketWindow(_ bucket: AntigravityQuotaBucket) -> Window {
        let haystack = "\(bucket.id ?? "") \(bucket.window ?? "") \(bucket.name)".lowercased()
        if haystack.contains("week") { return .weekly }
        return .fiveHour
    }

    private static func lineLabel(family: Family, window: Window) -> String {
        switch (family, window) {
        case (.gemini, .weekly): return geminiWeeklyLabel
        case (.gemini, .fiveHour): return geminiFiveHourLabel
        case (.claude, .weekly): return claudeWeeklyLabel
        case (.claude, .fiveHour): return claudeFiveHourLabel
        }
    }

    /// The unused Claude/GPT pool reports the Unix epoch as a reset; hide that rather than "Resets in 56 years".
    static func sanitizedReset(_ date: Date?) -> Date? {
        guard let date, date.timeIntervalSince1970 > 1_000_000_000 else { return nil } // ~2001
        return date
    }
}
