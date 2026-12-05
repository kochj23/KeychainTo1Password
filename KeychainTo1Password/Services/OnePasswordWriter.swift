//
//  OnePasswordWriter.swift
//  KeychainTo1Password
//
//  Creates login items in 1Password through the `op` CLI.
//
//  Created by Jordan Koch on 5/14/26.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

final class OnePasswordWriter: Sendable {

    enum WriterError: LocalizedError {
        case itemCreateFailed(String, String)

        var errorDescription: String? {
            switch self {
            case .itemCreateFailed(let item, let msg): return "Failed to create item '\(item)': \(msg)"
            }
        }
    }

    /// An `op` item template. The whole item, title and secrets included, is piped to the CLI on stdin; only the
    /// vault id is in argv (argv is readable by every process through `ps`).
    struct Template: Encodable, Equatable {
        struct Field: Encodable, Equatable {
            let id: String
            let label: String
            let type: String
            var purpose: String? = nil
            let value: String
        }
        struct URLEntry: Encodable, Equatable {
            var primary = true
            let href: String
        }
        let title: String
        var category = "LOGIN"
        var urls: [URLEntry] = []
        var fields: [Field] = []
    }

    private let cli: any OPRunning

    init(cli: any OPRunning) {
        self.cli = cli
    }

    static func template(for item: Credential, note: String) -> Template {
        var t = Template(title: item.title)
        if let url = item.url, !url.isEmpty { t.urls = [Template.URLEntry(href: url)] }
        if let username = item.username, !username.isEmpty {
            t.fields.append(.init(id: "username", label: "username", type: "STRING", purpose: "USERNAME", value: username))
        }
        if let password = item.password, !password.isEmpty {
            t.fields.append(.init(id: "password", label: "password", type: "CONCEALED", purpose: "PASSWORD", value: password))
        }
        if let otp = item.otp, !otp.isEmpty {
            t.fields.append(.init(id: "one-time-password", label: "one-time password", type: "OTP", value: otp))
        }
        let notes = [item.notes, note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        t.fields.append(.init(id: "notesPlain", label: "notesPlain", type: "STRING", purpose: "NOTES", value: notes))
        return t
    }

    func createItem(from item: Credential, inVault vaultId: String, note: String = "Imported from the macOS Passwords app") async throws {
        let body = try JSONEncoder().encode(Self.template(for: item, note: note))
        let (_, stderr, status) = await cli.run(["item", "create", "--vault=\(vaultId)", "--format=json", "-"], stdin: body)
        guard status == 0 else { throw WriterError.itemCreateFailed(item.title, stderr) }
    }
}
