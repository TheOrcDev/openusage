import Foundation

/// TheOrcDev fork: one row per Codex login in the CLIProxyAPI hub, read through the hub so the hub owns
/// (and refreshes) the token. Includes the rate-limit reset credits used to redeem Codex resets.
@MainActor
final class HubCodexProvider: ProviderRuntime {
    let provider: Provider
    let account: CLIProxyHub.Account
    private let usageClient: CodexUsageClient

    init(account: CLIProxyHub.Account) {
        self.account = account
        self.provider = Provider(
            id: "codexhub-\(account.slug)",
            displayName: "Codex · \(account.email)",
            icon: .providerMark("codex")
        )
        self.usageClient = CodexUsageClient(http: CLIProxyHubTunnel(fileName: account.fileName))
    }

    var defaultMetricIDs: [String] { ["session", "weekly", "credits", "rateLimitResets"].map { "\(provider.id).\($0)" } }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "\(provider.id).session", provider: provider, title: "Session"),
            .percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly"),
            .combined(id: "\(provider.id).credits", provider: provider, title: "Extra Usage", metricLabel: "Credits"),
            .values(id: "\(provider.id).rateLimitResets", provider: provider, title: "Rate Limit Resets", metricLabel: "Rate Limit Resets")
        ]
    }

    func refresh() async -> ProviderSnapshot {
        let tag = LogTag.plugin(provider.id)
        do {
            let token = CLIProxyHub.tokenPlaceholder
            let response = try await usageClient.fetchUsage(accessToken: token, accountID: nil)
            if response.statusCode == 401 || response.statusCode == 403 {
                AppLog.warn(tag, "hub login rejected by OpenAI (HTTP \(response.statusCode))")
                return ProviderSnapshot.error(provider: provider, message: "This hub login needs to sign in again on the CLIProxyAPI hub.")
            }
            let resetCredits = try? await usageClient.fetchResetCredits(accessToken: token, accountID: nil)
            var mapped = try CodexUsageMapper.mapUsageResponse(response, resetCredits: resetCredits, now: Date())
            mapped.lines = Self.relabelWeeklyOnlyWindow(mapped.lines)
            MetricLine.appendNoDataIfNeeded(&mapped.lines)
            AppLog.info(tag, "refresh ok via hub")
            return ProviderSnapshot.make(
                provider: provider,
                plan: mapped.plan ?? account.plan.map { $0.capitalized } ?? "Hub",
                lines: mapped.lines,
                refreshedAt: Date()
            )
        } catch {
            AppLog.warn(tag, "refresh failed: \(error.localizedDescription)")
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    /// Some plans report only a single 7-day primary window; show it as Weekly, not Session.
    static func relabelWeeklyOnlyWindow(_ lines: [MetricLine]) -> [MetricLine] {
        let hasWeekly = lines.contains { if case .progress(let label, _, _, _, _, _, _) = $0 { return label == "Weekly" }; return false }
        guard !hasWeekly else { return lines }
        return lines.map { line in
            if case .progress(let label, let used, let limit, let format, let resetsAt, let period, let color) = line,
               label == "Session", let period, period >= 6 * 24 * 60 * 60 * 1000 {
                return .progress(label: "Weekly", used: used, limit: limit, format: format,
                                 resetsAt: resetsAt, periodDurationMs: period, colorHex: color)
            }
            return line
        }
    }
}
