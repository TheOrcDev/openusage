import Foundation

/// TheOrcDev fork: how a provider family (e.g. Claude Hub's six logins) rolls up to a header percent.
///
/// The header used to show the *max* of every session/weekly/sonnet meter across accounts, so one
/// account at a weekly cap — or a stale session window that had already reset — painted the whole
/// group as 100% used. Capacity is the mean of each account's overall weekly utilization (session
/// is a short window and is ignored here). An account is "at limit" only when that weekly window
/// is exhausted.
struct FamilyUsageSummary: Equatable {
    /// Average weekly used percent across accounts that have a weekly meter (0...100).
    var averageUsed: Double
    /// 100 − averageUsed, i.e. the mean leftover weekly capacity.
    var capacityLeft: Double { max(0, 100 - averageUsed) }
    var atLimitCount: Int
    var accountCount: Int
    var mostRoomLabel: String?
    var mostRoomUsed: Double?

    static let atLimitThreshold: Double = 99.5

    struct Account: Equatable {
        var label: String
        /// Overall (weekly) used percent, if the account has a weekly meter.
        var weeklyUsed: Double?
    }

    static func usedPercent(_ data: WidgetData, now: Date = Date()) -> Double {
        let limit = data.limit ?? 100
        guard limit > 0 else { return 0 }
        return min(max(data.currentUsed(now: now) / limit * 100, 0), 100)
    }

    /// The overall-capacity meter: a weekly window when present, otherwise nil (session-only
    /// accounts don't drive the family headline).
    static func weeklyUsed(in rows: [WidgetData], now: Date = Date()) -> Double? {
        let meters = rows.filter { $0.kind == .percent && $0.isBounded && $0.hasData }
        guard let weekly = meters.first(where: { $0.title.localizedCaseInsensitiveContains("week") }) else {
            return nil
        }
        return usedPercent(weekly, now: now)
    }

    static func make(accounts: [Account]) -> FamilyUsageSummary? {
        let withWeekly = accounts.compactMap { account -> (String, Double)? in
            guard let used = account.weeklyUsed else { return nil }
            return (account.label, used)
        }
        guard !withWeekly.isEmpty else { return nil }
        let average = withWeekly.reduce(0) { $0 + $1.1 } / Double(withWeekly.count)
        let atLimit = withWeekly.filter { $0.1 >= atLimitThreshold }.count
        let mostRoom = withWeekly.min(by: { $0.1 < $1.1 })
        return FamilyUsageSummary(
            averageUsed: average,
            atLimitCount: atLimit,
            accountCount: accounts.count,
            mostRoomLabel: mostRoom?.0,
            mostRoomUsed: mostRoom?.1
        )
    }

    func headline() -> String {
        "\(Int(averageUsed.rounded()))%"
    }

    func subtitle() -> String {
        var parts: [String] = []
        parts.append(String(format: "%.0f%% left", capacityLeft.rounded()))
        if atLimitCount > 0 {
            parts.append("\(atLimitCount) of \(accountCount) at weekly limit")
        }
        if atLimitCount < accountCount, let label = mostRoomLabel, let used = mostRoomUsed {
            parts.append("most room: \(label) \(Int(used.rounded()))%")
        }
        return parts.joined(separator: " · ")
    }
}
