import Foundation
import XCTest
@testable import OpenUsage

final class FamilyUsageSummaryTests: XCTestCase {
    func testHeaderUsesAverageWeeklyNotMaxSession() throws {
        // Reproduces the Claude Hub bug: one 100% weekly + a 100% session on another account
        // used to make the header 100%, even though most of the pool still had room.
        let accounts = [
            FamilyUsageSummary.Account(label: "bil***@***", weeklyUsed: 90),
            FamilyUsageSummary.Account(label: "fee***@***", weeklyUsed: 47),
            FamilyUsageSummary.Account(label: "orc***@***", weeklyUsed: 100),
            FamilyUsageSummary.Account(label: "spo***@***", weeklyUsed: 2),
            FamilyUsageSummary.Account(label: "sup***@***", weeklyUsed: 100),
            FamilyUsageSummary.Account(label: "the***@***", weeklyUsed: 100)
        ]
        let summary = try XCTUnwrap(FamilyUsageSummary.make(accounts: accounts))
        XCTAssertEqual(Int(summary.averageUsed.rounded()), 73)
        XCTAssertEqual(Int(summary.capacityLeft.rounded()), 27)
        XCTAssertEqual(summary.atLimitCount, 3)
        XCTAssertEqual(summary.accountCount, 6)
        XCTAssertEqual(summary.mostRoomLabel, "spo***@***")
        XCTAssertEqual(summary.mostRoomUsed, 2)
        XCTAssertEqual(summary.headline(), "73%")
        XCTAssertTrue(summary.subtitle().contains("3 of 6 at weekly limit"))
        XCTAssertTrue(summary.subtitle().contains("27% left"))
        XCTAssertTrue(summary.subtitle().contains("most room: spo***@*** 2%"))
    }

    func testAtLimitIgnoresSessionOnlyExhaustion() throws {
        // A session window at 100% must not count the account as "at weekly limit".
        let summary = try XCTUnwrap(FamilyUsageSummary.make(accounts: [
            .init(label: "a", weeklyUsed: 47),
            .init(label: "b", weeklyUsed: 10)
        ]))
        XCTAssertEqual(summary.atLimitCount, 0)
        XCTAssertFalse(summary.subtitle().contains("at weekly limit"))
    }

    func testCurrentUsedZerosExpiredWindow() {
        var data = WidgetData(
            title: "Session",
            icon: .symbol("clock"),
            kind: .percent,
            used: 100,
            limit: 100,
            widgetID: "claudehub-fee.session",
            resetsAt: Date().addingTimeInterval(-60)
        )
        XCTAssertEqual(data.currentUsed(), 0)
        data.resetsAt = Date().addingTimeInterval(600)
        XCTAssertEqual(data.currentUsed(), 100)
    }
}
