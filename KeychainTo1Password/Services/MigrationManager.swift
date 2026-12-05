//
//  MigrationManager.swift
//  KeychainTo1Password
//
//  Moves logins between 1Password and the macOS Passwords app.
//
//  1Password → Passwords: the selected items are written to a private CSV, which the user imports in
//  the Passwords app (File → Import Passwords…); the file is then deleted.
//  Passwords → 1Password: the user exports a CSV from the Passwords app, this app reads it and creates
//  the items through the `op` CLI; the user's export can then be deleted from here.
//
//  Created by Jordan Koch on 5/14/26.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

enum MigrationDirection: String, CaseIterable {
    case fromOnePassword = "1Password → Passwords"
    case toOnePassword = "Passwords → 1Password"

    var icon: String {
        switch self {
        case .fromOnePassword: return "arrow.down.to.line"
        case .toOnePassword: return "arrow.up.to.line"
        }
    }
}

@MainActor
@Observable
final class MigrationManager {

    let state = MigrationState()

    private var cli: (any OPRunning)?
    private var opReader: OnePasswordReader?
    private var opWriter: OnePasswordWriter?
    private let handoff: HandoffFile

    private(set) var availableVaults: [OPVault] = []
    var selectedVault: OPVault?
    var direction: MigrationDirection = .fromOnePassword

    var isInitialized = false
    var initError: String?

    /// The items on screen: a vault's logins (no secrets until exported) or the rows of a Passwords export.
    private(set) var items: [Credential] = []
    var selected: Set<String> = []
    var isLoadingItems = false

    /// The export the user chose (Passwords → 1Password). Plaintext; `deleteSourceCSV` removes it.
    private(set) var sourceCSV: URL?
    /// The file written for the Passwords app to import (1Password → Passwords). Plaintext; `deleteHandoff` removes it.
    private(set) var handoffURL: URL?

    /// Passwords → 1Password: leave out a login the vault already has (same title and username).
    var skipDuplicates = true

    init(cli: (any OPRunning)? = nil, handoff: HandoffFile = HandoffFile()) {
        self.cli = cli
        self.handoff = handoff
    }

    // MARK: - Initialization

    func initialize() async {
        handoff.removeAll()   // a file left by a crash or a force-quit does not outlive the next launch
        do {
            let runner: any OPRunning
            if let cli { runner = cli } else {
                let real = try OPCLIRunner()
                try await real.verifyAuth()
                runner = real
            }
            cli = runner
            let reader = OnePasswordReader(cli: runner)
            opReader = reader
            opWriter = OnePasswordWriter(cli: runner)
            availableVaults = try await reader.fetchVaults()
            isInitialized = true
            initError = nil
            if availableVaults.count == 1 { selectedVault = availableVaults.first }
        } catch {
            initError = error.localizedDescription
            isInitialized = false
        }
    }

    // MARK: - Loading

    /// Forget what is on screen (a new direction, vault or file).
    func clearItems() {
        items = []
        selected = []
        sourceCSV = nil
        state.reset()
    }

    /// 1Password → Passwords: list the vault's logins. No passwords are fetched here.
    func loadItems() async {
        guard let vault = selectedVault, let opReader else { return }
        isLoadingItems = true
        defer { isLoadingItems = false }
        do {
            items = try await opReader.fetchItems(inVault: vault.id)
            selected = Set(items.map(\.id))
        } catch {
            state.phase = .failed("Failed to load 1Password items: \(error.localizedDescription)")
        }
    }

    /// Passwords → 1Password: read the CSV exported from the Passwords app.
    func loadCSV(_ url: URL) {
        clearItems()
        do {
            let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= PasswordsCSV.maxBytes else { throw PasswordsCSV.CSVError.tooLarge }
            items = try PasswordsCSV.parse(String(decoding: Data(contentsOf: url), as: UTF8.self))
            selected = Set(items.filter(\.hasPassword).map(\.id))
            sourceCSV = url
        } catch {
            state.phase = .failed("Could not read that file: \(error.localizedDescription)")
        }
    }

    // MARK: - Selection

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func selectAll() { selected = Set(items.map(\.id)) }
    func selectNone() { selected.removeAll() }

    var selectedCount: Int { selected.count }
    var totalCount: Int { items.count }

    // MARK: - Migration

    func migrate() async {
        guard let vault = selectedVault else {
            state.phase = .failed("No vault selected")
            return
        }
        let chosen = items.filter { selected.contains($0.id) }
        state.reset()
        guard !chosen.isEmpty else {
            state.phase = .failed("No items selected")
            return
        }
        state.totalItems = chosen.count
        state.phase = .migrating
        switch direction {
        case .fromOnePassword: await exportToPasswords(chosen, vaultId: vault.id)
        case .toOnePassword: await importToOnePassword(chosen, vaultId: vault.id)
        }
        state.currentItemName = ""
    }

    private func fail(_ item: Credential, _ error: Error) {
        state.failureCount += 1
        state.errors.append(MigrationError(itemName: item.title, message: error.localizedDescription))
    }

    private func exportToPasswords(_ chosen: [Credential], vaultId: String) async {
        guard let opReader else { return }
        var ready: [Credential] = []
        for item in chosen {
            state.currentItemName = item.title
            do {
                let full = try await opReader.fetchSecrets(for: item, inVault: vaultId)
                if full.hasPassword { ready.append(full); state.successCount += 1 } else { state.skippedCount += 1 }
            } catch { fail(item, error) }
            state.processedItems += 1
        }
        guard !ready.isEmpty else {
            state.phase = .failed("None of the selected items has a password to export.")
            return
        }
        do {
            handoffURL = try handoff.write(PasswordsCSV.write(ready))
            state.phase = .completed
        } catch {
            state.phase = .failed(error.localizedDescription)
        }
    }

    private func importToOnePassword(_ chosen: [Credential], vaultId: String) async {
        guard let opReader, let opWriter else { return }
        var existing: Set<String> = []
        if skipDuplicates {
            do { existing = Set(try await opReader.fetchItems(inVault: vaultId).map(\.duplicateKey)) } catch {
                state.phase = .failed("Could not check the vault for duplicates: \(error.localizedDescription)")
                return
            }
        }
        for item in chosen {
            state.currentItemName = item.title
            if !item.hasPassword || existing.contains(item.duplicateKey) {
                state.skippedCount += 1
            } else {
                do {
                    try await opWriter.createItem(from: item, inVault: vaultId)
                    existing.insert(item.duplicateKey)
                    state.successCount += 1
                } catch { fail(item, error) }
            }
            state.processedItems += 1
        }
        // The passwords are in 1Password now (or reported as failed); they need not stay in this app's memory.
        items = items.map { var i = $0; i.password = nil; i.otp = nil; i.notes = nil; return i }
        selected = []
        state.phase = .completed
    }

    // MARK: - Cleaning up the plaintext

    /// Remove the CSV written for the Passwords app.
    func deleteHandoff() {
        handoff.removeAll()
        handoffURL = nil
    }

    /// Delete the export the user chose (not to the Trash: a plaintext password file should not wait there).
    func deleteSourceCSV() {
        guard let url = sourceCSV else { return }
        do {
            try FileManager.default.removeItem(at: url)
            sourceCSV = nil
        } catch {
            state.errors.append(MigrationError(itemName: url.lastPathComponent, message: "Could not delete the export: \(error.localizedDescription)"))
        }
    }
}
