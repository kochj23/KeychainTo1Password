# KeychainTo1Password

Move logins between **1Password** and the **macOS Passwords app**, in either direction.

Written by Jordan Koch.

![macOS](https://img.shields.io/badge/macOS-15.0+-blue)
![Swift](https://img.shields.io/badge/Swift-5.0-orange)
![License](https://img.shields.io/badge/license-MIT-green)

> **Status (3.0.0):** rebuilt around the Passwords app's own CSV import and export. The tests cover both
> directions against a scripted `op` CLI and invented data. It has not yet had wide use against real vaults:
> try it on two or three logins before you trust it with everything.

## How it works, and why

A third-party app cannot read or write the Passwords app's store: Apple keeps it to itself. Versions 1 and 2
of this app used the Security framework, which reaches only the old login keychain, so they never did what
the name promised. The supported way in and out of the Passwords app is its CSV file, so 3.0.0 uses that.

**1Password → Passwords**

1. Pick a vault and press **Load Items**. Only titles, URLs and usernames are listed; no password is fetched yet.
2. Select the logins and press **Create import file**. The app fetches those items and writes a CSV.
3. In the Passwords app choose **File → Import Passwords…** and pick the file (**Show in Finder** finds it).
4. Press **I've imported it. Delete the file**.

**Passwords → 1Password**

1. In the Passwords app choose **File → Export All Passwords…**
2. In this app press **Choose Export…** and pick that file. Select the logins and a vault, then **Import**.
3. Logins the vault already has (same title and username) are skipped, so running it twice is harmless.
4. Press **Delete the export file**.

One-time-password secrets (`otpauth://`) and notes travel in both directions. Passkeys cannot: neither app
exports them to CSV.

## Requirements

- macOS 15 or later (the Passwords app)
- [1Password CLI](https://developer.1password.com/docs/cli/) (`brew install 1password-cli`)
- 1Password desktop app with **Settings → Developer → Integrate with 1Password CLI** turned on

## Build

There is no packaged release yet. Build from source:

```bash
git clone git@github.com:kochj23/KeychainTo1Password.git
cd KeychainTo1Password
xcodebuild -scheme KeychainTo1Password -configuration Release build
xcodebuild test -scheme KeychainTo1Password -destination 'platform=macOS'
```

## Security

A CSV of passwords is plain text for as long as it exists. That step cannot be designed away, so the app
keeps it as short and as private as it can:

- **The file this app writes** goes in a folder inside your per-user temporary directory, created readable
  only by you (`0700` folder, `0600` file) and flagged to stay out of backups. It is deleted when you press
  the button, when the app quits, and at the next launch if the app crashed.
- **The file the Passwords app writes** goes wherever you save it. Save it somewhere that is not synced
  (not iCloud Drive, Desktop or Documents if those sync) and delete it from this app when the import is done.
  It is removed outright, not moved to the Trash.
- **Deleting is not shredding.** On an SSD a deleted file's blocks cannot be reliably overwritten. Keep
  FileVault on.
- **Secrets never go on a command line.** Each new 1Password item is piped to `op` on its standard input;
  only the vault id is an argument. (Arguments are visible to every process on the Mac.)
- **Passwords are fetched late and dropped early.** Listing a vault fetches none. After an import to
  1Password they are cleared from the app's memory.
- **Nothing is logged.** A login's description in logs and debug output shows its title and whether a
  password is set, never the password.
- **No network code.** The app talks only to the local `op` CLI (which talks to 1Password as it always
  does) and to files you choose.
- No app sandbox, so it can run `op`.

## Architecture

```mermaid
graph TD
    UI[ContentView] --> M[MigrationManager]
    M --> R[OnePasswordReader]
    M --> W[OnePasswordWriter]
    M --> C[PasswordsCSV]
    M --> H[HandoffFile]
    R --> OP[op CLI]
    W -->|item on stdin| OP
    OP --> APP[1Password desktop app]
    C -->|read| EX[Export from the Passwords app]
    H -->|private CSV| IM[Import into the Passwords app]
```

```
KeychainTo1Password/
├── Models/
│   ├── Credential.swift            # One login, as both sides understand it
│   ├── MigrationState.swift        # Progress and results
│   └── OPVault.swift
├── Services/
│   ├── OPCLIRunner.swift           # Runs `op`; secrets on stdin
│   ├── OnePasswordReader.swift     # Vaults, listings, one item's secrets
│   ├── OnePasswordWriter.swift     # Creates items from a JSON template
│   ├── PasswordsCSV.swift          # Reads and writes the Passwords CSV
│   ├── HandoffFile.swift           # The private file, and its removal
│   └── MigrationManager.swift      # Both directions
└── Views/
```

## Version history

| Version | Date | Changes |
|---------|------|---------|
| 3.0.0 | 2026-12-04 | Rebuilt around the Passwords app's CSV import and export. Removed the Security-framework keychain code, which could not reach the Passwords app. Fixed a hang on large vaults. Duplicate check on import. |
| 2.0.0 | 2026-05-14 | Bidirectional migration, item selection UI (did not function) |
| 1.0.0 | 2026-05-14 | Initial version |

## License

MIT License. See [LICENSE](LICENSE).
