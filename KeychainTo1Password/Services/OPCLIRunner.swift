//
//  OPCLIRunner.swift
//  KeychainTo1Password
//
//  Runs the `op` CLI. Uses 1Password desktop app integration for authentication
//  (biometric unlock): no service account token.
//  Requires: `op` CLI installed + 1Password desktop integration enabled.
//
//  Created by Jordan Koch on 5/14/26.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

/// The `op` CLI as the rest of the app sees it (tests supply a scripted one).
protocol OPRunning: Sendable {
    func run(_ arguments: [String], stdin: Data?) async -> (stdout: String, stderr: String, status: Int32)
}

extension OPRunning {
    func runJSON<T: Decodable>(_ arguments: [String], as type: T.Type) async throws -> T {
        let (stdout, stderr, status) = await run(arguments, stdin: nil)
        guard status == 0 else {
            throw OPCLIRunner.CLIError.commandFailed(stderr.isEmpty ? "Command failed with status \(status)" : stderr)
        }
        guard let data = stdout.data(using: .utf8), !data.isEmpty else {
            throw OPCLIRunner.CLIError.commandFailed("Empty response from op CLI")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

final class OPCLIRunner: OPRunning, @unchecked Sendable {

    enum CLIError: LocalizedError {
        case notFound
        case authFailed(String)
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .notFound:
                return "1Password CLI (op) not found. Install: brew install 1password-cli"
            case .authFailed(let msg):
                return "1Password auth failed. Enable CLI integration in 1Password → Settings → Developer. (\(msg))"
            case .commandFailed(let msg):
                return msg
            }
        }
    }

    private let opPath: String

    /// - Parameter path: the executable to run; nil finds `op` in its usual places. Tests pass another program.
    init(path: String? = nil) throws {
        let paths = path.map { [$0] } ?? ["/opt/homebrew/bin/op", "/usr/local/bin/op", "/usr/bin/op"]
        guard let found = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw CLIError.notFound
        }
        opPath = found
    }

    func verifyAuth() async throws {
        let (_, stderr, status) = await run(["whoami"], stdin: nil)
        guard status == 0 else { throw CLIError.authFailed(stderr) }
    }

    /// Run `op`. Secrets go to the child on stdin, never in argv (argv is readable by every process through `ps`).
    func run(_ arguments: [String], stdin: Data?) async -> (stdout: String, stderr: String, status: Int32) {
        let path = opPath
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.runBlocking(path, arguments, stdin))
            }
        }
    }

    private final class Output: @unchecked Sendable { var data = Data() }

    private static func runBlocking(_ path: String, _ arguments: [String], _ stdin: Data?) -> (String, String, Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment

        let stdoutPipe = Pipe(), stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let stdinPipe: Pipe? = stdin != nil ? Pipe() : nil
        process.standardInput = stdinPipe ?? FileHandle.nullDevice

        do { try process.run() } catch { return ("", error.localizedDescription, -1) }

        // Both pipes are drained while the child runs. Reading only after it exits deadlocks as soon as the
        // output passes the pipe buffer (64 KB): a vault listing of a few hundred items is enough.
        let out = Output(), err = Output()
        let readers = DispatchGroup()
        DispatchQueue.global().async(group: readers) { out.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: readers) { err.data = stderrPipe.fileHandleForReading.readDataToEndOfFile() }

        if let stdin, let stdinPipe {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: stdin)
            try? stdinPipe.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        readers.wait()
        return (String(decoding: out.data, as: UTF8.self), String(decoding: err.data, as: UTF8.self), process.terminationStatus)
    }
}
