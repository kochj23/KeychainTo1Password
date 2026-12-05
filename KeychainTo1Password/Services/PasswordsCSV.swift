//
//  PasswordsCSV.swift
//  KeychainTo1Password
//
//  Reads and writes the CSV the macOS Passwords app exports and imports
//  (File → Export All Passwords… / Import Passwords…). Third-party apps cannot reach
//  the Passwords store through the Security framework, so the CSV is the supported way in and out.
//
//  Created by Jordan Koch.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

enum PasswordsCSV {

    enum CSVError: LocalizedError, Equatable {
        case empty
        case noPasswordColumn
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .empty: return "That file has no rows."
            case .noPasswordColumn: return "That is not a passwords export: it has no Password column."
            case .tooLarge: return "That file is too large to be a passwords export."
            }
        }
    }

    /// The columns the Passwords app writes, in its order.
    static let header = ["Title", "URL", "Username", "Password", "Notes", "OTPAuth"]
    /// A passwords export is a few megabytes at most; anything larger is the wrong file.
    static let maxBytes = 50 * 1024 * 1024

    // MARK: Reading

    /// Parse an export. Columns are found by name (case-insensitive), so 1Password's own CSV reads too.
    /// Rows with neither a title, a URL nor a password are dropped.
    static func parse(_ text: String) throws -> [Credential] {
        guard text.utf8.count <= maxBytes else { throw CSVError.tooLarge }
        var rows = records(text)
        guard !rows.isEmpty else { throw CSVError.empty }
        let names = rows.removeFirst().map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        func column(_ candidates: String...) -> Int? { candidates.lazy.compactMap { names.firstIndex(of: $0) }.first }
        guard let password = column("password") else { throw CSVError.noPasswordColumn }
        let title = column("title", "name"), url = column("url", "website", "login_uri")
        let username = column("username", "login_username"), notes = column("notes", "note")
        let otp = column("otpauth", "otp", "totp")

        return rows.enumerated().compactMap { index, row in
            func value(_ i: Int?) -> String? {
                guard let i, i < row.count, !row[i].isEmpty else { return nil }
                return row[i]
            }
            let u = value(url)
            guard value(title) != nil || u != nil || value(password) != nil else { return nil }
            return Credential(id: "csv-\(index)", title: value(title) ?? u.flatMap { URL(string: $0)?.host } ?? "Untitled",
                              url: u, username: value(username), password: value(password), notes: value(notes), otp: value(otp))
        }
    }

    /// RFC 4180 records: quoted fields, doubled quotes, commas and line breaks inside quotes; LF or CRLF.
    static func records(_ text: String) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = ""
        var quoted = false, wasQuoted = false
        var chars = Substring(text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text).unicodeScalars.makeIterator()
        var pending = chars.next()
        func endRow() {
            row.append(field); field = ""
            if row.count > 1 || !row[0].isEmpty || wasQuoted { rows.append(row) }
            row = []; wasQuoted = false
        }
        while let c = pending {
            pending = chars.next()
            if quoted {
                if c == "\"" {
                    if pending == "\"" { field.unicodeScalars.append(c); pending = chars.next() } else { quoted = false }
                } else { field.unicodeScalars.append(c) }
            } else if c == "\"" && field.isEmpty {
                quoted = true; wasQuoted = true
            } else if c == "," {
                row.append(field); field = ""
            } else if c == "\n" || c == "\r" {
                if c == "\r", pending == "\n" { pending = chars.next() }
                endRow()
            } else { field.unicodeScalars.append(c) }
        }
        if !field.isEmpty || !row.isEmpty || wasQuoted { endRow() }
        return rows
    }

    // MARK: Writing

    /// The file the Passwords app imports. Every field is quoted, so a password is written exactly as it is.
    static func write(_ items: [Credential]) -> String {
        func q(_ s: String?) -> String { "\"" + (s ?? "").replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let lines = [header.joined(separator: ",")] + items.map {
            [$0.title, $0.url, $0.username, $0.password, $0.notes, $0.otp].map(q).joined(separator: ",")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
