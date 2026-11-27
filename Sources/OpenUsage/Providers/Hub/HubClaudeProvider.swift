import Foundation

/// TheOrcDev fork: one row per Claude login in the CLIProxyAPI hub. Usage is read through the hub
/// (`CLIProxyHubTunnel`), so the hub owns the token; this provider never refreshes or stores it.
@MainActor
final class HubClaudeProvider: ProviderRuntime {
    let provider: Provider
    let account: CLIProxyHub.Account
    private let usageClient: ClaudeUsageClient
    private var lastGoodUsage: ClaudeMappedUsage?
    private var rateLimitedUntil: Date?
    private static let rateLimitCooldown: TimeInterval = 5 * 60

    init(account: CLIProxyHub.Account) {
        self.account = account
        self.provider = Provider(
            id: "claudehub-\(account.slug)",
            displayName: "Claude · \(account.email)",
            icon: .providerMark("claude")
        )
        self.usageClient = ClaudeUsageClient(httpClient: CLIProxyHubTunnel(fileName: account.fileName))
    }

    var defaultMetricIDs: [String] { ["session", "weekly", "sonnet", "extra"].map { "\(provider.id).\($0)" } }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "\(provider.id).session", provider: provider, title: "Session"),
            .percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly"),
            .percent(id: "\(provider.id).sonnet", provider: provider, title: "Sonnet"),
            .boundedDollars(id: "\(provider.id).extra", provider: provider, title: "Extra Usage", metricLabel: "Extra usage spent", limit: 100, valueWord: "spent")
        ]
    }

    func refresh() async -> ProviderSnapshot {
        let tag = LogTag.plugin(provider.id)
        let credentials = ClaudeOAuth()
        if let until = rateLimitedUntil, Date() < until {
            return snapshot(rateLimited(credentials: credentials, retryAfterSeconds: Int(until.timeIntervalSinceNow.rounded(.up))))
        }
        do {
            let config = try ClaudeAuthStore().oauthConfig()
            let response = try await usageClient.fetchUsage(accessToken: CLIProxyHub.tokenPlaceholder, config: config)
            if response.statusCode == 429 {
                let retry = ClaudeUsageMapper.parseRetryAfterSeconds(response, now: Date())
                rateLimitedUntil = Date().addingTimeInterval(TimeInterval(retry ?? Int(Self.rateLimitCooldown)))
                AppLog.info(tag, "rate-limited via hub")
                return snapshot(rateLimited(credentials: credentials, retryAfterSeconds: retry))
            }
            if response.statusCode == 401 || response.statusCode == 403 {
                AppLog.warn(tag, "hub login rejected by Anthropic (HTTP \(response.statusCode))")
                return ProviderSnapshot.error(provider: provider, message: "This hub login needs to sign in again on the CLIProxyAPI hub.")
            }
            let mapped = try ClaudeUsageMapper.mapUsageResponse(response, credentials: credentials, now: Date())
            lastGoodUsage = mapped
            rateLimitedUntil = nil
            AppLog.info(tag, "refresh ok via hub")
            return snapshot(mapped)
        } catch {
            AppLog.warn(tag, "refresh failed: \(error.localizedDescription)")
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    private func rateLimited(credentials: ClaudeOAuth, retryAfterSeconds: Int?) -> ClaudeMappedUsage {
        guard var mapped = lastGoodUsage else {
            return ClaudeUsageMapper.rateLimitedUsage(credentials: credentials, retryAfterSeconds: retryAfterSeconds)
        }
        mapped.lines.append(ClaudeUsageMapper.rateLimitedNote(retryAfterSeconds: retryAfterSeconds))
        return mapped
    }

    private func snapshot(_ mapped: ClaudeMappedUsage) -> ProviderSnapshot {
        var lines = mapped.lines
        MetricLine.appendNoDataIfNeeded(&lines)
        return ProviderSnapshot.make(provider: provider, plan: mapped.plan ?? "Hub", lines: lines, refreshedAt: Date())
    }
}
