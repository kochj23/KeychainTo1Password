//
//  Credential.swift
//  KeychainTo1Password
//
//  One saved login, as both sides understand it: a row of a Passwords CSV or a 1Password item.
//
//  Created by Jordan Koch.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

struct Credential: Identifiable, Sendable, Equatable {
    let id: String
    var title: String
    var url: String? = nil
    var username: String? = nil
    var password: String? = nil
    var notes: String? = nil
    /// An `otpauth://` URI, where the source has a one-time-password secret.
    var otp: String? = nil
    var category: String = "Login"

    var hasPassword: Bool { !(password ?? "").isEmpty }

    var categoryIcon: String {
        switch category.lowercased() {
        case "login": return "globe"
        case "password": return "key.fill"
        default: return "lock.fill"
        }
    }

    /// What makes two entries "the same login" when skipping duplicates: title and username, case-insensitive.
    var duplicateKey: String { "\(title.lowercased())\u{1F}\((username ?? "").lowercased())" }
}

// Never show a secret in a log, a debugger description or a failed test.
extension Credential: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "Credential(\(title), password: \(hasPassword ? "set" : "none"))" }
    var debugDescription: String { description }
}
