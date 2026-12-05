//
//  HandoffFile.swift
//  KeychainTo1Password
//
//  The one place this app puts passwords on disk: the CSV the Passwords app is asked to import.
//  It is plaintext for as long as it exists, so it lives in a private folder, readable only by
//  the user, kept out of backups, and removed when the import is done, when the app quits and
//  when it next starts.
//
//  Deleting it removes the file; it cannot scrub the blocks on an SSD. Keep FileVault on.
//
//  Created by Jordan Koch.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

struct HandoffFile {

    enum HandoffError: LocalizedError {
        case notWritten

        var errorDescription: String? { "The import file could not be written." }
    }

    /// The private folder. The per-user temporary directory is already 0700, outside iCloud and outside Time Machine.
    let folder: URL

    init(folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("KeychainTo1Password-handoff", isDirectory: true)) {
        self.folder = folder
    }

    var file: URL { folder.appendingPathComponent("Passwords to import.csv") }

    /// Write the CSV, replacing any earlier one. Permissions are set when the file is created, not after.
    func write(_ csv: String) throws -> URL {
        let fm = FileManager.default
        removeAll()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard fm.createFile(atPath: file.path, contents: Data(csv.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw HandoffError.notWritten
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var f = file
        try? f.setResourceValues(values)
        return file
    }

    var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

    /// Remove the file and its folder. Safe to call when there is nothing there.
    func removeAll() {
        try? FileManager.default.removeItem(at: folder)
    }
}
