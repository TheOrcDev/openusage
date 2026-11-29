import XCTest
@testable import OpenUsage

final class ResetSpendEstimatorTests: XCTestCase {
    func testWindowsUsedCountsCurrentFractionAndPriorFullWeeks() {
        let now = ISO8601DateFormatter().date(from: "2026-11-29T16:00:00Z")!
        // Current week ends Dec 3, 40% used. Period 7 days. 30-day lookback starts Oct 30.
        let resetsAt = ISO8601DateFormatter().date(from: "2026-12-03T16:00:00Z")!
        let used = ResetSpendEstimator.windowsUsed(
            resetsAt: resetsAt,
            period: 7 * 86_400,
            usedPercent: 40,
            now: now,
            days: 30
        )
        // Current 0.40 + prior complete weeks inside Oct 30...Nov 26. Window starts:
        // current: Nov 26–Dec 3; prior: Nov 19–26, Nov 12–19, Nov 5–12, Oct 29–Nov 5 (leading partial).
        // Oct 29–Nov 5 overlaps Oct 30–Nov 5 ≈ 6 days >= 2 days → 1.0
        XCTAssertEqual(used, 0.40 + 4.0, accuracy: 0.05)
    }

    func testWindowsUsedFullCurrentCapsAtOne() {
        let now = ISO8601DateFormatter().date(from: "2026-11-29T16:00:00Z")!
        let resetsAt = ISO8601DateFormatter().date(from: "2026-12-03T16:00:00Z")!
        let used = ResetSpendEstimator.windowsUsed(
            resetsAt: resetsAt,
            period: 7 * 86_400,
            usedPercent: 100,
            now: now,
            days: 30
        )
        XCTAssertEqual(used, 5.0, accuracy: 0.05)
    }

    func testPeakWeekAveragesTheTopThreeWindows() {
        let start = ISO8601DateFormatter().date(from: "2026-11-01T00:00:00Z")!
        var daily: [TokenSpendSummary.DaySpend] = []
        // Ten busy days so several rolling windows sit at the $7,000 cap; the helper averages the top three.
        for i in 0..<17 {
            let cost = (i >= 7) ? 1000.0 : 100.0
            daily.append(.init(start: start.addingTimeInterval(TimeInterval(i) * 86_400), tokens: Int64(cost * 1_000), cost: cost))
        }
        let peak = ResetSpendEstimator.peakWeek(daily: daily)
        XCTAssertNotNil(peak)
        XCTAssertEqual(peak!.cost, 7_000, accuracy: 1)
        XCTAssertEqual(peak!.tokens, 7_000_000)
    }

    func testApplyUsesOfficialCodexLast30AndKeepsLogLine() {
        let now = ISO8601DateFormatter().date(from: "2026-11-29T16:00:00Z")!
        let resetsAt = ISO8601DateFormatter().date(from: "2026-12-03T16:00:00Z")!
        let snapshot = ProviderSnapshot(
            providerID: "codex@1d4ad464",
            displayName: "Codex Hub",
            plan: "Pro 200",
            lines: [
                .progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: resetsAt, periodDurationMs: 7 * 86_400 * 1000),
                .values(label: "Last 30 Days", values: [MetricValue(number: 4_424_938_638, kind: .count, label: "tokens")])
            ],
            refreshedAt: now
        )
        let log = TokenSpendSummary(
            families: [
                .init(name: "Codex", tokens: 4_499_670_162, outputTokens: 0, cost: 4_552),
                .init(name: "Claude", tokens: 100, outputTokens: 0, cost: 1),
            ],
            machines: [],
            days: 30,
            computedAt: now,
            scanSeconds: 1,
            includesOgreMirror: false,
            logTotalTokens: 4_499_670_262,
            logTotalCost: 4_553
        )
        let out = ResetSpendEstimator.apply(to: log, snapshots: [snapshot.providerID: snapshot], now: now)
        let codex = out.families.first { $0.name == "Codex Hub" }
        XCTAssertEqual(codex?.tokens, 4_424_938_638)
        XCTAssertEqual(out.logTotalTokens, 4_499_670_262)
        XCTAssertEqual(out.resetAccounts.first { $0.family == "Codex Hub" }?.resetsUsed ?? 0, 5.0, accuracy: 0.05)
    }

    func testApplyMasksEmailsInAccountLabelsAndLeavesProductNames() {
        let now = ISO8601DateFormatter().date(from: "2026-11-29T16:00:00Z")!
        let resetsAt = ISO8601DateFormatter().date(from: "2026-12-03T16:00:00Z")!
        let weekly = MetricLine.progress(
            label: "Weekly",
            used: 100,
            limit: 100,
            format: .percent,
            resetsAt: resetsAt,
            periodDurationMs: 7 * 86_400 * 1000
        )
        let claude = ProviderSnapshot(
            providerID: "claudehub-billing",
            displayName: "Claude · billing@example.com",
            plan: "Team",
            lines: [weekly],
            refreshedAt: now
        )
        let alreadyMasked = ProviderSnapshot(
            providerID: "claudehub-orc",
            displayName: "Claude · orc***@***",
            plan: "Team",
            lines: [weekly],
            refreshedAt: now
        )
        let antigravity = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            plan: "Neon High",
            lines: [
                .progress(label: "Gemini Weekly", used: 15, limit: 100, format: .percent, resetsAt: resetsAt, periodDurationMs: 7 * 86_400 * 1000)
            ],
            refreshedAt: now
        )
        let log = TokenSpendSummary(
            families: [
                .init(name: "Claude", tokens: 6_000_000_000, outputTokens: 0, cost: 3_000),
                .init(name: "Antigravity", tokens: 100_000, outputTokens: 0, cost: 10),
            ],
            machines: [],
            days: 30,
            computedAt: now,
            scanSeconds: 1,
            includesOgreMirror: false,
            dailyClaude: (0..<7).map { i in
                TokenSpendSummary.DaySpend(
                    start: now.addingTimeInterval(TimeInterval((i - 10) * 86_400)),
                    tokens: 1_000_000_000,
                    cost: 500
                )
            }
        )
        let out = ResetSpendEstimator.apply(
            to: log,
            snapshots: [
                claude.providerID: claude,
                alreadyMasked.providerID: alreadyMasked,
                antigravity.providerID: antigravity,
            ],
            now: now
        )
        let labels = out.resetAccounts.map(\.label)
        XCTAssertTrue(labels.contains("Claude · bil***@***"), labels.joined(separator: ", "))
        XCTAssertTrue(labels.contains("Claude · orc***@***"), labels.joined(separator: ", "))
        XCTAssertTrue(labels.contains("Antigravity"), labels.joined(separator: ", "))
        XCTAssertFalse(labels.contains(where: { $0.contains("example.com") || $0.contains("billing@") }))
    }
}
