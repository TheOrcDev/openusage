import SwiftUI

/// TheOrcDev fork: the dashboard as a 30-day token summary plus one collapsible section per provider
/// family (Claude Hub, Codex Hub, Cursor, Grok Bot, …). Collapsed headers summarize every account;
/// expanded sections list each account as a compact row. Expanded state persists in UserDefaults.
/// Accounts whose last refresh failed (expired default logins etc.) sit in a dimmed "Signed out" group.
struct AccountsAccordionView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @AppStorage("fork.accordion.expanded") private var expandedRaw = ""
    @AppStorage(AccountPrivacy.key) private var hideAccountEmails = true

    struct Family: Identifiable {
        let id: String
        let name: String
        let icon: IconSource
        var groups: [ProviderGroup]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TokenSpendCard(store: container.tokenSpend)
            ForEach(families.live) { family in
                section(family, dimmed: false)
            }
            if !families.signedOut.groups.isEmpty {
                section(families.signedOut, dimmed: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Grouping

    private static func familyInfo(for provider: Provider) -> (id: String, name: String, icon: IconSource) {
        let id = provider.id
        if id == "claude" || id.hasPrefix("claudehub-") { return ("claude", "Claude Hub", .providerMark("claude")) }
        if id == "codex" || id.hasPrefix("codexhub-") { return ("codex", "Codex Hub", .providerMark("codex")) }
        if id == "grokbot" { return ("grokbot", "Grok Bot", .providerMark("grok")) }
        if id == "grok" { return ("grok", "Grok (xAI)", .providerMark("grok")) }
        return (id, provider.displayName, provider.icon)
    }

    private var families: (live: [Family], signedOut: Family) {
        var live: [Family] = []
        var signedOut = Family(id: "signedout", name: "Signed out / unavailable", icon: .symbol("person.crop.circle.badge.xmark"), groups: [])
        for group in layout.displayGroups {
            if isSignedOut(group.provider.id) {
                signedOut.groups.append(group)
                continue
            }
            let info = Self.familyInfo(for: group.provider)
            if let index = live.firstIndex(where: { $0.id == info.id }) {
                live[index].groups.append(group)
            } else {
                live.append(Family(id: info.id, name: info.name, icon: info.icon, groups: [group]))
            }
        }
        return (live, signedOut)
    }

    private func isSignedOut(_ providerID: String) -> Bool {
        // Any account whose latest refresh failed (expired default login, revoked token, hub login gone)
        // moves here, even if an older cached reading is still around, so live rows never mix with stale.
        dataStore.errorMessage(for: providerID) != nil
    }

    private func data(for group: ProviderGroup) -> [WidgetData] {
        group.widgets.compactMap { layout.descriptor(for: $0) }.map { dataStore.data(for: $0) }
    }

    // MARK: - Expanded state

    private var expandedIDs: Set<String> {
        Set(expandedRaw.split(separator: ",").map(String.init))
    }

    private func toggle(_ id: String) {
        var ids = expandedIDs
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
        expandedRaw = ids.sorted().joined(separator: ",")
    }

    // MARK: - Section

    private func section(_ family: Family, dimmed: Bool) -> some View {
        let isOpen = expandedIDs.contains(family.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(Motion.spring) { toggle(family.id) }
            } label: {
                header(family, isOpen: isOpen, dimmed: dimmed)
            }
            .buttonStyle(.plain)

            if isOpen {
                Divider().padding(.horizontal, 10)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(displayGroups(family.groups)) { group in
                        accountRow(group, in: family, dimmed: dimmed)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .background(Theme.cardFill, in: Theme.cardShape)
        .opacity(dimmed ? 0.6 : 1)
    }

    private func header(_ family: Family, isOpen: Bool, dimmed: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isOpen ? 90 : 0))
                .frame(width: 10)
            ProviderIcon(source: family.icon, inset: 0.06)
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(family.name).font(.system(size: 13, weight: .semibold))
                    Text(family.groups.count == 1 ? "1 account" : "\(family.groups.count) accounts")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
                Text(summary(for: family, dimmed: dimmed))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if let peak = dimmed ? nil : peakPercent(family) {
                Text("\(Int(peak.rounded()))%")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Self.color(for: peak))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private func percentRows(_ group: ProviderGroup) -> [WidgetData] {
        data(for: group).filter { $0.kind == .percent && $0.hasData && $0.isBounded }
    }

    private static func usedPercent(_ data: WidgetData) -> Double {
        let limit = data.limit ?? 100
        guard limit > 0 else { return 0 }
        return min(max(data.used / limit * 100, 0), 100)
    }

    private func peakPercent(_ family: Family) -> Double? {
        family.groups.flatMap(percentRows).map(Self.usedPercent).max()
    }

    private func summary(for family: Family, dimmed: Bool) -> String {
        let groups = displayGroups(family.groups)
        if dimmed {
            return groups.map { accountLabel($0.provider) }.joined(separator: ", ")
        }
        let perAccount = groups.map { group -> (String, Double?) in
            (accountLabel(group.provider), percentRows(group).map(Self.usedPercent).max())
        }
        let atLimit = perAccount.filter { ($0.1 ?? 0) >= 99.5 }.count
        let withData = perAccount.compactMap { pair in pair.1.map { (pair.0, $0) } }
        guard !withData.isEmpty else {
            if family.groups.count == 1, let first = data(for: family.groups[0]).first(where: \.hasData) {
                return "\(first.title): \(first.isBounded ? first.headline : first.unboundedDetail)"
            }
            return "No data yet"
        }
        if family.groups.count == 1 {
            return percentRows(family.groups[0])
                .map { "\($0.title) \(Int(Self.usedPercent($0).rounded()))%" }
                .joined(separator: " · ")
        }
        let best = withData.min { $0.1 < $1.1 }!
        var parts: [String] = []
        if atLimit > 0 { parts.append("\(atLimit) of \(family.groups.count) at limit") }
        if atLimit < family.groups.count {
            parts.append("most room: \(best.0) \(Int(best.1.rounded()))%")
        }
        return parts.joined(separator: " · ")
    }

    /// When emails are hidden, show accounts in stable id order so Account 1, 2, 3 line up.
    private func displayGroups(_ groups: [ProviderGroup]) -> [ProviderGroup] {
        hideAccountEmails ? groups.sorted { $0.provider.id < $1.provider.id } : groups
    }

    private func accountLabel(_ provider: Provider) -> String {
        AccountPrivacy.rowLabel(for: provider)
    }

    // MARK: - Account row

    private func accountRow(_ group: ProviderGroup, in family: Family, dimmed: Bool) -> some View {
        let rows = data(for: group)
        let bars = rows.filter { $0.kind == .percent && $0.isBounded && $0.hasData }
        let extras = rows.filter { !($0.kind == .percent && $0.isBounded) && $0.hasData && !$0.isChart }
        let plan = AccountPrivacy.sanitize(dataStore.plan(for: group.provider.id))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(accountLabel(group.provider))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let plan, !plan.isEmpty {
                    Text(plan).font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if dataStore.refreshingProviderIDs.contains(group.provider.id) {
                    ProgressView().controlSize(.mini)
                }
            }
            if dimmed || (bars.isEmpty && extras.isEmpty) {
                Text(AccountPrivacy.sanitize(dataStore.errorMessage(for: group.provider.id)) ?? "No data yet")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !dimmed {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, bar in
                    miniBar(bar)
                }
                if !extras.isEmpty {
                    Text(extras.map { "\($0.title): \($0.isBounded ? $0.headline : $0.unboundedDetail)" }.joined(separator: "  ·  "))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .contextMenu {
            Button("Refresh") {
                Task { await dataStore.refresh(providerID: group.provider.id, force: true) }
            }
            Button("Hide \(AccountPrivacy.displayName(for: group.provider))") {
                container.enablement.setEnabled(false, for: group.provider.id)
            }
        }
    }

    private func miniBar(_ data: WidgetData) -> some View {
        let percent = Self.usedPercent(data)
        return HStack(spacing: 6) {
            Text(data.title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .leading)
                .lineLimit(1)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(Self.color(for: percent))
                        .frame(width: max(2, proxy.size.width * percent / 100))
                }
            }
            .frame(height: 5)
            Text("\(Int(percent.rounded()))%")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .frame(width: 32, alignment: .trailing)
            Text(data.resetLabel ?? "")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .frame(width: 70, alignment: .trailing)
                .lineLimit(1)
        }
    }

    static func color(for percent: Double) -> Color {
        if percent >= 90 { return Color(nsColor: .systemRed) }
        if percent >= 70 { return Color(nsColor: .systemOrange) }
        return Color(nsColor: .systemGreen)
    }
}

/// Prominent 30-day token total (local logs) with a per-family breakdown and API-equivalent cost.
struct TokenSpendCard: View {
    let store: TokenSpendStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Last 30 days").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                if store.isScanning {
                    ProgressView().controlSize(.mini)
                }
            }
            if let summary = store.summary {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Self.tokens(summary.totalTokens))
                        .font(.system(size: 26, weight: .bold).monospacedDigit())
                    Text("tokens").font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Text("≈ \(Formatters.currency(summary.totalCost, fractionDigits: 0))")
                        .font(.system(size: 14, weight: .semibold).monospacedDigit())
                }
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(summary.families) { family in
                        HStack(spacing: 6) {
                            ProviderIcon(source: .providerMark(family.name.lowercased()), inset: 0.06)
                                .frame(width: 12, height: 12)
                            Text(family.name)
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 44, alignment: .leading)
                            GeometryReader { proxy in
                                Capsule().fill(Color.accentColor.opacity(0.7))
                                    .frame(width: max(2, proxy.size.width * Double(family.tokens) / Double(max(summary.totalTokens, 1))))
                            }
                            .frame(height: 4)
                            Text(Self.tokens(family.tokens))
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .frame(width: 54, alignment: .trailing)
                            Text("≈ \(Formatters.currency(family.cost, fractionDigits: 0))")
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 58, alignment: .trailing)
                        }
                    }
                }
                Text("From local session logs, incl. cache reads · API-price estimate")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            } else {
                Text(store.isScanning ? "Counting tokens from local logs…" : "No token data yet")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardFill, in: Theme.cardShape)
    }

    static func tokens(_ value: Int64) -> String {
        let v = Double(value)
        if v >= 1e9 { return String(format: "%.2fB", v / 1e9) }
        if v >= 1e6 { return String(format: "%.1fM", v / 1e6) }
        if v >= 1e3 { return String(format: "%.1fK", v / 1e3) }
        return "\(value)"
    }
}
