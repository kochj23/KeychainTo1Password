//
//  PasswordsCSVTests.swift
//  KeychainTo1PasswordTests
//
//  The Passwords app's CSV, read and written. Every value here is invented.
//
//  Created by Jordan Koch.
//

import XCTest
@testable import KeychainTo1Password

final class PasswordsCSVTests: XCTestCase {

    func testReadsAPasswordsExport() throws {
        let csv = "Title,URL,Username,Password,Notes,OTPAuth\n"
            + "Example,https://example.com/,alice,fake-pass-1,,\n"
            + "Bank,https://bank.test/login,bob,fake-pass-2,\"two\nlines\",otpauth://totp/Bank?secret=FAKE\n"
        let items = try PasswordsCSV.parse(csv)
        XCTAssertEqual(items.map(\.title), ["Example", "Bank"])
        XCTAssertEqual(items[0].username, "alice")
        XCTAssertEqual(items[0].password, "fake-pass-1")
        XCTAssertNil(items[0].notes)
        XCTAssertEqual(items[1].notes, "two\nlines")
        XCTAssertEqual(items[1].otp, "otpauth://totp/Bank?secret=FAKE")
    }

    /// Commas, quotes, line breaks and non-ASCII in a password come back exactly.
    func testAwkwardPasswordsSurviveARoundTrip() throws {
        let awkward = ["a,b", "say \"hi\"", "line1\nline2", "  spaces  ", "=SUM(A1)", "pässwörd 密码 🔑", "trailing\\", "'single'", ""]
        let items = awkward.enumerated().map { Credential(id: "\($0.offset)", title: "T\($0.offset)", url: "https://t\($0.offset).test", username: "u", password: $0.element) }
        let back = try PasswordsCSV.parse(PasswordsCSV.write(items))
        XCTAssertEqual(back.map { $0.password ?? "" }, awkward)
        XCTAssertEqual(back.map(\.title), items.map(\.title))
    }

    func testCRLFAndByteOrderMark() throws {
        let items = try PasswordsCSV.parse("\u{FEFF}Title,URL,Username,Password\r\nA,https://a.test,u,p1\r\nB,https://b.test,v,p2\r\n")
        XCTAssertEqual(items.map(\.password), ["p1", "p2"])
        XCTAssertEqual(items.first?.title, "A")
    }

    /// Columns are found by name: 1Password's own export has them in another order, with extras.
    func testColumnsInAnotherOrder() throws {
        let items = try PasswordsCSV.parse("Title,Url,Username,Password,OTPAuth,Favorite,Archived,Tags,Notes\nSite,https://s.test,me,pw,,false,false,,hello\n")
        XCTAssertEqual(items.first?.url, "https://s.test")
        XCTAssertEqual(items.first?.notes, "hello")
        XCTAssertEqual(items.first?.password, "pw")
    }

    func testAFileThatIsNotAPasswordsExportIsRefused() {
        XCTAssertThrowsError(try PasswordsCSV.parse("Name,Email\nA,a@example.com\n")) { XCTAssertEqual($0 as? PasswordsCSV.CSVError, .noPasswordColumn) }
        XCTAssertThrowsError(try PasswordsCSV.parse("")) { XCTAssertEqual($0 as? PasswordsCSV.CSVError, .empty) }
    }

    func testBlankRowsAreDroppedAndAMissingTitleFallsBackToTheHost() throws {
        let items = try PasswordsCSV.parse("Title,URL,Username,Password\n,,,\n\n,https://host.test/x,u,p\n")
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.title, "host.test")
    }

    func testWritesTheHeaderThePasswordsAppExpects() {
        let out = PasswordsCSV.write([Credential(id: "1", title: "A", url: "https://a.test", username: "u", password: "p")])
        XCTAssertTrue(out.hasPrefix("Title,URL,Username,Password,Notes,OTPAuth\n"))
        XCTAssertEqual(out.components(separatedBy: "\n")[1], "\"A\",\"https://a.test\",\"u\",\"p\",\"\",\"\"")
    }

    /// A credential never prints its password (logs, debugger, failed assertions).
    func testDescriptionHidesThePassword() {
        let c = Credential(id: "1", title: "A", password: "fake-secret-value")
        XCTAssertFalse("\(c)".contains("fake-secret-value"))
        XCTAssertFalse(String(reflecting: c).contains("fake-secret-value"))
    }

    // MARK: The file on disk

    func testHandoffFileIsPrivateAndGoesAway() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("k1p-test-\(UUID().uuidString)", isDirectory: true)
        let handoff = HandoffFile(folder: folder)
        let url = try handoff.write("Title,URL,Username,Password,Notes,OTPAuth\n")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let dir = try FileManager.default.attributesOfItem(atPath: folder.path)
        XCTAssertEqual((dir[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        handoff.removeAll()
        XCTAssertFalse(handoff.exists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
}
