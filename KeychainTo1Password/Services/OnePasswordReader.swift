//
//  OnePasswordReader.swift
//  KeychainTo1Password
//
//  Reads vaults and login items from 1Password through the `op` CLI.
//  Listing a vault fetches no secrets; a password is fetched only for an item being exported.
//
//  Created by Jordan Koch on 5/14/26.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

final class OnePasswordReader: Sendable {

    private let cli: any OPRunning

    init(cli: any OPRunning) {
        self.cli = cli
    }

    func fetchVaults() async throws -> [OPVault] {
        struct VaultDTO: Decodable { let id: String; let name: String }
        return try await cli.runJSON(["vault", "list", "--format=json"], as: [VaultDTO].self).map { OPVault(id: $0.id, name: $0.name) }
    }

    /// The vault's logins and passwords, without their secrets: title, first URL and username only.
    func fetchItems(inVault vaultId: String) async throws -> [Credential] {
        struct ItemDTO: Decodable {
            let id: String
            let title: String
            let category: String
            let urls: [URLEntry]?
            let additional_information: String?
            struct URLEntry: Decodable { let href: String }
        }
        let items = try await cli.runJSON(["item", "list", "--vault=\(vaultId)", "--categories=Login,Password", "--format=json"], as: [ItemDTO].self)
        return items.map {
            Credential(id: $0.id, title: $0.title, url: $0.urls?.first?.href,
                       username: $0.additional_information.flatMap { $0 == "—" || $0.isEmpty ? nil : $0 },
                       category: $0.category.capitalized)
        }
    }

    /// One item with its password, notes and one-time-password secret.
    func fetchSecrets(for item: Credential, inVault vaultId: String) async throws -> Credential {
        struct DetailDTO: Decodable {
            let fields: [Field]?
            let urls: [URLEntry]?
            struct Field: Decodable {
                let id: String?
                let type: String?
                let value: String?
                let purpose: String?
                let totp: String?
            }
            struct URLEntry: Decodable { let href: String }
        }
        let detail = try await cli.runJSON(["item", "get", item.id, "--vault=\(vaultId)", "--format=json"], as: DetailDTO.self)
        let fields = detail.fields ?? []
        var full = item
        full.username = fields.first { $0.purpose == "USERNAME" || $0.id == "username" }?.value ?? item.username
        full.password = fields.first { $0.purpose == "PASSWORD" || $0.id == "password" }?.value
        full.notes = fields.first { $0.purpose == "NOTES" || $0.id == "notesPlain" }?.value
        full.otp = fields.first { $0.type == "OTP" }?.value.flatMap { $0.hasPrefix("otpauth://") ? $0 : nil }
        full.url = detail.urls?.first?.href ?? item.url
        return full
    }
}
