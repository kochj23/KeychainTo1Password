//
//  KeychainTo1PasswordApp.swift
//  KeychainTo1Password
//
//  Created by Jordan Koch on 5/14/26.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import SwiftUI

enum AppEnvironment {
    /// True when the app is only the host process of a test run. It must not reach `op` then: the tests
    /// supply their own, and a test run should never ask 1Password for anything.
    static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
}

@main
struct KeychainTo1PasswordApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 650, minHeight: 600)
                .frame(width: 650, height: 650)
                // The plaintext import file never outlives the app.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    HandoffFile().removeAll()
                }
        }
        .windowResizability(.contentMinSize)
    }
}
