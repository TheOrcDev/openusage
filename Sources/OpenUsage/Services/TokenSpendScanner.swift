import Foundation
import Darwin

/// TheOrcDev fork: 30-day token spend from local session logs, matching ~/bin/orc-costs
/// (tokens.py / claude_cost.py / codex_cost.py), plus Ogre's mirrored logs:
/// - Claude: every `~/.claude*/projects/**/*.jsonl` and the Ogre mirror; lines with `usage`, skipping
///   `<synthetic>`; deduped by `message.id` + `requestId`.
/// - Codex: every `~/.codex*/sessions` + `archived_sessions`, `~/UsageArchive/codex-unz`, and the Ogre
///   mirror; `last_token_usage` events, model from `turn_context`/`session_meta`; deduped by event
///   identity (timestamp + model + token vector) so a hub session that landed on both machines counts once.
/// Mac logs are attributed first; Ogre only adds events not already seen. Paths under `ogre-mirror`,
/// `UsageArchive/ogre`, or the older `projects/ogre*` / `sessions/ogre*` nests count as Ogre.
/// Files are read incrementally (appended bytes only) and kept in memory between passes.
struct TokenSpendSummary: Sendable, Equatable {
    struct Family: Sendable, Equatable, Identifiable {
        var id: String { name }
        var name: String
        var tokens: Int64
        var outputTokens: Int64
        var cost: Double
        var costEstimated: Bool = false
        var unavailable: Bool = false
        var asOf: Date? = nil
    }

    struct DaySpend: Sendable, Equatable {
        var start: Date
        var tokens: Int64
        var cost: Double
    }

    struct MachineShare: Sendable, Equatable, Identifiable {
        var id: String { name }
        var name: String
        var tokens: Int64
        var cost: Double
    }

    var families: [Family]
    var machines: [MachineShare]
    var days: Int
    var computedAt: Date
    var scanSeconds: Double
    var includesOgreMirror: Bool
    /// Log-based 30-day totals, kept when `families` are a reset-window estimate.
    var logTotalTokens: Int64 = 0
    var logTotalCost: Double = 0
    var resetAccounts: [ResetAccountRow] = []
    var dailyClaude: [DaySpend] = []
    var dailyCodex: [DaySpend] = []

    var totalTokens: Int64 { families.reduce(0) { $0 + ($1.unavailable ? 0 : $1.tokens) } }
    var totalCost: Double { families.reduce(0) { $0 + ($1.unavailable ? 0 : $1.cost) } }
    var hasLogTotal: Bool { logTotalTokens > 0 || logTotalCost > 0 }
    var showsMachineSplit: Bool {
        includesOgreMirror || machines.contains { $0.name == "Ogre" && $0.tokens > 0 }
    }

    /// The Last 30 days card always lists these four providers. Missing sources are marked
    /// unavailable (the card shows "n/a") rather than a misleading 0 / $0.
    func cardProviders() -> [Family] {
        var lookup: [String: Family] = [:]
        for family in families {
            lookup[Self.cardKey(family.name)] = family
        }
        return Self.cardSpecs.map { spec in
            if let found = lookup[spec.key] {
                return Family(
                    name: spec.name,
                    tokens: found.tokens,
                    outputTokens: found.outputTokens,
                    cost: found.cost,
                    costEstimated: found.costEstimated,
                    unavailable: found.unavailable,
                    asOf: found.asOf
                )
            }
            return Family(name: spec.name, tokens: 0, outputTokens: 0, cost: 0, unavailable: true)
        }
    }

    func inserting(cursor: CursorSpendScanner.Result, scanSeconds: Double? = nil) -> TokenSpendSummary {
        var next = families.filter { Self.cardKey($0.name) != "cursor" }
        next.append(Family(
            name: "Cursor",
            tokens: cursor.tokens,
            outputTokens: cursor.outputTokens,
            cost: cursor.cost,
            unavailable: cursor.unavailable,
            asOf: cursor.latestEvent
        ))
        return TokenSpendSummary(
            families: next,
            machines: machines,
            days: days,
            computedAt: computedAt,
            scanSeconds: scanSeconds ?? self.scanSeconds,
            includesOgreMirror: includesOgreMirror,
            logTotalTokens: logTotalTokens,
            logTotalCost: logTotalCost,
            resetAccounts: resetAccounts,
            dailyClaude: dailyClaude,
            dailyCodex: dailyCodex
        )
    }

    private static let cardSpecs: [(key: String, name: String)] = [
        ("claude", "Claude Hub"),
        ("codex", "Codex Hub"),
        ("antigravity", "Antigravity"),
        ("cursor", "Cursor"),
    ]

    static func cardKey(_ name: String) -> String {
        let lowered = name.lowercased()
        if lowered.hasPrefix("claude") { return "claude" }
        if lowered.hasPrefix("codex") { return "codex" }
        if lowered.hasPrefix("antigravity") { return "antigravity" }
        if lowered.hasPrefix("cursor") { return "cursor" }
        return lowered
    }
}

final class TokenSpendScanner: @unchecked Sendable {
    private struct ClaudeRec {
        var key: UInt64
        var ts: Int64
        var model: Int32
        var input: Int64
        var output: Int64
        var cacheWrite: Int64
        var cacheRead: Int64
    }

    private struct CodexRec {
        var key: UInt64
        var ts: Int64
        var model: Int32
        var input: Int64      // non-cached input
        var output: Int64
        var cached: Int64
    }

    private struct FileState {
        var offset: UInt64 = 0
        var model: Int32 = -1
        var claude: [ClaudeRec] = []
        var codex: [CodexRec] = []
    }

    private var claudeFiles: [String: FileState] = [:]
    private var codexFiles: [String: FileState] = [:]
    private var models: [String] = []
    private var modelIndex: [String: Int32] = [:]
    private let lock = NSLock()
    let days: Int
    /// Home directory whose `~/.claude*` / `~/.codex*` trees are scanned. Injectable for tests.
    let home: String
    /// `Application Support/OrcUsage`, where `ogre-mirror/` lives. Injectable for tests.
    let supportRoot: String

    init(days: Int = 30, home: String? = nil, supportRoot: String? = nil) {
        self.days = days
        let resolvedHome = home ?? FileManager.default.homeDirectoryForCurrentUser.path
        self.home = resolvedHome
        self.supportRoot = supportRoot ?? "\(resolvedHome)/Library/Application Support/OrcUsage"
    }

    // MARK: - Pricing (per 1M tokens), copied from ~/bin/orc-costs/claude_cost.py

    private static let claudeRates: [String: (Double, Double, Double, Double)] = [
        "opus-5-5": (4, 20, 5, 0.2), "fable-5-1": (10, 50, 12.5, 0.25), "opus-5": (5, 25, 6.25, 0.5),
        "fable-5": (10, 50, 12.5, 1.0), "fable-5-2": (8, 40, 10, 0.2), "opus-4-8": (5, 25, 6.25, 0.5),
        "opus-4-7": (5, 25, 6.25, 0.5), "sonnet-5-5": (2, 10, 2.5, 0.2), "sonnet-5": (2, 10, 2.5, 0.2),
        "haiku-5-5": (0.1, 0.5, 0.125, 0.01), "sonnet-4-6": (3, 15, 3.75, 0.3)
    ]

    private static func claudeRate(_ model: String) -> (Double, Double, Double, Double)? {
        let last = model.split(separator: "/").last.map(String.init) ?? model
        return claudeRates[last.replacingOccurrences(of: "claude-", with: "")]
    }

    /// Codex prices from ~/bin/orc-costs/litellm.json (the dict that contains "gpt-6.1-sol"), like codex_cost.py.
    private static func loadCodexRates() -> [String: (i: Double, cr: Double, o: Double)] {
        let path = ("~/bin/orc-costs/litellm.json" as NSString).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data)
        else { return [:] }
        func find(_ object: Any) -> [String: Any]? {
            if let dict = object as? [String: Any] {
                if dict["gpt-6.1-sol"] != nil { return dict }
                for value in dict.values { if let hit = find(value) { return hit } }
            } else if let array = object as? [Any] {
                for value in array { if let hit = find(value) { return hit } }
            }
            return nil
        }
        guard let table = find(root) else { return [:] }
        var rates: [String: (i: Double, cr: Double, o: Double)] = [:]
        for (model, value) in table {
            guard let entry = value as? [String: Any],
                  let i = ProviderParse.number(entry["i"]),
                  let o = ProviderParse.number(entry["o"])
            else { continue }
            rates[model] = (i, ProviderParse.number(entry["cr"]) ?? i * 0.1, o)
        }
        return rates
    }

    // MARK: - Scan

    func scan(now: Date = Date()) -> TokenSpendSummary {
        lock.lock()
        defer { lock.unlock() }
        let start = Date()
        let fileCutoff = now.addingTimeInterval(-Double(days + 1) * 86400)
        let cutoff = Int64(now.timeIntervalSince1970) - Int64(days) * 86400
        let ogreMirrorPresent = Self.mirrorRootExists(home: home, supportRoot: supportRoot)

        // Claude
        let claudeRoots = Self.uniqueRealRoots(
            Self.homeEntries(home, prefix: ".claude").map { "\($0)/projects" }
            + Self.mirrorLeaves(home: home, supportRoot: supportRoot, suffix: "projects")
        )
        let claudeList = Self.jsonlFiles(in: claudeRoots, modifiedAfter: fileCutoff)
        var nextClaude: [String: FileState] = [:]
        for path in claudeList {
            var state = claudeFiles[path] ?? FileState()
            readIncrementally(path: path, state: &state) { line, state in self.parseClaude(line, into: &state) }
            state.claude.removeAll { $0.ts < cutoff }
            nextClaude[path] = state
        }
        claudeFiles = nextClaude

        // Codex
        var codexRoots: [String] = []
        for entry in Self.homeEntries(home, prefix: ".codex") {
            codexRoots.append("\(entry)/sessions")
            codexRoots.append("\(entry)/archived_sessions")
        }
        codexRoots.append("\(home)/UsageArchive/codex-unz")
        codexRoots.append(contentsOf: Self.mirrorLeaves(home: home, supportRoot: supportRoot, suffix: "sessions"))
        codexRoots.append(contentsOf: Self.mirrorLeaves(home: home, supportRoot: supportRoot, suffix: "archived_sessions"))
        codexRoots = Self.uniqueRealRoots(codexRoots)
        let codexList = Self.jsonlFiles(in: codexRoots, modifiedAfter: fileCutoff)
        var nextCodex: [String: FileState] = [:]
        for path in codexList {
            var state = codexFiles[path] ?? FileState()
            readIncrementally(path: path, state: &state) { line, state in self.parseCodex(line, into: &state) }
            state.codex.removeAll { $0.ts < cutoff }
            nextCodex[path] = state
        }
        codexFiles = nextCodex

        // Attribute Mac first, then Ogre, so a hub event that landed on both machines counts once as Mac.
        let claudeOrdered = Self.macFirst(claudeList)
        let codexOrdered = Self.macFirst(codexList)

        struct Bucket { var tokens: Int64 = 0, output: Int64 = 0, cost: Double = 0 }
        let calendar = Calendar.current
        func dayStart(_ ts: Int64) -> Date {
            calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(ts)))
        }
        func addDay(_ buckets: inout [Date: Bucket], _ ts: Int64, tokens: Int64, cost: Double) {
            let day = dayStart(ts)
            var bucket = buckets[day] ?? Bucket()
            bucket.tokens += tokens
            bucket.cost += cost
            buckets[day] = bucket
        }
        func points(_ buckets: [Date: Bucket]) -> [TokenSpendSummary.DaySpend] {
            buckets.keys.sorted().map { TokenSpendSummary.DaySpend(start: $0, tokens: buckets[$0]!.tokens, cost: buckets[$0]!.cost) }
        }

        // Aggregate Claude (dedupe message.id + requestId within the window).
        var seen = Set<UInt64>()
        var claude = (mac: Bucket(), ogre: Bucket())
        var claudeDays: [Date: Bucket] = [:]
        for path in claudeOrdered {
            guard let state = claudeFiles[path] else { continue }
            let ogre = Self.isOgrePath(path)
            for rec in state.claude where rec.ts >= cutoff && seen.insert(rec.key).inserted {
                let tokens = rec.input + rec.output + rec.cacheWrite + rec.cacheRead
                var cost = 0.0
                if rec.model >= 0, let r = Self.claudeRate(models[Int(rec.model)]) {
                    cost = (Double(rec.input) * r.0 + Double(rec.output) * r.1
                        + Double(rec.cacheWrite) * r.2 + Double(rec.cacheRead) * r.3) / 1e6
                }
                addDay(&claudeDays, rec.ts, tokens: tokens, cost: cost)
                if ogre {
                    claude.ogre.tokens += tokens; claude.ogre.output += rec.output; claude.ogre.cost += cost
                } else {
                    claude.mac.tokens += tokens; claude.mac.output += rec.output; claude.mac.cost += cost
                }
            }
        }

        // Aggregate Codex (dedupe by event identity, not filename — hub sessions can appear twice).
        let codexRates = Self.loadCodexRates()
        var seenEvents = Set<UInt64>()
        var codex = (mac: Bucket(), ogre: Bucket())
        var codexDays: [Date: Bucket] = [:]
        for path in codexOrdered {
            guard let state = codexFiles[path] else { continue }
            let ogre = Self.isOgrePath(path)
            for rec in state.codex where rec.ts >= cutoff && seenEvents.insert(rec.key).inserted {
                let tokens = rec.input + rec.output + rec.cached
                var cost = 0.0
                if rec.model >= 0, let r = codexRates[models[Int(rec.model)]] {
                    cost = (Double(rec.input) * r.i + Double(rec.cached) * r.cr + Double(rec.output) * r.o) / 1e6
                }
                addDay(&codexDays, rec.ts, tokens: tokens, cost: cost)
                if ogre {
                    codex.ogre.tokens += tokens; codex.ogre.output += rec.output; codex.ogre.cost += cost
                } else {
                    codex.mac.tokens += tokens; codex.mac.output += rec.output; codex.mac.cost += cost
                }
            }
        }

        let antigravity = AntigravitySpendScanner.scan(now: now, days: days, home: home, supportRoot: supportRoot)

        let elapsed = Date().timeIntervalSince(start)
        return TokenSpendSummary(
            families: [
                .init(
                    name: "Claude",
                    tokens: claude.mac.tokens + claude.ogre.tokens,
                    outputTokens: claude.mac.output + claude.ogre.output,
                    cost: claude.mac.cost + claude.ogre.cost
                ),
                .init(
                    name: "Codex",
                    tokens: codex.mac.tokens + codex.ogre.tokens,
                    outputTokens: codex.mac.output + codex.ogre.output,
                    cost: codex.mac.cost + codex.ogre.cost
                ),
                .init(
                    name: "Antigravity",
                    tokens: antigravity.tokens,
                    outputTokens: antigravity.outputTokens,
                    cost: antigravity.cost,
                    costEstimated: antigravity.costEstimated,
                    unavailable: antigravity.unavailable,
                    asOf: antigravity.latestEvent
                )
            ],
            machines: [
                .init(
                    name: "Mac",
                    tokens: claude.mac.tokens + codex.mac.tokens,
                    cost: claude.mac.cost + codex.mac.cost
                ),
                .init(
                    name: "Ogre",
                    tokens: claude.ogre.tokens + codex.ogre.tokens,
                    cost: claude.ogre.cost + codex.ogre.cost
                )
            ],
            days: days,
            computedAt: now,
            scanSeconds: elapsed,
            includesOgreMirror: ogreMirrorPresent,
            logTotalTokens: claude.mac.tokens + claude.ogre.tokens + codex.mac.tokens + codex.ogre.tokens + antigravity.tokens,
            logTotalCost: claude.mac.cost + claude.ogre.cost + codex.mac.cost + codex.ogre.cost + antigravity.cost,
            dailyClaude: points(claudeDays),
            dailyCodex: points(codexDays)
        )
    }

    // MARK: - Files

    private static func homeEntries(_ home: String, prefix: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        return names.filter { $0.hasPrefix(prefix) }.sorted().map { "\(home)/\($0)" }
    }

    private static func uniqueRealRoots(_ roots: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for root in roots {
            var isDir: ObjCBool = false
            let real = (root as NSString).resolvingSymlinksInPath
            guard FileManager.default.fileExists(atPath: real, isDirectory: &isDir), isDir.boolValue,
                  seen.insert(real).inserted else { continue }
            result.append(real)
        }
        return result
    }

    /// `~/Library/Application Support/OrcUsage/ogre-mirror` and the `~/UsageArchive/ogre` fallback,
    /// each `<label>/<suffix>` leaf (e.g. `claude/projects`, `codex-hub/archived_sessions`).
    private static func mirrorLeaves(home: String, supportRoot: String, suffix: String) -> [String] {
        let bases = ["\(supportRoot)/ogre-mirror", "\(home)/UsageArchive/ogre"]
        var roots: [String] = []
        for base in bases {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
            for name in names where !name.hasPrefix(".") {
                roots.append("\(base)/\(name)/\(suffix)")
            }
        }
        return roots
    }

    private static func mirrorRootExists(home: String, supportRoot: String) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        for path in ["\(supportRoot)/ogre-mirror", "\(home)/UsageArchive/ogre"] {
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { return true }
        }
        return false
    }

    /// Older syncs nested Ogre trees inside the Mac homes (`projects/ogre`, `sessions/ogre-hub`, …);
    /// the dedicated mirror uses `ogre-mirror` / `UsageArchive/ogre`.
    static func isOgrePath(_ path: String) -> Bool {
        let markers = [
            "/ogre-mirror/", "/UsageArchive/ogre/",
            "/projects/ogre/", "/projects/ogre-",
            "/sessions/ogre/", "/sessions/ogre-"
        ]
        return markers.contains { path.contains($0) }
    }

    /// Mac files first so a shared hub event is attributed to Mac and skipped on Ogre.
    private static func macFirst(_ paths: [String]) -> [String] {
        paths.enumerated().sorted { a, b in
            let ao = isOgrePath(a.element), bo = isOgrePath(b.element)
            if ao != bo { return !ao && bo }
            return a.offset < b.offset
        }.map(\.element)
    }

    private static func jsonlFiles(in roots: [String], modifiedAfter cutoff: Date) -> [String] {
        var files: [String] = []
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        for root in roots {
            guard let enumerator = FileManager.default.enumerator(
                at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys
            ) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true,
                      (values.contentModificationDate ?? .distantPast) >= cutoff
                else { continue }
                files.append(url.path)
            }
        }
        return files
    }

    /// Reads bytes appended since the last pass, handing each complete line to `handle`.
    private func readIncrementally(path: String, state: inout FileState, handle: (UnsafeRawBufferPointer, inout FileState) -> Void) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return }
        let size = UInt64(info.st_size)
        if size < state.offset { state = FileState() }  // truncated / replaced
        guard size > state.offset else { return }
        guard lseek(fd, off_t(state.offset), SEEK_SET) >= 0 else { return }

        let chunkSize = 8 << 20
        var carry = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var consumed = state.offset
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, chunkSize) }
            if n <= 0 { break }
            carry.append(contentsOf: buffer[0..<n])
            var lineStart = 0
            carry.withUnsafeBytes { raw in
                let base = raw.baseAddress!
                var cursor = 0
                while cursor < raw.count {
                    guard let hit = memchr(base + cursor, 0x0A, raw.count - cursor) else { break }
                    let end = base.distance(to: UnsafeRawPointer(hit))
                    handle(UnsafeRawBufferPointer(start: base + lineStart, count: end - lineStart), &state)
                    cursor = end + 1
                    lineStart = cursor
                }
            }
            consumed += UInt64(lineStart)
            carry.removeFirst(lineStart)
        }
        state.offset = consumed  // an unterminated trailing line is re-read next pass
    }

    // MARK: - Parsing

    private static func contains(_ line: UnsafeRawBufferPointer, _ needle: StaticString) -> Bool {
        guard let base = line.baseAddress, line.count >= needle.utf8CodeUnitCount else { return false }
        return memmem(base, line.count, needle.utf8Start, needle.utf8CodeUnitCount) != nil
    }

    private func intern(_ model: String) -> Int32 {
        if let index = modelIndex[model] { return index }
        let index = Int32(models.count)
        models.append(model)
        modelIndex[model] = index
        return index
    }

    private struct ClaudeLine: Decodable {
        struct Usage: Decodable {
            var input_tokens: Int64?
            var output_tokens: Int64?
            var cache_creation_input_tokens: Int64?
            var cache_read_input_tokens: Int64?
        }
        struct Message: Decodable {
            var id: String?
            var model: String?
            var usage: Usage?
        }
        var timestamp: String?
        var requestId: String?
        var message: Message?
    }

    private struct CodexMeta: Decodable {
        struct Payload: Decodable { var model: String? }
        var payload: Payload?
    }

    private struct CodexTokens: Decodable {
        struct Usage: Decodable {
            var input_tokens: Int64?
            var cached_input_tokens: Int64?
            var output_tokens: Int64?
        }
        struct Info: Decodable { var last_token_usage: Usage? }
        struct Payload: Decodable { var info: Info? }
        var timestamp: String?
        var payload: Payload?
    }

    private let decoder = JSONDecoder()

    private func parseClaude(_ line: UnsafeRawBufferPointer, into state: inout FileState) {
        guard Self.contains(line, "\"usage\"") else { return }
        let data = Data(line)
        guard let parsed = try? decoder.decode(ClaudeLine.self, from: data),
              let message = parsed.message, let usage = message.usage,
              let model = message.model, model != "<synthetic>",
              let ts = Self.epoch(parsed.timestamp)
        else { return }
        let key = Self.fnv1a("\(message.id ?? "nil")|\(parsed.requestId ?? "nil")")
        state.claude.append(ClaudeRec(
            key: key, ts: ts, model: intern(model),
            input: usage.input_tokens ?? 0, output: usage.output_tokens ?? 0,
            cacheWrite: usage.cache_creation_input_tokens ?? 0, cacheRead: usage.cache_read_input_tokens ?? 0
        ))
    }

    private func parseCodex(_ line: UnsafeRawBufferPointer, into state: inout FileState) {
        if Self.contains(line, "\"turn_context\"") || Self.contains(line, "\"session_meta\"") {
            if let meta = try? decoder.decode(CodexMeta.self, from: Data(line)), let model = meta.payload?.model {
                state.model = intern(model)
            }
        }
        guard Self.contains(line, "\"last_token_usage\""),
              let parsed = try? decoder.decode(CodexTokens.self, from: Data(line)),
              let usage = parsed.payload?.info?.last_token_usage,
              let ts = Self.epoch(parsed.timestamp)
        else { return }
        let cached = usage.cached_input_tokens ?? 0
        let input = (usage.input_tokens ?? 0) - cached
        let output = usage.output_tokens ?? 0
        let key = Self.fnv1a("\(ts)|\(state.model)|\(input)|\(output)|\(cached)")
        state.codex.append(CodexRec(
            key: key, ts: ts, model: state.model,
            input: input, output: output, cached: cached
        ))
    }

    /// "YYYY-MM-DDTHH:MM:SS…" (UTC) → epoch seconds.
    private static func epoch(_ value: String?) -> Int64? {
        guard let value else { return nil }
        let u = Array(value.utf8.prefix(19))
        guard u.count == 19 else { return nil }
        func num(_ a: Int, _ b: Int) -> Int32? {
            var n: Int32 = 0
            for i in a..<b {
                let c = u[i]
                guard c >= 48, c <= 57 else { return nil }
                n = n * 10 + Int32(c - 48)
            }
            return n
        }
        guard let y = num(0, 4), let mo = num(5, 7), let d = num(8, 10),
              let h = num(11, 13), let mi = num(14, 16), let s = num(17, 19) else { return nil }
        var t = tm()
        t.tm_year = y - 1900; t.tm_mon = mo - 1; t.tm_mday = d
        t.tm_hour = h; t.tm_min = mi; t.tm_sec = s
        return Int64(timegm(&t))
    }

    private static func fnv1a(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }
}

/// Owns the scanner and refreshes the summary off the main thread every few minutes.
@MainActor
@Observable
final class TokenSpendStore {
    private(set) var summary: TokenSpendSummary?
    private(set) var isScanning = false
    private let scanner = TokenSpendScanner(days: 30)
    private var loop: Task<Void, Never>?
    static let interval: Duration = .seconds(300)
    /// Live provider snapshots (window %, official last-30, plan). Set from AppContainer.
    var snapshots: @MainActor () -> [String: ProviderSnapshot] = { [:] }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.scanOnce()
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    func scanOnce() async {
        guard !isScanning else { return }
        isScanning = true
        let scanner = scanner
        async let fileTask = Task.detached(priority: .utility) { scanner.scan() }.value
        async let cursorTask = CursorSpendScanner.scan(days: 30)
        let file = await fileTask
        let cursor = await cursorTask
        let combined = file.inserting(cursor: cursor)
        let snaps = snapshots()
        let result = ResetSpendEstimator.apply(to: combined, snapshots: snaps)
        summary = result
        isScanning = false
        let parts = result.families.map { family -> String in
            if family.unavailable { return "\(family.name)=n/a" }
            let est = family.costEstimated ? " est" : ""
            return "\(family.name)=\(family.tokens) tokens ~$\(Int(family.cost))\(est)"
        }.joined(separator: ", ")
        let machines = result.machines.map { "\($0.name)=\($0.tokens) ~$\(Int($0.cost))" }.joined(separator: ", ")
        AppLog.info(.config, "token spend \(result.days)d reset-est: \(parts) from logs \(result.logTotalTokens) ~$\(Int(result.logTotalCost)) [\(machines)] (scan \(String(format: "%.1f", result.scanSeconds))s)")
        if !result.resetAccounts.isEmpty {
            let rows = result.resetAccounts.map { row in
                "\(row.family)/\(row.label) resets=\(String(format: "%.2f", row.resetsUsed)) avgTok=\(row.avgTokens) tot=\(row.tokens) ~$\(Int(row.cost))"
            }.joined(separator: "; ")
            AppLog.info(.config, "reset spend accounts: \(rows)")
        }
    }
}
