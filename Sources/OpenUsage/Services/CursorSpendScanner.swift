import Foundation

/// 30-day Cursor token and cost totals from the dashboard usage-events CSV, using
/// the same session cookie / access token the Cursor provider already reads from
/// `state.vscdb`. The official export can lag; callers should surface the latest
/// event date when it does. Grok Bot product rows (`grok-bot*`) are left out so
/// they are not mixed into the Cursor slice. Tokens and cost are never logged.
enum CursorSpendScanner {
    struct Result: Sendable, Equatable {
        var tokens: Int64
        var outputTokens: Int64
        var cost: Double
        var unavailable: Bool
        var latestEvent: Date?
        var rowCount: Int
    }

    static let lagInterval: TimeInterval = 12 * 60 * 60

    static func scan(
        days: Int,
        now: Date = Date(),
        authStore: CursorAuthStore = CursorAuthStore(),
        client: CursorUsageClient = CursorUsageClient()
    ) async -> Result {
        let missing = Result(tokens: 0, outputTokens: 0, cost: 0, unavailable: true, latestEvent: nil, rowCount: 0)
        guard var state = authStore.loadAuthState() else { return missing }

        var access = state.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if authStore.needsRefresh(access) {
            if let refreshed = try? await refreshAccessToken(state: state, authStore: authStore, client: client) {
                state.accessToken = refreshed
                access = refreshed
            }
        }
        guard let access else { return missing }

        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -(days - 1), to: startOfToday) ?? startOfToday

        guard let response = try? await client.fetchUsageCSV(accessToken: access, start: start, end: now),
              (200..<300).contains(response.statusCode),
              let csv = String(data: response.body, encoding: .utf8),
              !csv.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            AppLog.info(.config, "cursor 30d spend: usage CSV unavailable")
            return missing
        }

        let rows = CursorUsageCSV.parse(csv: csv).filter { row in
            row.date >= start && row.date <= now && !isGrokBotModel(row.model)
        }
        let tokens = rows.reduce(Int64(0)) { $0 + Int64($1.tokens.total) }
        let output = rows.reduce(Int64(0)) { $0 + Int64($1.tokens.output) }
        let cost = rows.reduce(0.0) { $0 + $1.imputedCostDollars }
        let latest = rows.map(\.date).max()
        let asOf = latest.map { ISO8601DateFormatter().string(from: $0) } ?? "none"
        AppLog.info(.config, "cursor 30d spend: rows=\(rows.count) tokens=\(tokens) asOf=\(asOf)")
        return Result(
            tokens: tokens,
            outputTokens: output,
            cost: cost,
            unavailable: false,
            latestEvent: latest,
            rowCount: rows.count
        )
    }

    static func isGrokBotModel(_ model: String) -> Bool {
        model.lowercased().contains("grok-bot")
    }

    static func isLagging(latestEvent: Date, now: Date) -> Bool {
        now.timeIntervalSince(latestEvent) >= lagInterval
    }

    private static func refreshAccessToken(
        state: CursorAuthState,
        authStore: CursorAuthStore,
        client: CursorUsageClient
    ) async throws -> String? {
        guard let refresh = state.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            return nil
        }
        let response = try await client.refreshToken(refresh)
        guard (200..<300).contains(response.statusCode),
              let body = ProviderParse.jsonObject(response.body),
              body["shouldLogout"] as? Bool != true,
              let access = (body["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        else {
            return nil
        }
        do {
            try authStore.saveAccessToken(access, source: state.source)
        } catch {
            AppLog.error(LogTag.auth("cursor"), "failed to persist rotated access token to the Cursor state DB; using it for this session only")
        }
        return access
    }
}
