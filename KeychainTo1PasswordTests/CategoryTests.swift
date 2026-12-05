//
//  CategoryTests.swift
//  KeychainTo1PasswordTests
//
//  Security, integration (a real child process), performance, retry and frame tests.
//  Unit tests are in PasswordsCSVTests and MigrationManagerTests; functional tests in MigrationFlowTests.
//  Every value is invented, and no test runs the real `op`.
//
//  Created by Jordan Koch.
//

import XCTest
import SwiftUI
@testable import KeychainTo1Password

@MainActor
private func makeManager(_ op: FakeOP, folder: URL) async -> MigrationManager {
    let m = MigrationManager(cli: op, handoff: HandoffFile(folder: folder.appendingPathComponent("handoff", isDirectory: true)))
    await m.initialize()
    return m
}

private func scratchFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("k1p-cat-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func discard(_ folder: URL) {
    try? FileManager.default.removeItem(at: folder)
}

// MARK: - Security

@MainActor
final class SecurityTests: XCTestCase {

    /// A test run never reaches the real 1Password: the host app knows it is one and stays away from `op`.
    func testTheTestHostNeverStartsOP() {
        XCTAssertTrue(AppEnvironment.isTestHost)
    }

    /// A title built to look like a flag or a shell command travels in the item body; the arguments are a fixed list.
    func testAHostileTitleCannotBecomeAnArgument() async throws {
        let op = FakeOP()
        let folder = scratchFolder(); defer { discard(folder) }
        let m = await makeManager(op, folder: folder)
        m.direction = .toOnePassword
        let csv = folder.appendingPathComponent("p.csv")
        try Data("Title,URL,Username,Password\n--vault=other,https://x.test,u,pw\n\"$(id); `whoami`\",https://y.test,v,pw2\n".utf8).write(to: csv)
        m.loadCSV(csv)
        await m.migrate()
        XCTAssertEqual(op.creates.count, 2)
        for call in op.creates { XCTAssertEqual(call.arguments, ["item", "create", "--vault=v1", "--format=json", "-"]) }
    }

    /// A file far too large to be a passwords export is refused before it is read into memory.
    func testAnOversizedFileIsRefusedUnread() async throws {
        let folder = scratchFolder(); defer { discard(folder) }
        let big = folder.appendingPathComponent("big.csv")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let h = try FileHandle(forWritingTo: big)
        try h.truncate(atOffset: UInt64(PasswordsCSV.maxBytes) + 1)   // sparse: no disk used
        try h.close()
        let m = await makeManager(FakeOP(), folder: folder)
        m.loadCSV(big)
        XCTAssertNotNil(m.state.phase.failureMessage)
        XCTAssertTrue(m.items.isEmpty)
    }

    /// The exported file holds only what was selected, and nothing readable by other users.
    func testTheImportFileHoldsOnlyWhatWasChosen() async throws {
        let folder = scratchFolder(); defer { discard(folder) }
        let m = await makeManager(FakeOP(), folder: folder)
        await m.loadItems()
        m.selectNone(); m.toggle("id2")
        await m.migrate()
        let url = try XCTUnwrap(m.handoffURL)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("fake-pass-2"))
        XCTAssertFalse(text.contains("fake-pass-1"), "an unselected login's password is never written")
        let mode = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(mode & 0o077, 0, "no access for group or others")
    }

    func testFailureMessagesNeverQuoteASecret() async throws {
        let op = FakeOP(); op.failCreateFor = "Shop"
        let folder = scratchFolder(); defer { discard(folder) }
        let m = await makeManager(op, folder: folder)
        m.direction = .toOnePassword
        let csv = folder.appendingPathComponent("p.csv")
        try Data("Title,URL,Username,Password,Notes,OTPAuth\nShop,https://shop.test,dave,fake-secret-xyz,private note,otpauth://totp/S?secret=FAKEOTP\n".utf8).write(to: csv)
        m.loadCSV(csv)
        await m.migrate()
        let said = m.state.errors.map(\.message).joined() + (m.state.phase.failureMessage ?? "")
        for secret in ["fake-secret-xyz", "FAKEOTP", "private note"] { XCTAssertFalse(said.contains(secret)) }
    }
}

// MARK: - Integration (a real child process, never `op`)

final class RunnerIntegrationTests: XCTestCase {

    /// What goes to the child on stdin arrives intact, and its output comes back.
    func testStdinReachesTheChild() async throws {
        let runner = try OPCLIRunner(path: "/bin/cat")
        let body = "{\"title\":\"A, \\\"quoted\\\" ü\"}"
        let out = await runner.run([], stdin: Data(body.utf8))
        XCTAssertEqual(out.status, 0)
        XCTAssertEqual(out.stdout, body)
    }

    /// Regression: output past the 64 KB pipe buffer deadlocked the runner (it read only after the child exited).
    func testOutputLargerThanThePipeBufferDoesNotHang() async throws {
        let runner = try OPCLIRunner(path: "/bin/cat")
        let big = Data(repeating: UInt8(ascii: "x"), count: 2_000_000)
        let out = await runner.run([], stdin: big)
        XCTAssertEqual(out.stdout.utf8.count, big.count)
    }

    func testExitStatusAndStderrAreReported() async throws {
        let runner = try OPCLIRunner(path: "/bin/ls")
        let out = await runner.run(["/no/such/path-k1p"], stdin: nil)
        XCTAssertNotEqual(out.status, 0)
        XCTAssertFalse(out.stderr.isEmpty)
        do { _ = try await runner.runJSON(["/no/such/path-k1p"], as: [String].self); XCTFail("a failed command must throw") } catch {}
    }

    func testAMissingCLIIsReportedNotCrashedOn() {
        XCTAssertThrowsError(try OPCLIRunner(path: "/no/such/op"))
    }
}

// MARK: - Performance

@MainActor
final class PerformanceTests: XCTestCase {

    private func rows(_ n: Int) -> [Credential] {
        (0..<n).map { Credential(id: "\($0)", title: "Site \($0)", url: "https://site\($0).test/login", username: "user\($0)",
                                 password: "fake-\($0)-\"q\",x", notes: $0 % 10 == 0 ? "line one\nline two" : nil) }
    }

    /// A large export (5,000 logins) writes and reads back quickly.
    func testFiveThousandLoginsRoundTripQuickly() throws {
        let items = rows(5_000)
        var start = Date()
        let csv = PasswordsCSV.write(items)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "write")
        start = Date()
        let back = try PasswordsCSV.parse(csv)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "parse")
        XCTAssertEqual(back.count, 5_000)
        XCTAssertEqual(back.last?.password, items.last?.password)
    }

    /// The duplicate check is one vault listing however many logins are imported, not one per login.
    func testDuplicateCheckListsTheVaultOnce() async throws {
        let op = FakeOP()
        let folder = scratchFolder(); defer { discard(folder) }
        let m = await makeManager(op, folder: folder)
        m.direction = .toOnePassword
        let csv = folder.appendingPathComponent("p.csv")
        try Data(PasswordsCSV.write(rows(200)).utf8).write(to: csv)
        m.loadCSV(csv)
        let start = Date()
        await m.migrate()
        XCTAssertLessThan(Date().timeIntervalSince(start), 5.0)
        XCTAssertEqual(m.state.successCount, 200)
        XCTAssertEqual(op.calls.filter { $0.arguments.prefix(2) == ["item", "list"] }.count, 1)
    }

    func testParseMeasure() {
        let csv = PasswordsCSV.write(rows(2_000))
        measure { _ = try? PasswordsCSV.parse(csv) }
    }
}

// MARK: - Retry

/// A vault that can be made to refuse a listing.
final class LockableOP: OPRunning, @unchecked Sendable {
    let inner = FakeOP()
    var listFails = false

    func run(_ arguments: [String], stdin: Data?) async -> (stdout: String, stderr: String, status: Int32) {
        if listFails, arguments.prefix(2) == ["item", "list"] { return ("", "vault is locked", 1) }
        return await inner.run(arguments, stdin: stdin)
    }
}

@MainActor
final class RetryTests: XCTestCase {

    /// After a partial failure, running the same export again creates only what failed: nothing is duplicated.
    func testRunningAgainAfterAFailureCreatesOnlyWhatFailed() async throws {
        let op = FakeOP(); op.failCreateFor = "Shop"
        let folder = scratchFolder(); defer { discard(folder) }
        let m = await makeManager(op, folder: folder)
        m.direction = .toOnePassword
        let csv = folder.appendingPathComponent("p.csv")
        try Data("Title,URL,Username,Password\nShop,https://shop.test,dave,p1\nCafe,https://cafe.test,fay,p2\n".utf8).write(to: csv)
        m.loadCSV(csv)
        await m.migrate()
        XCTAssertEqual([m.state.successCount, m.state.failureCount], [1, 1])

        op.failCreateFor = nil
        m.loadCSV(csv)
        await m.migrate()
        XCTAssertEqual([m.state.successCount, m.state.skippedCount, m.state.failureCount], [1, 1, 0])
        XCTAssertEqual(op.vault.filter { $0.title == "Cafe" }.count, 1, "Cafe was not created twice")
        XCTAssertEqual(op.vault.filter { $0.title == "Shop" }.count, 1)
    }

    /// A vault that cannot be listed stops the import before anything is created (no blind duplicates);
    /// the same import goes through once the vault answers.
    func testAFailedDuplicateCheckCreatesNothing() async throws {
        let op = LockableOP()
        let folder = scratchFolder(); defer { discard(folder) }
        let m = MigrationManager(cli: op, handoff: HandoffFile(folder: folder.appendingPathComponent("h", isDirectory: true)))
        await m.initialize()
        m.direction = .toOnePassword
        let csv = folder.appendingPathComponent("p.csv")
        try Data("Title,URL,Username,Password\nShop,https://shop.test,dave,p1\n".utf8).write(to: csv)
        m.loadCSV(csv)
        op.listFails = true
        await m.migrate()
        XCTAssertNotNil(m.state.phase.failureMessage)
        XCTAssertTrue(op.inner.creates.isEmpty)

        op.listFails = false
        await m.migrate()
        XCTAssertEqual(op.inner.creates.count, 1)
    }

    /// Writing the import file twice leaves one file, the newer one.
    func testWritingTheImportFileAgainReplacesIt() throws {
        let folder = scratchFolder(); defer { discard(folder) }
        let h = HandoffFile(folder: folder.appendingPathComponent("h", isDirectory: true))
        _ = try h.write("first")
        let url = try h.write("second")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "second")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.folder.path).count, 1)
    }
}

// MARK: - Frame (the real views, drawn offscreen)

@MainActor
final class FrameTests: XCTestCase {

    private func render<V: View>(_ view: V, width: CGFloat = 650, height: CGFloat = 650) -> NSBitmapImageRep? {
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    func testTheWindowDrawsInBothDirections() async throws {
        let folder = scratchFolder(); defer { discard(folder) }
        let m = await makeManager(FakeOP(), folder: folder)
        await m.loadItems()
        for direction in MigrationDirection.allCases {
            m.direction = direction
            let rep = try XCTUnwrap(render(ContentView(manager: m)))
            XCTAssertTrue(rep.pixelsWide > 0 && rep.pixelsHigh > 0, direction.rawValue)
        }
    }

    /// Each card has a real size with content in it, and the cleanup card is gone when there is no file.
    func testEveryCardHasASize() async throws {
        let folder = scratchFolder(); defer { discard(folder) }
        let m = await makeManager(FakeOP(), folder: folder)
        await m.loadItems()
        await m.migrate()   // an import file now exists, so the cleanup card shows
        XCTAssertNotNil(m.handoffURL)
        let cards: [(String, AnyView)] = [
            ("direction", AnyView(DirectionPickerCard(manager: m))), ("vault", AnyView(VaultSelectionCard(manager: m))),
            ("source", AnyView(SourceFileCard(manager: m))), ("list", AnyView(ItemListCard(manager: m))),
            ("cleanup", AnyView(CleanupCard(manager: m))), ("summary", AnyView(SummaryCard(state: m.state, showErrors: .constant(false)))),
        ]
        for (name, card) in cards {
            let size = NSHostingView(rootView: card.frame(width: 610)).fittingSize
            XCTAssertGreaterThan(size.height, 30, name)
        }
        m.deleteHandoff()
        XCTAssertLessThan(NSHostingView(rootView: CleanupCard(manager: m).frame(width: 610)).fittingSize.height, 5, "no file, no card")
    }

    /// A very long title does not grow the row.
    func testALongTitleStaysInsideTheRow() {
        let item = Credential(id: "1", title: String(repeating: "Very long site name ", count: 40), username: String(repeating: "u", count: 300))
        let size = NSHostingView(rootView: CredentialRow(item: item, isSelected: true, toggle: {}).frame(width: 600)).fittingSize
        XCTAssertLessThanOrEqual(size.width, 600)
        XCTAssertLessThan(size.height, 60)
    }
}
