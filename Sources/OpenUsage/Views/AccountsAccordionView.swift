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
            TokenSpendCard(store: container.tokenSpend, accountSlices: allAccountSlices)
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
                    if !dimmed, family.groups.count > 1 {
                        familyShareDonut(family)
                    }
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
            if let rollup = dimmed ? nil : familySummary(family) {
                Text(rollup.headline())
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Self.color(for: rollup.averageUsed))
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
        FamilyUsageSummary.usedPercent(data)
    }

    private func familySummary(_ family: Family) -> FamilyUsageSummary? {
        let accounts = displayGroups(family.groups).map { group in
            FamilyUsageSummary.Account(
                label: accountLabel(group.provider),
                weeklyUsed: FamilyUsageSummary.weeklyUsed(in: percentRows(group))
            )
        }
        return FamilyUsageSummary.make(accounts: accounts)
    }

    private func summary(for family: Family, dimmed: Bool) -> String {
        let groups = displayGroups(family.groups)
        if dimmed {
            return groups.map { accountLabel($0.provider) }.joined(separator: ", ")
        }
        if let rollup = familySummary(family), family.groups.count > 1 {
            return rollup.subtitle()
        }
        if family.groups.count == 1 {
            let rows = percentRows(family.groups[0])
            if !rows.isEmpty {
                return rows.map { "\($0.title) \(Int(Self.usedPercent($0).rounded()))%" }
                    .joined(separator: " · ")
            }
            if let first = data(for: family.groups[0]).first(where: \.hasData) {
                return "\(first.title): \(first.isBounded ? first.headline : first.unboundedDetail)"
            }
        }
        return "No data yet"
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
        let meters = rows.filter { $0.kind == .percent && $0.isBounded && $0.hasData }
        let extras = rows.filter { !($0.kind == .percent && $0.isBounded) && $0.hasData && !$0.isChart }
        let plan = AccountPrivacy.sanitize(dataStore.plan(for: group.provider.id))
        let tint = AccountPalette.color(for: group.provider.id, in: allAccountIDs)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7)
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
            if dimmed || (meters.isEmpty && extras.isEmpty) {
                Text(AccountPrivacy.sanitize(dataStore.errorMessage(for: group.provider.id)) ?? "No data yet")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !dimmed {
                ForEach(Array(meters.enumerated()), id: \.offset) { _, meter in
                    miniRing(meter, color: tint)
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

    private func miniRing(_ data: WidgetData, color: Color) -> some View {
        let percent = Self.usedPercent(data)
        return HStack(spacing: 6) {
            UsageRing(percent: percent, color: color, size: 16)
            Text(data.title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .leading)
                .lineLimit(1)
            Text("\(Int(percent.rounded()))%")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(Self.color(for: percent))
                .frame(width: 32, alignment: .trailing)
            Text(data.resetLabel ?? "")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    static func color(for percent: Double) -> Color {
        if percent >= 90 { return Color(nsColor: .systemRed) }
        if percent >= 70 { return Color(nsColor: .systemOrange) }
        return Color(nsColor: .systemGreen)
    }

    // MARK: - Donut data

    private var allAccountIDs: [String] {
        families.live.flatMap { $0.groups.map(\.provider.id) }
    }

    private var allAccountSlices: [DonutSlice] {
        families.live.flatMap { family in
            displayGroups(family.groups).compactMap { group -> DonutSlice? in
                let weight = usageWeight(group)
                guard weight > 0 else { return nil }
                let label = accountLabel(group.provider)
                return DonutSlice(
                    id: group.provider.id,
                    label: label,
                    value: weight,
                    color: AccountPalette.color(for: group.provider.id, in: allAccountIDs)
                )
            }
        }
    }

    private func familySlices(_ family: Family) -> [DonutSlice] {
        displayGroups(family.groups).map { group in
            DonutSlice(
                id: group.provider.id,
                label: accountLabel(group.provider),
                value: usageWeight(group),
                color: AccountPalette.color(for: group.provider.id, in: allAccountIDs)
            )
        }
    }

    private func familyShareDonut(_ family: Family) -> some View {
        let slices = familySlices(family)
        let total = slices.reduce(0) { $0 + $1.value }
        return HStack(alignment: .center, spacing: 10) {
            UsageDonut(slices: slices, size: 52)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(slices) { slice in
                    DonutLegendRow(slice: slice, total: max(total, 0.001))
                }
            }
        }
        .padding(.bottom, 4)
        .accessibilityLabel("Account share of \(family.name)")
    }

    /// Weekly used-% if the account has a weekly meter, otherwise the highest bounded meter.
    private func usageWeight(_ group: ProviderGroup) -> Double {
        let rows = percentRows(group)
        if let weekly = rows.first(where: { $0.title.localizedCaseInsensitiveContains("week") }) {
            return Self.usedPercent(weekly)
        }
        return rows.map(Self.usedPercent).max() ?? 0
    }

}

/// Prominent 30-day token total (local logs) with donuts for provider, machine, and account share.
struct TokenSpendCard: View {
    let store: TokenSpendStore
    var accountSlices: [DonutSlice] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                donutBlock(
                    slices: providerSlices(summary),
                    size: 56,
                    trailing: { slice in
                        "\(Self.tokens(Int64(slice.value)))  ≈ \(Formatters.currency(slice.detail.flatMap(Double.init) ?? 0, fractionDigits: 0))"
                    }
                )
                if summary.showsMachineSplit {
                    donutBlock(
                        slices: machineSlices(summary),
                        size: 40,
                        trailing: { slice in
                            "\(Self.tokens(Int64(slice.value)))  ≈ \(Formatters.currency(slice.detail.flatMap(Double.init) ?? 0, fractionDigits: 0))"
                        }
                    )
                }
                if accountSlices.contains(where: { $0.value > 0 }) {
                    Text("Accounts")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    donutBlock(slices: accountSlices, size: 56, trailing: { _ in nil }, columns: 2)
                }
                Text(summary.showsMachineSplit
                     ? "From Mac and Ogre session logs, incl. cache reads · API-price estimate"
                     : "From local session logs, incl. cache reads · API-price estimate")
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

    private func donutBlock(
        slices: [DonutSlice],
        size: CGFloat,
        trailing: (DonutSlice) -> String?,
        columns: Int = 1
    ) -> some View {
        let total = slices.reduce(0) { $0 + $1.value }
        let trails: [String: String] = Dictionary(uniqueKeysWithValues: slices.map { slice in
            (slice.id, trailing(slice) ?? "")
        })
        return HStack(alignment: .center, spacing: 10) {
            UsageDonut(slices: slices, size: size)
            if columns == 2 {
                let rows = stride(from: 0, to: slices.count, by: 2).map { i in
                    Array(slices[i..<min(i + 2, slices.count)])
                }
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .top, spacing: 6) {
                            ForEach(row) { slice in
                                DonutLegendRow(
                                    slice: slice,
                                    total: max(total, 0.001),
                                    trailing: trails[slice.id].flatMap { $0.isEmpty ? nil : $0 }
                                )
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(slices) { slice in
                        DonutLegendRow(
                            slice: slice,
                            total: max(total, 0.001),
                            trailing: trails[slice.id].flatMap { $0.isEmpty ? nil : $0 }
                        )
                    }
                }
            }
        }
    }

    private func providerSlices(_ summary: TokenSpendSummary) -> [DonutSlice] {
        summary.families.filter { $0.tokens > 0 }.map { family in
            DonutSlice(
                id: family.name,
                label: family.name,
                value: Double(family.tokens),
                color: AccountPalette.provider(family.name),
                detail: String(family.cost)
            )
        }
    }

    private func machineSlices(_ summary: TokenSpendSummary) -> [DonutSlice] {
        summary.machines.filter { $0.tokens > 0 }.map { machine in
            DonutSlice(
                id: machine.name,
                label: machine.name,
                value: Double(machine.tokens),
                color: AccountPalette.provider(machine.name),
                detail: String(machine.cost)
            )
        }
    }

    static func tokens(_ value: Int64) -> String {
        let v = Double(value)
        if v >= 1e9 { return String(format: "%.2fB", v / 1e9) }
        if v >= 1e6 { return String(format: "%.1fM", v / 1e6) }
        if v >= 1e3 { return String(format: "%.1fK", v / 1e3) }
        return "\(value)"
    }
}
