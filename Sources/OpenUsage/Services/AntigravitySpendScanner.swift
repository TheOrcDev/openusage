import Foundation
import SQLite3

/// 30-day Antigravity token totals from local `agy` conversation databases
/// (`~/.gemini/antigravity-cli/conversations/*.db`, plus an Ogre mirror of that
/// tree when present). Each model step's metadata carries a usage message whose
/// fields match the JSON `usage` object `agy --output-format json` emits:
/// input (field 2), output (field 3), cache-read (field 5), thinking (field 9).
/// Thinking is a subset of output and is not added again. Cache reads are
/// counted the same way as Claude/Codex. Conversations are attributed Mac-first
/// and deduped by conversation id so a mirrored copy isn't counted twice.
enum AntigravitySpendScanner {
    struct Result: Sendable, Equatable {
        var tokens: Int64
        var outputTokens: Int64
        var cost: Double
        var costEstimated: Bool
        var unavailable: Bool
        var latestEvent: Date?
        var stepCount: Int
    }

    static func scan(now: Date, days: Int, home: String, supportRoot: String) -> Result {
        let cutoff = Int64(now.timeIntervalSince1970) - Int64(days) * 86400
        let roots = conversationRoots(home: home, supportRoot: supportRoot)
        let files = macFirst(dbFiles(in: roots))
        if files.isEmpty {
            return Result(tokens: 0, outputTokens: 0, cost: 0, costEstimated: false, unavailable: true, latestEvent: nil, stepCount: 0)
        }

        let rates = loadGemini4Rates(home: home, supportRoot: supportRoot)
        var seen = Set<String>()
        var tokens: Int64 = 0
        var output: Int64 = 0
        var input: Int64 = 0
        var cache: Int64 = 0
        var steps = 0
        var latest: Int64 = 0

        for path in files {
            let id = (path as NSString).lastPathComponent
            if seen.contains(id) { continue }
            seen.insert(id)
            for rec in usageRecords(in: path) where rec.ts >= cutoff {
                input += rec.input
                output += rec.output
                cache += rec.cacheRead
                tokens += rec.input + rec.output + rec.cacheRead
                steps += 1
                if rec.ts > latest { latest = rec.ts }
            }
        }

        var cost = 0.0
        var estimated = false
        if let rates {
            cost = (Double(input) * rates.input
                + Double(cache) * rates.cacheRead
                + Double(output) * rates.output) / 1e6
            // Neon High is not in the published table; we use Gemini 4 Carbon/Argon rates.
            estimated = true
        }

        AppLog.info(.config, "antigravity 30d spend: files=\(files.count) steps=\(steps) tokens=\(tokens)")
        return Result(
            tokens: tokens,
            outputTokens: output,
            cost: cost,
            costEstimated: estimated && tokens > 0,
            unavailable: false,
            latestEvent: latest > 0 ? Date(timeIntervalSince1970: TimeInterval(latest)) : nil,
            stepCount: steps
        )
    }

    // MARK: - Roots

    private static func conversationRoots(home: String, supportRoot: String) -> [String] {
        var roots: [String] = [
            (home as NSString).appendingPathComponent(".gemini/antigravity-cli/conversations")
        ]
        let mirror = (supportRoot as NSString).appendingPathComponent("ogre-mirror/gemini-antigravity-cli/conversations")
        if FileManager.default.fileExists(atPath: mirror) {
            roots.append(mirror)
        }
        return roots
    }

    private static func dbFiles(in roots: [String]) -> [String] {
        var files: [String] = []
        for root in roots {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: root) else { continue }
            for name in names where name.hasSuffix(".db") && !name.hasSuffix("-shm") && !name.hasSuffix("-wal") {
                files.append((root as NSString).appendingPathComponent(name))
            }
        }
        return files
    }

    private static func macFirst(_ paths: [String]) -> [String] {
        paths.sorted { a, b in
            let ao = TokenSpendScanner.isOgrePath(a)
            let bo = TokenSpendScanner.isOgrePath(b)
            if ao != bo { return !ao && bo }
            return a < b
        }
    }

    // MARK: - SQLite + protobuf

    struct UsageRec {
        var ts: Int64
        var input: Int64
        var output: Int64
        var cacheRead: Int64
        var thinking: Int64
    }

    static func usageRecords(in path: String) -> [UsageRec] {
        if let recs = readUsageRecords(opening: path), !recs.isEmpty {
            return recs
        }
        // A live agy writer can briefly lock the file, or a prepare can fail mid-checkpoint;
        // snapshot to a temp copy and retry. Empty files stay empty.
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("agy-spend-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        guard let snapshot = snapshotConversation(at: path, into: temp) else { return [] }
        return readUsageRecords(opening: snapshot) ?? []
    }

    private static func snapshotConversation(at path: String, into dir: URL) -> String? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let src = URL(fileURLWithPath: path)
            let dest = dir.appendingPathComponent(src.lastPathComponent)
            try fm.copyItem(at: src, to: dest)
            for suffix in ["-wal", "-shm"] {
                let side = path + suffix
                if fm.fileExists(atPath: side) {
                    try fm.copyItem(at: URL(fileURLWithPath: side), to: URL(fileURLWithPath: dest.path + suffix))
                }
            }
            return dest.path
        } catch {
            return nil
        }
    }

    private static func readUsageRecords(opening path: String) -> [UsageRec]? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let uri = "file:\(path)?mode=ro"
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)

        var stmt: OpaquePointer?
        let sql = "SELECT metadata FROM steps WHERE metadata IS NOT NULL"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var recs: [UsageRec] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let bytes = sqlite3_column_blob(stmt, 0)
            let length = Int(sqlite3_column_bytes(stmt, 0))
            guard let bytes, length > 0 else { continue }
            let data = Data(bytes: bytes, count: length)
            if let rec = parseStepMetadata(data) {
                recs.append(rec)
            }
        }
        return recs
    }

    /// Public for tests. Parses one `steps.metadata` blob.
    static func parseStepMetadata(_ data: Data) -> UsageRec? {
        let fields = Protobuf.decode(data)
        var ts: Int64 = 0
        if let tsMsg = fields.first(where: { $0.number == 1 })?.data {
            let inner = Protobuf.decode(tsMsg)
            if let seconds = inner.first(where: { $0.number == 1 })?.varint {
                ts = Int64(seconds)
            }
        }
        guard let usageData = fields.first(where: { $0.number == 9 })?.data else { return nil }
        let usage = Protobuf.decode(usageData)
        var rec = UsageRec(ts: ts, input: 0, output: 0, cacheRead: 0, thinking: 0)
        for field in usage {
            switch field.number {
            case 2: rec.input = Int64(field.varint)
            case 3: rec.output = Int64(field.varint)
            case 5: rec.cacheRead = Int64(field.varint)
            case 9: rec.thinking = Int64(field.varint)
            default: break
            }
        }
        // A usage message always has input or output (or both). Skip empty shells.
        if rec.input == 0 && rec.output == 0 && rec.cacheRead == 0 { return nil }
        return rec
    }

    // MARK: - Pricing

    private struct Rates { var input: Double, cacheRead: Double, output: Double }

    /// Gemini 4 Neon High has no published row in litellm yet. Argon and Carbon share the
    /// same official `gemini/` rates ($2 / $0.10 cache / $10 per million); use those and
    /// mark the dollar figure estimated.
    private static func loadGemini4Rates(home: String, supportRoot: String) -> Rates? {
        let candidates = [
            (supportRoot as NSString).appendingPathComponent("pricing/litellm.json"),
            ("~/bin/orc-costs/litellm.json" as NSString).expandingTildeInPath,
            (home as NSString).appendingPathComponent("bin/orc-costs/litellm.json")
        ]
        for path in candidates {
            guard let data = FileManager.default.contents(atPath: path),
                  let root = try? JSONSerialization.jsonObject(with: data)
            else { continue }
            if let rates = findGemini4Rates(root) { return rates }
        }
        // Published Gemini 4 Argon/Carbon (gemini/) fallback if the price file is missing.
        return Rates(input: 2, cacheRead: 0.1, output: 10)
    }

    private static func findGemini4Rates(_ object: Any) -> Rates? {
        if let dict = object as? [String: Any] {
            let preferred = ["gemini/gemini-4-carbon", "gemini/gemini-4-argon", "gemini-4-carbon", "gemini-4-argon"]
            let models = (dict["models"] as? [String: Any]) ?? dict
            for key in preferred {
                if let entry = models[key] as? [String: Any], let rates = rates(from: entry) {
                    return rates
                }
            }
            for value in dict.values {
                if let hit = findGemini4Rates(value) { return hit }
            }
        } else if let array = object as? [Any] {
            for value in array {
                if let hit = findGemini4Rates(value) { return hit }
            }
        }
        return nil
    }

    private static func rates(from entry: [String: Any]) -> Rates? {
        let input = ProviderParse.number(entry["i"]) ?? ProviderParse.number(entry["input_cost_per_token"]).map { $0 * 1e6 }
        let output = ProviderParse.number(entry["o"]) ?? ProviderParse.number(entry["output_cost_per_token"]).map { $0 * 1e6 }
        guard let input, let output else { return nil }
        let cache = ProviderParse.number(entry["cr"])
            ?? ProviderParse.number(entry["cache_read_input_token_cost"]).map { $0 * 1e6 }
            ?? input * 0.05
        return Rates(input: input, cacheRead: cache, output: output)
    }
}

/// Minimal protobuf decoder for the varint/length-delimited fields we need.
enum Protobuf {
    struct Field {
        var number: Int
        var varint: UInt64 = 0
        var data: Data?
    }

    static func decode(_ data: Data) -> [Field] {
        var fields: [Field] = []
        var i = 0
        let bytes = [UInt8](data)
        while i < bytes.count {
            guard let (key, next) = readVarint(bytes, i) else { break }
            i = next
            let number = Int(key >> 3)
            let wire = Int(key & 7)
            switch wire {
            case 0:
                guard let (value, after) = readVarint(bytes, i) else { return fields }
                fields.append(Field(number: number, varint: value))
                i = after
            case 1:
                if i + 8 > bytes.count { return fields }
                i += 8
            case 5:
                if i + 4 > bytes.count { return fields }
                i += 4
            case 2:
                guard let (length, after) = readVarint(bytes, i) else { return fields }
                i = after
                let end = i + Int(length)
                if end > bytes.count { return fields }
                fields.append(Field(number: number, data: Data(bytes[i..<end])))
                i = end
            default:
                return fields
            }
        }
        return fields
    }

    static func encodeVarint(_ value: UInt64) -> Data {
        var n = value
        var out = Data()
        while n > 0x7F {
            out.append(UInt8((n & 0x7F) | 0x80))
            n >>= 7
        }
        out.append(UInt8(n))
        return out
    }

    static func encodeKey(number: Int, wire: Int) -> Data {
        encodeVarint(UInt64(number << 3 | wire))
    }

    private static func readVarint(_ bytes: [UInt8], _ start: Int) -> (UInt64, Int)? {
        var n: UInt64 = 0
        var shift = 0
        var i = start
        while i < bytes.count {
            let b = bytes[i]
            i += 1
            n |= UInt64(b & 0x7F) << shift
            if b < 0x80 { return (n, i) }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }
}
