import Foundation

/// One account (or official 30-day source) in the reset-window spend estimate.
struct ResetAccountRow: Sendable, Equatable, Identifiable {
    var id: String
    var family: String
    var label: String
    var plan: String?
    var windowLabel: String
    var avgTokens: Int64
    var avgCost: Double
    var resetsUsed: Double
    var tokens: Int64
    var cost: Double
    var note: String?
}

enum ResetSpendEstimator {
    /// Walk a usage window backward over `days` and count how many resets were used.
    /// The current window contributes `usedPercent / 100`. Completed prior windows fully
    /// inside the lookback count as 1. A leading partial window counts as 1 if at least
    /// two days overlap (these caps are typically exhausted early in the window), otherwise
    /// the overlap fraction.
    static func windowsUsed(
        resetsAt: Date?,
        period: TimeInterval,
        usedPercent: Double,
        now: Date,
        days: Int
    ) -> Double {
        let fraction = min(1, max(0, usedPercent / 100))
        guard period > 0, let resetsAt else { return fraction }
        let lookbackStart = now.addingTimeInterval(-TimeInterval(days) * 86_400)
        var total = 0.0
        var windowEnd = resetsAt
        var isCurrent = true
        var guardCount = 0
        while windowEnd > lookbackStart, guardCount < 24 {
            let windowStart = windowEnd.addingTimeInterval(-period)
            if isCurrent {
                // Stale snapshot whose reported window has already ended: still apply the
                // last-known utilization to that window, then count later fully-elapsed
                // windows as used (the bar was already at the cap).
                if windowEnd <= now {
                    total += usedPercent >= 90 ? 1.0 : fraction
                } else {
                    total += fraction
                }
                isCurrent = false
            } else {
                let overlapEnd = min(windowEnd, now)
                let overlapStart = max(windowStart, lookbackStart)
                if overlapEnd > overlapStart {
                    let overlap = overlapEnd.timeIntervalSince(overlapStart)
                    if overlap >= period * 0.95 || overlap >= 2 * 86_400 {
                        total += 1.0
                    } else {
                        total += overlap / period
                    }
                }
            }
            windowEnd = windowStart
            guardCount += 1
        }
        return total
    }

    /// Largest (and, when enough exist, mean of the top three) rolling 7-day log totals.
    /// Used as the measured "fleet burned one full week at the cap" level.
    static func peakWeek(daily: [TokenSpendSummary.DaySpend]) -> (tokens: Int64, cost: Double)? {
        let days = daily.sorted { $0.start < $1.start }
        guard days.count >= 3 else { return nil }
        var windows: [(Int64, Double)] = []
        if days.count >= 7 {
            for end in 6..<days.count {
                let slice = days[(end - 6)...end]
                windows.append((slice.reduce(0) { $0 + $1.tokens }, slice.reduce(0) { $0 + $1.cost }))
            }
        } else {
            windows.append((days.reduce(0) { $0 + $1.tokens }, days.reduce(0) { $0 + $1.cost }))
        }
        guard !windows.isEmpty else { return nil }
        let top = windows.sorted { $0.1 > $1.1 }.prefix(3)
        let tokens = top.reduce(Int64(0)) { $0 + $1.0 } / Int64(top.count)
        let cost = top.reduce(0.0) { $0 + $1.1 } / Double(top.count)
        return (tokens, cost)
    }

    static func apply(
        to summary: TokenSpendSummary,
        snapshots: [String: ProviderSnapshot],
        now: Date = Date()
    ) -> TokenSpendSummary {
        let days = max(summary.days, 1)
        let logFamilies = summary.families
        func logFamily(_ key: String) -> TokenSpendSummary.Family? {
            logFamilies.first { TokenSpendSummary.cardKey($0.name) == key }
        }

        var accounts: [ResetAccountRow] = []
        var resetFamilies: [TokenSpendSummary.Family] = []

        // MARK: Claude Hub — weekly windows, avg from peak 100%-style log weeks.
        let fresh = freshSnapshots(snapshots, now: now)
        let claudeSnaps = fresh.filter {
            $0.providerID == "claude" || $0.providerID.hasPrefix("claude@") || $0.providerID.hasPrefix("claudehub-")
        }.sorted { $0.providerID < $1.providerID }
        let claudeLog = logFamily("claude")
        let claudePeak = peakWeek(daily: summary.dailyClaude)
        let claudeAccountCount = max(claudeSnaps.count, 1)
        let claudeAvgTokens = claudePeak.map { $0.tokens / Int64(claudeAccountCount) }
            ?? ((claudeLog?.tokens ?? 0) / Int64(max(days / 7, 1)) / Int64(claudeAccountCount))
        let claudeAvgCost = claudePeak.map { $0.cost / Double(claudeAccountCount) }
            ?? ((claudeLog?.cost ?? 0) / Double(max(days / 7, 1)) / Double(claudeAccountCount))

        var claudeTokens: Int64 = 0
        var claudeCost: Double = 0
        if !claudeSnaps.isEmpty {
            for snap in claudeSnaps {
                let weekly = window(in: snap, labels: ["Weekly", "seven_day", "7-day"])
                let used = weekly?.used ?? 0
                let period = periodSeconds(weekly?.periodDurationMs) ?? (7 * 86_400)
                let resets = windowsUsed(
                    resetsAt: weekly?.resetsAt,
                    period: period,
                    usedPercent: used,
                    now: now,
                    days: days
                )
                let tokens = Int64((Double(claudeAvgTokens) * resets).rounded())
                let cost = claudeAvgCost * resets
                claudeTokens += tokens
                claudeCost += cost
                accounts.append(ResetAccountRow(
                    id: snap.providerID,
                    family: "Claude Hub",
                    label: maskedLabel(snap),
                    plan: snap.plan,
                    windowLabel: "Weekly",
                    avgTokens: claudeAvgTokens,
                    avgCost: claudeAvgCost,
                    resetsUsed: resets,
                    tokens: tokens,
                    cost: cost,
                    note: claudePeak == nil ? "avg from 30-day logs" : "avg from busiest full weeks in logs"
                ))
            }
            // Rate-limited fetches have no weekly bar; use the median of siblings so we
            // don't drop a known maxed account from the 30-day estimate.
            let measured = accounts.filter { $0.family == "Claude Hub" && $0.resetsUsed > 0 }.map(\.resetsUsed).sorted()
            if let mid = measured.isEmpty ? nil : measured[measured.count / 2] {
                for i in accounts.indices where accounts[i].family == "Claude Hub" && accounts[i].resetsUsed == 0 {
                    accounts[i].resetsUsed = mid
                    accounts[i].tokens = Int64((Double(accounts[i].avgTokens) * mid).rounded())
                    accounts[i].cost = accounts[i].avgCost * mid
                    accounts[i].note = "rate limited; resets assumed from sibling accounts"
                    claudeTokens += accounts[i].tokens
                    claudeCost += accounts[i].cost
                }
            }
            resetFamilies.append(.init(
                name: "Claude Hub",
                tokens: claudeTokens,
                outputTokens: claudeLog?.outputTokens ?? 0,
                cost: claudeCost,
                costEstimated: true
            ))
        } else if let claudeLog {
            resetFamilies.append(named("Claude Hub", claudeLog, estimated: false))
        }

        // MARK: Codex Hub — official last-30 tokens when present, else peak-week × weekly resets.
        let codexSnaps = fresh.filter {
            $0.providerID == "codex" || $0.providerID.hasPrefix("codex@") || $0.providerID.hasPrefix("codexhub-")
        }.sorted { lhs, rhs in
            // Prefer a hub snapshot that still has a Weekly line over a leftover "codex" row.
            let lw = window(in: lhs, labels: ["Weekly", "Week", "secondary"]) != nil
            let rw = window(in: rhs, labels: ["Weekly", "Week", "secondary"]) != nil
            if lw != rw { return lw && !rw }
            return lhs.refreshedAt > rhs.refreshedAt
        }
        let codexLog = logFamily("codex")
        if let snap = codexSnaps.first {
            let weekly = window(in: snap, labels: ["Weekly", "Week", "secondary"])
            let session = window(in: snap, labels: ["Session", "5h", "primary"])
            let chosen = weekly ?? session
            let period = periodSeconds(chosen?.periodDurationMs) ?? (7 * 86_400)
            let used = chosen?.used ?? 0
            let resets = windowsUsed(
                resetsAt: chosen?.resetsAt,
                period: period,
                usedPercent: used,
                now: now,
                days: days
            )
            let official = last30Tokens(in: snap)
            let logTokens = max(codexLog?.tokens ?? 0, 1)
            let logCost = codexLog?.cost ?? 0
            let tokens: Int64
            let cost: Double
            let avgTokens: Int64
            let avgCost: Double
            let note: String
            if let official, official > 0 {
                tokens = official
                cost = logCost > 0 ? logCost * (Double(official) / Double(logTokens)) : 0
                let denom = max(resets, 1)
                avgTokens = Int64((Double(official) / denom).rounded())
                avgCost = cost / denom
                note = "official last-30 tokens ÷ weekly resets, $ at API prices"
            } else {
                // Official last-30 tile is often omitted (spend tiles disabled). The 30-day
                // log total agrees with that official figure when both exist, so use it and
                // derive the per-reset average. Do not multiply a peak week — quiet weeks
                // on this plan are real.
                tokens = codexLog?.tokens ?? 0
                cost = logCost
                let denom = max(resets, 1)
                avgTokens = Int64((Double(tokens) / denom).rounded())
                avgCost = cost / denom
                note = "30-day session logs ÷ weekly resets, $ at API prices"
            }
            accounts.append(ResetAccountRow(
                id: snap.providerID,
                family: "Codex Hub",
                label: maskedLabel(snap),
                plan: snap.plan,
                windowLabel: chosen?.label ?? "Weekly",
                avgTokens: avgTokens,
                avgCost: avgCost,
                resetsUsed: resets,
                tokens: tokens,
                cost: cost,
                note: note
            ))
            resetFamilies.append(.init(
                name: "Codex Hub",
                tokens: tokens,
                outputTokens: codexLog?.outputTokens ?? 0,
                cost: cost,
                costEstimated: official == nil
            ))
        } else if let codexLog {
            resetFamilies.append(named("Codex Hub", codexLog, estimated: false))
        }

        // MARK: Antigravity — weekly/5h if we have a snapshot, otherwise logs.
        let agLog = logFamily("antigravity")
        if let snap = fresh.first(where: { $0.providerID == "antigravity" || $0.providerID.hasPrefix("antigravity") }),
           let agLog, !agLog.unavailable {
            let weekly = window(in: snap, labels: ["Weekly", "Gemini Weekly", "geminiWeekly"])
                ?? window(in: snap, labels: ["Session", "Five-Hour", "5h"])
            let period = periodSeconds(weekly?.periodDurationMs) ?? (7 * 86_400)
            let resets = windowsUsed(
                resetsAt: weekly?.resetsAt,
                period: period,
                usedPercent: weekly?.used ?? 0,
                now: now,
                days: days
            )
            let peak = peakWeek(daily: []) // no per-day AG yet; fall back to logs / resets
            let avgTokens: Int64
            let avgCost: Double
            if resets > 0 {
                avgTokens = Int64((Double(agLog.tokens) / max(resets, 0.01)).rounded())
                avgCost = agLog.cost / max(resets, 0.01)
            } else {
                avgTokens = agLog.tokens
                avgCost = agLog.cost
            }
            // Without a measured full-window AG average independent of the 30-day log total,
            // keep the log total so we don't invent a second number.
            _ = peak
            accounts.append(ResetAccountRow(
                id: snap.providerID,
                family: "Antigravity",
                label: maskedLabel(snap),
                plan: snap.plan,
                windowLabel: weekly?.label ?? "30-day logs",
                avgTokens: avgTokens,
                avgCost: avgCost,
                resetsUsed: max(resets, 1),
                tokens: agLog.tokens,
                cost: agLog.cost,
                note: "quota windows observed; 30-day total from conversation logs"
            ))
            resetFamilies.append(named("Antigravity", agLog, estimated: agLog.costEstimated))
        } else if let agLog {
            if !agLog.unavailable {
                accounts.append(ResetAccountRow(
                    id: "antigravity",
                    family: "Antigravity",
                    label: "Antigravity",
                    plan: nil,
                    windowLabel: "30-day logs",
                    avgTokens: agLog.tokens,
                    avgCost: agLog.cost,
                    resetsUsed: 1,
                    tokens: agLog.tokens,
                    cost: agLog.cost,
                    note: "no reset-window snapshot"
                ))
            }
            resetFamilies.append(named("Antigravity", agLog, estimated: agLog.costEstimated))
        }

        // MARK: Cursor — no provider reset window; official/CSV 30-day total.
        let cursorLog = logFamily("cursor")
        if let cursorLog {
            if !cursorLog.unavailable {
                accounts.append(ResetAccountRow(
                    id: "cursor",
                    family: "Cursor",
                    label: "Cursor",
                    plan: snapshots["cursor"]?.plan,
                    windowLabel: "30-day usage",
                    avgTokens: cursorLog.tokens,
                    avgCost: cursorLog.cost,
                    resetsUsed: 1,
                    tokens: cursorLog.tokens,
                    cost: cursorLog.cost,
                    note: "no reset window; 30-day usage CSV"
                ))
            }
            resetFamilies.append(named("Cursor", cursorLog, estimated: cursorLog.costEstimated))
        }

        let logTokens = logFamilies.reduce(Int64(0)) { $0 + ($1.unavailable ? 0 : $1.tokens) }
        let logCost = logFamilies.reduce(0.0) { $0 + ($1.unavailable ? 0 : $1.cost) }

        return TokenSpendSummary(
            families: resetFamilies,
            machines: summary.machines,
            days: summary.days,
            computedAt: summary.computedAt,
            scanSeconds: summary.scanSeconds,
            includesOgreMirror: summary.includesOgreMirror,
            logTotalTokens: logTokens,
            logTotalCost: logCost,
            resetAccounts: accounts,
            dailyClaude: summary.dailyClaude,
            dailyCodex: summary.dailyCodex
        )
    }

    // MARK: - Snapshot helpers

    private struct Window {
        var label: String
        var used: Double
        var limit: Double
        var resetsAt: Date?
        var periodDurationMs: Int?
    }

    private static func window(in snapshot: ProviderSnapshot, labels: [String]) -> Window? {
        let wanted = Set(labels.map { $0.lowercased() })
        for line in snapshot.lines {
            if case .progress(let label, let used, let limit, _, let resetsAt, let period, _) = line {
                if wanted.contains(label.lowercased()) {
                    let percent = limit > 0 && limit != 100 ? (used / limit) * 100 : used
                    return Window(label: label, used: percent, limit: limit, resetsAt: resetsAt, periodDurationMs: period)
                }
            }
        }
        return nil
    }

    private static func last30Tokens(in snapshot: ProviderSnapshot) -> Int64? {
        for line in snapshot.lines {
            if case .values(let label, let values, _, _) = line {
                let lower = label.lowercased()
                guard lower.contains("last 30") || lower.contains("last30") else { continue }
                if let value = values.first(where: { $0.label == "tokens" || $0.kind == .count }) {
                    return Int64(value.number.rounded())
                }
            }
        }
        return nil
    }

    private static func periodSeconds(_ ms: Int?) -> TimeInterval? {
        guard let ms, ms > 0 else { return nil }
        return TimeInterval(ms) / 1000
    }

    private static func maskedLabel(_ snapshot: ProviderSnapshot) -> String {
        let raw = snapshot.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        // Already-masked names stay as-is. Product labels (Antigravity, Cursor) are left
        // alone. Emails are always redacted so the 30-day table and logs stay screenshot-safe,
        // even if the user turned hideEmails off.
        if raw.contains("***") { return raw }
        if AccountPrivacy.containsIdentifier(raw),
           let sanitized = AccountPrivacy.sanitize(raw, among: AccountPrivacy.catalog, hideEmails: true),
           !sanitized.isEmpty {
            return sanitized
        }
        return raw
    }

    /// Drop stale cache entries (old snapshot-key leftovers) and keep the freshest row per id.
    static func freshSnapshots(
        _ snapshots: [String: ProviderSnapshot],
        now: Date,
        maxAge: TimeInterval = 48 * 3600
    ) -> [ProviderSnapshot] {
        snapshots.values
            .filter { now.timeIntervalSince($0.refreshedAt) <= maxAge && $0.refreshedAt <= now.addingTimeInterval(120) }
            .sorted { $0.refreshedAt > $1.refreshedAt }
    }

    private static func named(_ name: String, _ family: TokenSpendSummary.Family, estimated: Bool) -> TokenSpendSummary.Family {
        TokenSpendSummary.Family(
            name: name,
            tokens: family.tokens,
            outputTokens: family.outputTokens,
            cost: family.cost,
            costEstimated: estimated || family.costEstimated,
            unavailable: family.unavailable,
            asOf: family.asOf
        )
    }
}
