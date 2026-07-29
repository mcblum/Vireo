import XCTest
@testable import Vireo

/// The composer From picker's option list (`FromOptions`): ordering, display
/// rendering, the >1-options visibility rule's input, and selection matching
/// (including the stale-identity fallback).
final class FromOptionsTests: XCTestCase {

    private func account(_ address: String, name: String,
                         identities: [Account.Identity] = []) -> Account {
        Account(displayName: name, address: address, username: address,
                server: "Gmail", maildir: "m", keychainService: "Vireo",
                identities: identities)
    }

    private var personal: Account {
        account("matt@mattblum.com", name: "Personal", identities: [
            .init(address: "ops@mattblum.com", displayName: "Ops Desk"),
            .init(address: "matt+news@mattblum.com"),
        ])
    }
    private var work: Account { account("matt@work.com", name: "Work") }

    func test_singleAccountNoIdentities_isOneOption_pickerStaysHidden() {
        let options = FromOptions.options(for: [work])
        XCTAssertEqual(options.count, 1)   // ComposeView shows the picker only when >1
        XCTAssertEqual(options[0].accountAddress, "matt@work.com")
        XCTAssertNil(options[0].identityAddress)
    }

    func test_ordering_primaryFirst_thenIdentities_accountMajor() {
        let options = FromOptions.options(for: [personal, work])
        XCTAssertEqual(options.map(\.identityAddress),
                       [nil, "ops@mattblum.com", "matt+news@mattblum.com", nil])
        XCTAssertEqual(options.map(\.accountAddress),
                       ["matt@mattblum.com", "matt@mattblum.com", "matt@mattblum.com", "matt@work.com"])
    }

    func test_display_rendering() {
        let options = FromOptions.options(for: personal)
        XCTAssertEqual(options[0].display, "Personal  <matt@mattblum.com>")
        XCTAssertEqual(options[1].display, "Ops Desk  <ops@mattblum.com>")
        // A nameless identity renders as the bare address, not "  <addr>".
        XCTAssertEqual(options[2].display, "matt+news@mattblum.com")
    }

    func test_display_nameEqualToAddress_rendersOnce() {
        // Accounts whose display name IS their address rendered
        // "addr  <addr>" — every picker row doubled (field screenshot
        // 2026-07-29). Case-insensitive: the config may differ in case.
        let doubled = account("matt@mattblum.com", name: "matt@mattblum.com")
        XCTAssertEqual(FromOptions.options(for: doubled)[0].display, "matt@mattblum.com")
        let cased = account("matt@mattblum.com", name: "MATT@MattBlum.com")
        XCTAssertEqual(FromOptions.options(for: cased)[0].display, "matt@mattblum.com")
    }

    func test_selected_exactMatch_isCaseInsensitive() {
        let options = FromOptions.options(for: [personal, work])
        let picked = FromOptions.selected(in: options,
                                          accountAddress: "MATT@mattblum.com",
                                          identityAddress: "OPS@MattBlum.com")
        XCTAssertEqual(picked?.identityAddress, "ops@mattblum.com")

        let primary = FromOptions.selected(in: options,
                                           accountAddress: "matt@work.com",
                                           identityAddress: nil)
        XCTAssertEqual(primary?.accountAddress, "matt@work.com")
        XCTAssertNil(primary?.identityAddress)
    }

    func test_selected_staleIdentity_fallsBackToTheAccountsOwnAddress() {
        // The draft chose an identity that Settings has since deleted.
        let options = FromOptions.options(for: [personal])
        let picked = FromOptions.selected(in: options,
                                          accountAddress: "matt@mattblum.com",
                                          identityAddress: "deleted@mattblum.com")
        XCTAssertEqual(picked?.accountAddress, "matt@mattblum.com")
        XCTAssertNil(picked?.identityAddress)
    }

    func test_selected_unknownAccountOrNil_returnsNil() {
        let options = FromOptions.options(for: [personal])
        XCTAssertNil(FromOptions.selected(in: options,
                                          accountAddress: "gone@example.com", identityAddress: nil))
        XCTAssertNil(FromOptions.selected(in: options,
                                          accountAddress: nil, identityAddress: nil))
    }

    func test_optionIDs_areStableAndDistinct() {
        let options = FromOptions.options(for: [personal, work])
        XCTAssertEqual(Set(options.map(\.id)).count, options.count)
    }
}
