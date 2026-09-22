import XCTest
@testable import Vireo

/// Pins `notmuch new`'s actual output vocabulary.
///
/// A "quiet pass" skips the entire UI refresh cascade — thread cache, list
/// re-query, sidebar folder rescan, unread recount. Misreading one line of
/// notmuch output therefore shows up as mail that stays unread on screen after
/// it was read elsewhere, with nothing in any log to explain it. That is exactly
/// what happened: the check looked for `"renamed"`, a word notmuch never prints.
///
/// The strings below are notmuch's own, taken from the binary Vireo ships
/// (`Contents/Helpers/notmuch`, notmuch 0.39 / libnotmuch 5.7):
///
///     "No new mail."
///     " Detected %d file %s."      with %s ∈ { "rename", "renames" }
///     "Added %d new %s to the database."
final class NotmuchQuietPassTests: XCTestCase {

    func test_bareNoNewMailIsQuiet() {
        XCTAssertTrue(MbsyncRunner.isQuietPass("No new mail.\n"))
        XCTAssertTrue(MbsyncRunner.isQuietPass(
            "Processed 4 files in almost no time.\nNo new mail.\n"))
    }

    /// THE REGRESSION. Reading mail on another device produces exactly this, and
    /// only this — a flag flip is a maildir rename and nothing else.
    func test_flagFlipIsNotQuiet_singular() {
        let out = "Processed 1 file in almost no time.\nNo new mail. Detected 1 file rename.\n"
        XCTAssertFalse(MbsyncRunner.isQuietPass(out),
                       "a \\Seen flag pulled from the server must refresh the UI")
    }

    func test_flagFlipIsNotQuiet_plural() {
        let out = "Processed 9 files in almost no time.\nNo new mail. Detected 9 file renames.\n"
        XCTAssertFalse(MbsyncRunner.isQuietPass(out))
    }

    /// The old implementation's exact mistake, kept as a test so it cannot come
    /// back: notmuch says "rename"/"renames", never "renamed".
    func test_notmuchNeverSaysRenamed() {
        let out = "No new mail. Detected 1 file rename.\n"
        XCTAssertFalse(out.contains("renamed"),
                       "if notmuch ever starts saying 'renamed', revisit isQuietPass")
        XCTAssertFalse(MbsyncRunner.isQuietPass(out))
    }

    func test_newMailIsNotQuiet() {
        XCTAssertFalse(MbsyncRunner.isQuietPass("Added 3 new messages to the database.\n"))
        XCTAssertFalse(MbsyncRunner.isQuietPass("Added 1 new message to the database.\n"))
    }

    func test_addedAndRenamedTogetherIsNotQuiet() {
        XCTAssertFalse(MbsyncRunner.isQuietPass(
            "Added 2 new messages to the database. Detected 5 file renames.\n"))
    }

    /// Unparseable or empty output must count as CHANGED: a spurious refresh is
    /// cheap, a skipped one is invisible.
    func test_unrecognisedOutputIsNotQuiet() {
        XCTAssertFalse(MbsyncRunner.isQuietPass(""))
        XCTAssertFalse(MbsyncRunner.isQuietPass("Note: Ignoring non-mail file: /x\n"))
    }
}
