import Foundation
import XCTest
@testable import OpenUsage

final class TokenSpendScannerTests: XCTestCase {
    private var scratch: URL!

    override func setUp() {
        super.setUp()
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("orcusage-spend-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let scratch {
            try? FileManager.default.removeItem(at: scratch)
        }
        super.tearDown()
    }

    func testOgrePathClassification() {
        XCTAssertTrue(TokenSpendScanner.isOgrePath("/Users/x/Library/Application Support/OrcUsage/ogre-mirror/claude/projects/a/b.jsonl"))
        XCTAssertTrue(TokenSpendScanner.isOgrePath("/Users/x/UsageArchive/ogre/codex/sessions/2026/a.jsonl"))
        XCTAssertTrue(TokenSpendScanner.isOgrePath("/Users/x/.claude/projects/ogre/-home-orcdev/a.jsonl"))
        XCTAssertTrue(TokenSpendScanner.isOgrePath("/Users/x/.claude/projects/ogre-claude-hub/a/b.jsonl"))
        XCTAssertTrue(TokenSpendScanner.isOgrePath("/Users/x/.codex/sessions/ogre-hub/2026/a.jsonl"))
        XCTAssertTrue(TokenSpendScanner.isOgrePath("/Users/x/.codex/sessions/ogre-codex/2026/a.jsonl"))
        XCTAssertFalse(TokenSpendScanner.isOgrePath("/Users/x/.claude/projects/-Users-orcdev-projects-videorc/a.jsonl"))
        XCTAssertFalse(TokenSpendScanner.isOgrePath("/Users/x/.codex/sessions/2026/11/27/rollout.jsonl"))
        XCTAssertFalse(TokenSpendScanner.isOgrePath("/Users/x/.claude/projects/mac-claude-hub/a.jsonl"))
    }

    func testClaudeDedupePrefersMacAndAddsOgreOnly() throws {
        let home = scratch.appendingPathComponent("home")
        let support = scratch.appendingPathComponent("support")
        let now = ISO8601DateFormatter.stringUTC(Date())
        // Same message on Mac and Ogre (hub replay) — must count once, as Mac.
        let shared = claudeLine(id: "msg-shared", request: "req-shared", model: "claude-sonnet-5", ts: now, input: 1_000_000, output: 0)
        // Ogre-only event.
        let ogreOnly = claudeLine(id: "msg-ogre", request: "req-ogre", model: "claude-sonnet-5", ts: now, input: 2_000_000, output: 0)
        // Mac-only event.
        let macOnly = claudeLine(id: "msg-mac", request: "req-mac", model: "claude-sonnet-5", ts: now, input: 4_000_000, output: 0)

        try write("\(home.path)/.claude/projects/macjob/mac.jsonl", macOnly + shared)
        try write("\(support.path)/ogre-mirror/claude/projects/ogrejob/ogre.jsonl", ogreOnly + shared)

        let summary = TokenSpendScanner(days: 30, home: home.path, supportRoot: support.path).scan()
        let claude = try XCTUnwrap(summary.families.first { $0.name == "Claude" })
        // 1M (shared, Mac) + 4M (Mac) + 2M (Ogre) = 7M, not 8M
        XCTAssertEqual(claude.tokens, 7_000_000)
        XCTAssertEqual(summary.machines.first { $0.name == "Mac" }?.tokens, 5_000_000)
        XCTAssertEqual(summary.machines.first { $0.name == "Ogre" }?.tokens, 2_000_000)
        XCTAssertTrue(summary.showsMachineSplit)
    }

    func testCodexEventIdentityDedupeAcrossFilenames() throws {
        let home = scratch.appendingPathComponent("home")
        let support = scratch.appendingPathComponent("support")
        let ts = ISO8601DateFormatter.stringUTC(Date())
        // Same event, different filenames (hub session copied under another rollout id).
        let shared = codexEvent(ts: ts, model: "gpt-5.1-codex", input: 3_000_000, cached: 0, output: 0)
        let ogreOnly = codexEvent(ts: ts, model: "gpt-5.1-codex", input: 1_000_000, cached: 0, output: 0)

        try write("\(home.path)/.codex/sessions/2026/11/28/rollout-mac.jsonl", shared)
        try write("\(support.path)/ogre-mirror/codex-hub/sessions/2026/11/28/rollout-ogre-copy.jsonl", shared + ogreOnly)

        let summary = TokenSpendScanner(days: 30, home: home.path, supportRoot: support.path).scan()
        let codex = try XCTUnwrap(summary.families.first { $0.name == "Codex" })
        XCTAssertEqual(codex.tokens, 4_000_000)
        XCTAssertEqual(summary.machines.first { $0.name == "Mac" }?.tokens, 3_000_000)
        XCTAssertEqual(summary.machines.first { $0.name == "Ogre" }?.tokens, 1_000_000)
    }

    func testOldOgreNestIsClassifiedAndDeduped() throws {
        let home = scratch.appendingPathComponent("home")
        let support = scratch.appendingPathComponent("support")
        let now = ISO8601DateFormatter.stringUTC(Date())
        let line = claudeLine(id: "msg-nest", request: "req-nest", model: "claude-sonnet-5", ts: now, input: 5_000_000, output: 0)
        // Same event in the legacy nest and the new mirror — one Ogre count, no double.
        try write("\(home.path)/.claude/projects/ogre/-home-orcdev/job.jsonl", line)
        try write("\(support.path)/ogre-mirror/claude/projects/job/job.jsonl", line)

        let summary = TokenSpendScanner(days: 30, home: home.path, supportRoot: support.path).scan()
        XCTAssertEqual(summary.families.first { $0.name == "Claude" }?.tokens, 5_000_000)
        XCTAssertEqual(summary.machines.first { $0.name == "Ogre" }?.tokens, 5_000_000)
        XCTAssertEqual(summary.machines.first { $0.name == "Mac" }?.tokens, 0)
    }

    func testCardProvidersAlwaysListsFourSourcesAndLeavesGapsAtZero() {
        let summary = TokenSpendSummary(
            families: [
                .init(name: "Claude", tokens: 100, outputTokens: 10, cost: 2.5),
                .init(name: "Codex", tokens: 50, outputTokens: 5, cost: 1.25),
            ],
            machines: [
                .init(name: "Mac", tokens: 140, cost: 3.5),
                .init(name: "Ogre", tokens: 10, cost: 0.25),
            ],
            days: 30,
            computedAt: Date(),
            scanSeconds: 0.1,
            includesOgreMirror: true
        )
        let rows = summary.cardProviders()
        XCTAssertEqual(rows.map(\.name), ["Claude Hub", "Codex Hub", "Antigravity", "Cursor"])
        XCTAssertEqual(rows.map(\.tokens), [100, 50, 0, 0])
        XCTAssertEqual(rows.map(\.cost), [2.5, 1.25, 0, 0])
        XCTAssertEqual(rows.map(\.unavailable), [false, false, true, true])
        // Header totals stay the measured families only (Claude + Codex here).
        XCTAssertEqual(summary.totalTokens, 150)
        XCTAssertEqual(summary.totalCost, 3.75)
    }

    func testCardProvidersMatchClaudeHubFamilyName() {
        let summary = TokenSpendSummary(
            families: [.init(name: "Claude Hub", tokens: 9, outputTokens: 0, cost: 0.4)],
            machines: [],
            days: 30,
            computedAt: Date(),
            scanSeconds: 0,
            includesOgreMirror: false
        )
        XCTAssertEqual(summary.cardProviders().first?.tokens, 9)
        XCTAssertEqual(summary.cardProviders().first?.name, "Claude Hub")
    }

    // MARK: - Fixtures

    private func write(_ path: String, _ body: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.data(using: .utf8)!.write(to: url)
    }

    private func claudeLine(id: String, request: String, model: String, ts: String, input: Int, output: Int) -> String {
        """
        {"timestamp":"\(ts)","requestId":"\(request)","message":{"id":"\(id)","model":"\(model)","usage":{"input_tokens":\(input),"output_tokens":\(output),"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}\n
        """
    }

    private func codexEvent(ts: String, model: String, input: Int, cached: Int, output: Int) -> String {
        """
        {"type":"session_meta","timestamp":"\(ts)","payload":{"model":"\(model)"}}
        {"type":"event_msg","timestamp":"\(ts)","payload":{"info":{"last_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),"output_tokens":\(output)}}}}\n
        """
    }
}

private extension ISO8601DateFormatter {
    static func stringUTC(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}

final class AntigravitySpendScannerTests: XCTestCase {
    func testParseStepMetadataReadsUsageAndTimestamp() {
        // Build a steps.metadata blob: field 1 = {seconds: 1_700_000_000}, field 9 = usage.
        var ts = Protobuf.encodeKey(number: 1, wire: 2)
        var tsInner = Protobuf.encodeKey(number: 1, wire: 0) + Protobuf.encodeVarint(1_700_000_000)
        ts += Protobuf.encodeVarint(UInt64(tsInner.count)) + tsInner

        var usage = Data()
        func add(_ field: Int, _ value: UInt64) {
            usage += Protobuf.encodeKey(number: field, wire: 0) + Protobuf.encodeVarint(value)
        }
        add(2, 23227) // input
        add(3, 657)   // output
        add(5, 30486) // cache read
        add(9, 370)   // thinking (subset of output; not added to total)
        var blob = ts
        blob += Protobuf.encodeKey(number: 9, wire: 2)
        blob += Protobuf.encodeVarint(UInt64(usage.count)) + usage

        let rec = AntigravitySpendScanner.parseStepMetadata(blob)
        XCTAssertEqual(rec?.ts, 1_700_000_000)
        XCTAssertEqual(rec?.input, 23227)
        XCTAssertEqual(rec?.output, 657)
        XCTAssertEqual(rec?.cacheRead, 30486)
        XCTAssertEqual(rec?.thinking, 370)
        XCTAssertEqual((rec?.input ?? 0) + (rec?.output ?? 0) + (rec?.cacheRead ?? 0), 54370)
    }

    func testScanSumsLast30DaysAndSkipsOlderSteps() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-spend-\(UUID().uuidString)", isDirectory: true)
        let conv = dir.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("agy-support-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: conv, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: support)
        }

        let now = Date(timeIntervalSince1970: 1_796_000_000) // late Nov 2026
        let recent = Int64(now.timeIntervalSince1970) - 86_400
        let old = Int64(now.timeIntervalSince1970) - 40 * 86_400
        try writeConversationDB(at: conv.appendingPathComponent("recent.db"), records: [
            (recent, 100, 20, 50),
            (recent, 10, 5, 0),
        ])
        try writeConversationDB(at: conv.appendingPathComponent("old.db"), records: [
            (old, 9_999, 9_999, 9_999),
        ])

        let result = AntigravitySpendScanner.scan(now: now, days: 30, home: dir.path, supportRoot: support.path)
        XCTAssertFalse(result.unavailable)
        XCTAssertEqual(result.tokens, 100 + 20 + 50 + 10 + 5)
        XCTAssertEqual(result.outputTokens, 25)
        XCTAssertEqual(result.stepCount, 2)
        XCTAssertTrue(result.costEstimated)
        XCTAssertGreaterThan(result.cost, 0)
    }

    func testScanUnavailableWhenNoConversations() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-empty-\(UUID().uuidString)")
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("agy-empty-s-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: support)
        }
        let result = AntigravitySpendScanner.scan(now: Date(), days: 30, home: dir.path, supportRoot: support.path)
        XCTAssertTrue(result.unavailable)
        XCTAssertEqual(result.tokens, 0)
    }

    private func writeConversationDB(at url: URL, records: [(Int64, Int64, Int64, Int64)]) throws {
        // sqlite3 CLI is enough for fixtures.
        let path = url.path
        let sqlPath = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".sql")
        var sql = "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);\n"
        for (i, rec) in records.enumerated() {
            let blob = stepMetadata(ts: rec.0, input: rec.1, output: rec.2, cache: rec.3)
            let hex = blob.map { String(format: "%02x", $0) }.joined()
            sql += "INSERT INTO steps (idx, metadata) VALUES (\(i), X'\(hex)');\n"
        }
        try sql.write(to: sqlPath, atomically: true, encoding: .utf8)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = [path]
        let stdin = Pipe()
        proc.standardInput = stdin
        try proc.run()
        stdin.fileHandleForWriting.write(Data(sql.utf8))
        try stdin.fileHandleForWriting.close()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
    }

    private func stepMetadata(ts: Int64, input: Int64, output: Int64, cache: Int64) -> Data {
        var tsInner = Protobuf.encodeKey(number: 1, wire: 0) + Protobuf.encodeVarint(UInt64(ts))
        var blob = Protobuf.encodeKey(number: 1, wire: 2) + Protobuf.encodeVarint(UInt64(tsInner.count)) + tsInner
        var usage = Data()
        usage += Protobuf.encodeKey(number: 2, wire: 0) + Protobuf.encodeVarint(UInt64(input))
        usage += Protobuf.encodeKey(number: 3, wire: 0) + Protobuf.encodeVarint(UInt64(output))
        if cache > 0 {
            usage += Protobuf.encodeKey(number: 5, wire: 0) + Protobuf.encodeVarint(UInt64(cache))
        }
        blob += Protobuf.encodeKey(number: 9, wire: 2) + Protobuf.encodeVarint(UInt64(usage.count)) + usage
        return blob
    }
}

final class CursorSpendScannerTests: XCTestCase {
    func testGrokBotModelsAreExcludedFromCursorSlice() {
        XCTAssertTrue(CursorSpendScanner.isGrokBotModel("grok-bot-default"))
        XCTAssertTrue(CursorSpendScanner.isGrokBotModel("Grok-Bot-automation"))
        XCTAssertFalse(CursorSpendScanner.isGrokBotModel("cursor-grok-4.6-high-fast"))
        XCTAssertFalse(CursorSpendScanner.isGrokBotModel("claude-4.5-sonnet"))
    }

    func testLagThreshold() {
        let now = Date()
        XCTAssertFalse(CursorSpendScanner.isLagging(latestEvent: now.addingTimeInterval(-60), now: now))
        XCTAssertTrue(CursorSpendScanner.isLagging(latestEvent: now.addingTimeInterval(-13 * 60 * 60), now: now))
    }
}
