import Foundation

/// TheOrcDev fork: Grok Bot usage. Grok Bot is Cursor's "Sand" product, so its weekly allowance is read
/// from Cursor's dashboard API with the signed-in Cursor account (same session the Cursor row uses).
/// This provider never refreshes or writes the Cursor token; the Cursor row owns that.
@MainActor
final class GrokBotProvider: ProviderRuntime {
    let provider = Provider(id: "grokbot", displayName: "Grok Bot", icon: .providerMark("grok"))
    private let authStore = CursorAuthStore()
    private let usageClient = CursorUsageClient()

    var defaultMetricIDs: [String] { ["grokbot.usage"] }

    var widgetDescriptors: [WidgetDescriptor] {
        [.percent(id: "grokbot.usage", provider: provider, title: "Grok Bot", metricLabel: "Grok Bot usage")]
    }

    func refresh() async -> ProviderSnapshot {
        let tag = LogTag.plugin(provider.id)
        guard let state = await loadOffMainActor({ [authStore] in authStore.loadAuthState() }),
              let token = state.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        else {
            return ProviderSnapshot.error(provider: provider, error: CursorAuthError.notLoggedIn)
        }
        if authStore.needsRefresh(token) {
            return ProviderSnapshot.error(provider: provider, message: "Cursor session expired. Sign in to Cursor (app or `agent login`).")
        }
        do {
            let response = try await usageClient.fetchGrokBotUsage(accessToken: token)
            guard (200..<300).contains(response.statusCode) else {
                AppLog.warn(tag, "usage request failed (HTTP \(response.statusCode))")
                return ProviderSnapshot.error(provider: provider, error: CursorUsageError.requestFailed(response.statusCode))
            }
            guard let body = ProviderParse.jsonObject(response.body) else {
                return ProviderSnapshot.error(provider: provider, error: CursorUsageError.invalidResponse)
            }
            var lines: [MetricLine] = []
            if let line = Self.mapGrokBotUsage(body) {
                lines.append(line)
            } else {
                lines.append(.badge(label: "Grok Bot usage", text: "No personal Grok Bot allowance"))
            }
            AppLog.info(tag, "refresh ok")
            return ProviderSnapshot.make(provider: provider, plan: nil, lines: lines, refreshedAt: Date())
        } catch {
            AppLog.warn(tag, "refresh failed: \(error.localizedDescription)")
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    /// Ported from upstream 0.8 `CursorUsageMapper.mapGrokBotUsage`.
    static func mapGrokBotUsage(_ usage: [String: Any]) -> MetricLine? {
        guard usage["usesPooledEnterpriseAllowance"] as? Bool != true,
              usage["hasNonZeroIncludedLimit"] as? Bool != false,
              usage["includedLimitZero"] as? Bool != true,
              let percent = ProviderParse.number(usage["usagePercent"]),
              percent >= 0
        else {
            return nil
        }
        let reset = (usage["nextResetTimestampUtc"] as? String).flatMap(OpenUsageISO8601.date(from:))
        let start = (usage["currentPeriodStart"] as? String).flatMap(OpenUsageISO8601.date(from:))
        let periodDurationMs: Int
        if let start, let reset, reset > start {
            periodDurationMs = Int(reset.timeIntervalSince(start) * 1000)
        } else {
            periodDurationMs = MetricPeriod.weekMs
        }
        return .progress(
            label: "Grok Bot usage",
            used: ProviderParse.clampPercent(percent),
            limit: 100,
            format: .percent,
            resetsAt: reset,
            periodDurationMs: periodDurationMs
        )
    }
}
