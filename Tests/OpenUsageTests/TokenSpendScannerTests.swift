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
