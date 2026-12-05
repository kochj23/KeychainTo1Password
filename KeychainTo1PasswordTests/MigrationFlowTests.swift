//
//  MigrationFlowTests.swift
//  KeychainTo1PasswordTests
//
//  Both directions end to end against a scripted `op`. No real vault, keychain or password is touched.
//
//  Created by Jordan Koch.
//

import XCTest
@testable import KeychainTo1Password

/// A stand-in for the `op` CLI: a vault of invented logins, and a record of everything it was asked.
final class FakeOP: OPRunning, @unchecked Sendable {
    struct Call { let arguments: [String]; let stdin: Data? }
    private(set) var calls: [Call] = []
    /// id → (title, username, password)
    var vault: [(id: String, title: String, username: String, password: String)] = [
        ("id1", "Example", "alice", "fake-pass-1"), ("id2", "Bank", "bob", "fake-pass-2"), ("id3", "Empty", "carol", ""),
    ]
    var failCreateFor: String?

    func run(_ arguments: [String], stdin: Data?) async -> (stdout: String, stderr: String, status: Int32) {
        calls.append(Call(arguments: arguments, stdin: stdin))
        func json(_ o: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o), as: UTF8.self) }
        switch Array(arguments.prefix(2)) {
        case ["vault", "list"]:
            return (json([["id": "v1", "name": "Private"]]), "", 0)
        case ["item", "list"]:
            return (json(vault.map { ["id": $0.id, "title": $0.title, "category": "LOGIN", "additional_information": $0.username,
                                      "urls": [["href": "https://\($0.title.lowercased()).test"]]] as [String: Any] }), "", 0)
        case ["item", "get"]:
            guard let v = vault.first(where: { $0.id == arguments[2] }) else { return ("", "not found", 1) }
            return (json(["fields": [["id": "username", "purpose": "USERNAME", "value": v.username],
                                     ["id": "password", "purpose": "PASSWORD", "value": v.password]],
                          "urls": [["href": "https://\(v.title.lowercased()).test"]]] as [String: Any]), "", 0)
        case ["item", "create"]:
            let body = stdin.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let title = body?["title"] as? String ?? ""
            if title == failCreateFor { return ("", "simulated failure", 1) }
            let fields = body?["fields"] as? [[String: Any]] ?? []
            func value(_ id: String) -> String { fields.first { $0["id"] as? String == id }?["value"] as? String ?? "" }
            vault.append(("new\(vault.count)", title, value("username"), value("password")))
            return ("{}", "", 0)
        default:
            return ("", "unexpected: \(arguments.prefix(2))", 1)
        }
    }

    var creates: [Call] { calls.filter { $0.arguments.prefix(2) == ["item", "create"] } }
}

@MainActor
final class MigrationFlowTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("k1p-flow-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func manager(_ op: FakeOP) async -> MigrationManager {
        let m = MigrationManager(cli: op, handoff: HandoffFile(folder: folder.appendingPathComponent("handoff", isDirectory: true)))
        await m.initialize()
        return m
    }

    private func exportFile(_ csv: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Passwords.csv")
        try Data(csv.utf8).write(to: url)
        return url
    }

    /// 1Password → Passwords: listing fetches no secrets; the CSV holds the chosen items; the file is deleted on request.
    func testExportWritesAPrivateCSVAndDeletesIt() async throws {
        let op = FakeOP()
        let m = await manager(op)
        XCTAssertEqual(m.selectedVault?.id, "v1", "the only vault is chosen")
        await m.loadItems()
        XCTAssertEqual(m.items.count, 3)
        XCTAssertTrue(m.items.allSatisfy { $0.password == nil }, "a listing carries no passwords")
        XCTAssertFalse(op.calls.contains { $0.arguments.prefix(2) == ["item", "get"] }, "no secret is fetched before export")

        m.toggle("id2")   // leave the bank out
        await m.migrate()
        XCTAssertTrue(m.state.phase.isCompleted)
        XCTAssertEqual(m.state.successCount, 1)
        XCTAssertEqual(m.state.skippedCount, 1, "an item with no password is skipped, and counted")
        let url = try XCTUnwrap(m.handoffURL)
        let written = try PasswordsCSV.parse(String(contentsOf: url, encoding: .utf8))
        XCTAssertEqual(written.map(\.title), ["Example"])
        XCTAssertEqual(written.first?.password, "fake-pass-1")

        m.deleteHandoff()
        XCTAssertNil(m.handoffURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// Passwords → 1Password: secrets go to `op` on stdin, never in its arguments; duplicates and empty rows are skipped.
    func testImportSendsSecretsOnStdinAndSkipsDuplicates() async throws {
        let op = FakeOP()
        let m = await manager(op)
        m.direction = .toOnePassword
        let source = try exportFile("Title,URL,Username,Password,Notes,OTPAuth\n"
            + "Example,https://example.test,alice,fake-pass-1,,\n"       // already in the vault
            + "Shop,https://shop.test,dave,fake-pass-9,a note,\n"
            + "NoPassword,https://np.test,erin,,,\n")
        m.loadCSV(source)
        XCTAssertEqual(m.items.count, 3)
        XCTAssertEqual(m.selectedCount, 2, "a row with no password starts unselected")
        m.selectAll()
        await m.migrate()

        XCTAssertEqual(m.state.successCount, 1)
        XCTAssertEqual(m.state.skippedCount, 2)
        XCTAssertEqual(m.state.failureCount, 0)
        let create = try XCTUnwrap(op.creates.first)
        XCTAssertEqual(op.creates.count, 1)
        XCTAssertFalse(create.arguments.joined(separator: " ").contains("fake-pass-9"), "the password is not in argv")
        XCTAssertFalse(create.arguments.joined(separator: " ").contains("Shop"), "nor is the title")
        XCTAssertEqual(create.arguments.last, "-")
        XCTAssertTrue(String(decoding: try XCTUnwrap(create.stdin), as: UTF8.self).contains("fake-pass-9"))
        XCTAssertTrue(m.items.allSatisfy { $0.password == nil }, "passwords are dropped from memory when the import is done")

        // A second run of the same export creates nothing new.
        m.loadCSV(source)
        await m.migrate()
        XCTAssertEqual(op.creates.count, 1)

        m.deleteSourceCSV()
        XCTAssertNil(m.sourceCSV)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testAFailedItemIsReportedAndTheRestGoOn() async throws {
        let op = FakeOP()
        op.failCreateFor = "Shop"
        let m = await manager(op)
        m.direction = .toOnePassword
        m.loadCSV(try exportFile("Title,URL,Username,Password\nShop,https://shop.test,dave,p1\nCafe,https://cafe.test,fay,p2\n"))
        await m.migrate()
        XCTAssertEqual(m.state.failureCount, 1)
        XCTAssertEqual(m.state.successCount, 1)
        XCTAssertEqual(m.state.errors.first?.itemName, "Shop")
        XCTAssertFalse(m.state.errors.contains { $0.message.contains("p1") }, "an error never quotes a password")
    }

    func testTheWrongFileIsRefused() async throws {
        let m = await manager(FakeOP())
        m.direction = .toOnePassword
        m.loadCSV(try exportFile("Name,Email\nA,a@example.com\n"))
        XCTAssertNotNil(m.state.phase.failureMessage)
        XCTAssertTrue(m.items.isEmpty)
        XCTAssertNil(m.sourceCSV)
    }

    /// A file left behind by a crash is removed at the next launch.
    func testAStaleHandoffFileIsRemovedAtLaunch() async throws {
        let handoff = HandoffFile(folder: folder.appendingPathComponent("handoff", isDirectory: true))
        _ = try handoff.write("Title,URL,Username,Password,Notes,OTPAuth\n")
        XCTAssertTrue(handoff.exists)
        _ = await manager(FakeOP())
        XCTAssertFalse(handoff.exists)
    }

    func testTemplateCarriesTheWholeItem() {
        let t = OnePasswordWriter.template(for: Credential(id: "1", title: "Bank", url: "https://bank.test", username: "bob", password: "pw",
                                                           notes: "mine", otp: "otpauth://totp/Bank?secret=FAKE"), note: "Imported")
        XCTAssertEqual(t.title, "Bank")
        XCTAssertEqual(t.urls.map(\.href), ["https://bank.test"])
        XCTAssertEqual(t.fields.map(\.id), ["username", "password", "one-time-password", "notesPlain"])
        XCTAssertEqual(t.fields.last?.value, "mine\n\nImported")
    }
}
