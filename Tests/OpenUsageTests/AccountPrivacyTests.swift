import XCTest
@testable import OpenUsage

final class AccountPrivacyTests: XCTestCase {
    private func provider(_ id: String, _ name: String) -> Provider {
        Provider(id: id, displayName: name, icon: .symbol("person"))
    }

    private var catalog: [Provider] {
        [
            provider("claude", "Claude"),
            provider("claudehub-billing-videorc-com", "Claude · billing@videorc.com"),
            provider("claudehub-feedback-videorc-com", "Claude · feedback@videorc.com"),
            provider("claudehub-orc-videorc-com", "Claude · orc@videorc.com"),
            provider("claudehub-theorcdev-gmail-com", "Claude · theorcdev@gmail.com"),
            provider("codex", "Codex"),
            provider("codexhub-urosmiric88-gmail-com", "Codex · urosmiric88@gmail.com"),
            provider("cursor", "Cursor"),
            provider("devin", "Devin"),
            provider("grokbot", "Grok Bot"),
        ]
    }

    func testDefaultLoginsKeepPathLabels() {
        let claude = catalog[0]
        let codex = catalog[5]
        XCTAssertEqual(AccountPrivacy.rowLabel(for: claude, among: catalog, hideEmails: true), "~/.claude (default)")
        XCTAssertEqual(AccountPrivacy.rowLabel(for: codex, among: catalog, hideEmails: true), "~/.codex (default)")
        XCTAssertEqual(AccountPrivacy.displayName(for: claude, among: catalog, hideEmails: true), "Claude")
        XCTAssertEqual(AccountPrivacy.displayName(for: codex, among: catalog, hideEmails: true), "Codex")
    }

    func testEmailsMaskLocalPrefixAndDomain() {
        XCTAssertEqual(AccountPrivacy.rowLabel(for: catalog[1], among: catalog, hideEmails: true), "bil***@***")
        XCTAssertEqual(AccountPrivacy.rowLabel(for: catalog[2], among: catalog, hideEmails: true), "fee***@***")
        XCTAssertEqual(AccountPrivacy.rowLabel(for: catalog[3], among: catalog, hideEmails: true), "orc***@***")
        XCTAssertEqual(AccountPrivacy.rowLabel(for: catalog[4], among: catalog, hideEmails: true), "the***@***")
        XCTAssertEqual(AccountPrivacy.displayName(for: catalog[1], among: catalog, hideEmails: true), "Claude · bil***@***")
        XCTAssertEqual(AccountPrivacy.displayName(for: catalog[4], among: catalog, hideEmails: true), "Claude · the***@***")
        XCTAssertEqual(
            AccountPrivacy.displayName(for: catalog[6], among: catalog, hideEmails: true),
            "Codex · uro***@***"
        )
        XCTAssertEqual(AccountPrivacy.rowLabel(for: catalog[6], among: catalog, hideEmails: true), "uro***@***")
    }

    func testMasksStayStableRegardlessOfCatalogOrder() {
        let reversed = Array(catalog.reversed())
        XCTAssertEqual(AccountPrivacy.rowLabel(for: catalog[1], among: reversed, hideEmails: true), "bil***@***")
        XCTAssertEqual(AccountPrivacy.rowLabel(for: catalog[4], among: reversed, hideEmails: true), "the***@***")
    }

    func testCollisionExtendsPrefixUntilUnique() {
        let peers = [
            provider("claudehub-billing", "Claude · billing@videorc.com"),
            provider("claudehub-billiam", "Claude · billiam@example.com"),
        ]
        XCTAssertEqual(AccountPrivacy.rowLabel(for: peers[0], among: peers, hideEmails: true), "billin***@***")
        XCTAssertEqual(AccountPrivacy.rowLabel(for: peers[1], among: peers, hideEmails: true), "billia***@***")
        XCTAssertEqual(AccountPrivacy.displayName(for: peers[0], among: peers, hideEmails: true), "Claude · billin***@***")
    }

    func testShortCollisionUsesFullLocalPart() {
        // "ann@a.com" and "ann@b.com" share a local part, so even the full prefix matches.
        let peers = [
            provider("claudehub-ann-a", "Claude · ann@a.com"),
            provider("claudehub-ann-b", "Claude · ann@b.com"),
        ]
        XCTAssertEqual(AccountPrivacy.rowLabel(for: peers[0], among: peers, hideEmails: true), "ann***@***")
        XCTAssertEqual(AccountPrivacy.rowLabel(for: peers[1], among: peers, hideEmails: true), "ann***@***")
    }

    func testUsernameMask() {
        let named = provider("cursor-user", "Cursor · theorcdev")
        XCTAssertEqual(AccountPrivacy.rowLabel(for: named, among: [named], hideEmails: true), "the***")
        XCTAssertEqual(AccountPrivacy.displayName(for: named, among: [named], hideEmails: true), "Cursor · the***")
    }

    func testEmailsVisibleWhenSettingIsOff() {
        XCTAssertEqual(
            AccountPrivacy.rowLabel(for: catalog[1], among: catalog, hideEmails: false),
            "billing@videorc.com"
        )
        XCTAssertEqual(
            AccountPrivacy.displayName(for: catalog[1], among: catalog, hideEmails: false),
            "Claude · billing@videorc.com"
        )
    }

    func testGenericProductNamesStay() {
        for provider in catalog where ["cursor", "devin", "grokbot"].contains(provider.id) {
            XCTAssertEqual(AccountPrivacy.rowLabel(for: provider, among: catalog, hideEmails: true), provider.displayName)
            XCTAssertEqual(AccountPrivacy.displayName(for: provider, among: catalog, hideEmails: true), provider.displayName)
        }
    }

    func testSanitizeMasksEmailsAndUsernamesInPlans() {
        XCTAssertEqual(
            AccountPrivacy.sanitize("Pro 20x", among: catalog, hideEmails: true),
            "Pro 20x"
        )
        XCTAssertEqual(
            AccountPrivacy.sanitize("urosmiric88@gmail.com", among: catalog, hideEmails: true),
            "uro***@***"
        )
        XCTAssertEqual(
            AccountPrivacy.sanitize("theorcdev@", among: catalog, hideEmails: true),
            "the***@***"
        )
        XCTAssertEqual(
            AccountPrivacy.sanitize("Team theorcdev@", among: catalog, hideEmails: true),
            "Team the***@***"
        )
        XCTAssertEqual(
            AccountPrivacy.sanitize("Claude · billing@videorc.com", among: catalog, hideEmails: true),
            "Claude · bil***@***"
        )
        XCTAssertEqual(
            AccountPrivacy.sanitize("alice@example.com", among: catalog, hideEmails: false),
            "alice@example.com"
        )
    }

    func testContainsIdentifier() {
        XCTAssertTrue(AccountPrivacy.containsIdentifier("billing@videorc.com"))
        XCTAssertTrue(AccountPrivacy.containsIdentifier("theorcdev@"))
        XCTAssertFalse(AccountPrivacy.containsIdentifier("Pro 20x"))
        XCTAssertFalse(AccountPrivacy.containsIdentifier("Grok Bot"))
    }
}
