import XCTest
@testable import Vireo

/// The iCloud account pane's save-time hygiene, pinned pure: the
/// surrounding-whitespace-only credential trim (hyphens are part of an
/// app-specific password and are never touched) and the address shapes the
/// pane accepts (the full address doubles as the login username).
final class ICloudAccountFormTests: XCTestCase {

    // MARK: - Credential trim (AccountForm.normalizedCredential)

    func test_icloudPassword_trimsSurroundingWhitespaceOnly() {
        XCTAssertEqual(AccountForm.normalizedCredential(" abcd-efgh-ijkl-mnop \n", type: .icloud),
                       "abcd-efgh-ijkl-mnop")
    }

    func test_icloudPassword_keepsHyphens() {
        // The xxxx-xxxx-xxxx-xxxx hyphens are real password characters —
        // stripping them (the way Gmail's grouping SPACES are stripped) would
        // corrupt the credential.
        XCTAssertEqual(AccountForm.normalizedCredential("abcd-efgh-ijkl-mnop", type: .icloud),
                       "abcd-efgh-ijkl-mnop")
    }

    func test_icloudPassword_interiorWhitespaceLeftForSharedRetry() {
        // saveAccount's strip-and-retry (the Gmail space-grouped precedent)
        // owns interior whitespace — the form trim must not preempt it.
        XCTAssertEqual(AccountForm.normalizedCredential("abcd efgh", type: .icloud), "abcd efgh")
    }

    func test_otherAccountTypes_passThroughUntouched() {
        XCTAssertEqual(AccountForm.normalizedCredential(" pw ", type: .gmail), " pw ")
        XCTAssertEqual(AccountForm.normalizedCredential(" pw ", type: .imap), " pw ")
    }

    // MARK: - Address shape (the pane's one required field)

    func test_addressShapes_icloudAndCustomDomainsAreValid() {
        XCTAssertTrue(EmailAddress.isValidShape("me@icloud.com"))
        XCTAssertTrue(EmailAddress.isValidShape("me@me.com"))
        XCTAssertTrue(EmailAddress.isValidShape("me@mac.com"))
        XCTAssertTrue(EmailAddress.isValidShape("matt@example.org"),
                      "iCloud+ custom domains sign in the same way — full address as username")
        XCTAssertFalse(EmailAddress.isValidShape("me@"))
        XCTAssertFalse(EmailAddress.isValidShape("icloud.com"))
    }

    // MARK: - The segmented control

    func test_accountTypeSegments_areTheSixProviders() {
        // The onboarding wizard embeds the same form, so the segment list IS
        // the wizard's account-type list too. Yahoo/AOL/Proton joined in 0.0.56.
        XCTAssertEqual(AccountForm.AccountType.allCases.map(\.rawValue),
                       ["Gmail", "iCloud", "Yahoo", "AOL", "Proton", "IMAP"])
    }
}
