import SwiftUI
import XCTest
@testable import OpenUsage

final class AccountPaletteTests: XCTestCase {
    func testColorIsStableAcrossShuffledIDLists() {
        let ids = ["claudehub-a", "claudehub-b", "codexhub-z", "cursor"]
        let a = AccountPalette.color(for: "claudehub-b", in: ids)
        let b = AccountPalette.color(for: "claudehub-b", in: ids.reversed())
        // Color isn't Equatable in a useful way; compare description.
        XCTAssertEqual(String(describing: a), String(describing: b))
    }

    func testDifferentAccountsGetDifferentSwatchesWhenPossible() {
        let ids = (0..<AccountPalette.swatches.count).map { "id-\($0)" }
        let descriptions = ids.map { String(describing: AccountPalette.color(for: $0, in: ids)) }
        XCTAssertEqual(Set(descriptions).count, ids.count)
    }

    func testProviderColorsDistinguishTheFourCardSources() {
        let names = ["Claude Hub", "Codex Hub", "Antigravity", "Cursor"]
        let descriptions = names.map { String(describing: AccountPalette.provider($0)) }
        XCTAssertEqual(Set(descriptions).count, names.count)
        XCTAssertEqual(
            String(describing: AccountPalette.provider("Claude")),
            String(describing: AccountPalette.provider("Claude Hub"))
        )
    }

    func testDonutShareFormatting() {
        XCTAssertEqual(UsageDonut.share(0, of: 100), "0%")
        XCTAssertEqual(UsageDonut.share(50, of: 100), "50%")
        XCTAssertEqual(UsageDonut.share(4.2, of: 100), "4.2%")
        XCTAssertEqual(UsageDonut.share(0.4, of: 100), "<1%")
        XCTAssertEqual(UsageDonut.share(10, of: 0), "0%")
    }
}
