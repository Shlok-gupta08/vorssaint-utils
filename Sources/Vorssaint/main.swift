// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
#if VORSSAINT_DEVELOPMENT
import Security
#endif

SuperKeyMappingGuard.runIfRequestedAndExit()
Defaults.register()
MouseAccelerationGuard.runIfRequestedAndExit()
MouseAccelerationService.recoverPendingAtLaunch()

#if VORSSAINT_DEVELOPMENT
if CommandLine.arguments.contains("--antigravity-keychain-check") {
    var status = errSecSuccess
    let identity = AgentAntigravityQuota.cliIdentity { query, result in
        status = SecItemCopyMatching(query, result)
        return status
    }
    print("AGY KEYCHAIN CHECK status=\(status) accountLabelAvailable=\(identity?.label != nil)")
    exit(status == errSecSuccess || status == errSecItemNotFound ? 0 : 1)
}
if CommandLine.arguments.contains("--notch-settings-test") {
    NotchSettingsProbe.runAndExit()
}
if CommandLine.arguments.contains("--dictation-presentation-test") {
    DictationPresentationProbe.runAndExit()
}
if CommandLine.arguments.contains("--notch-presentation-test") {
    NotchPresentationProbe.runAndExit()
}
#endif

if CommandLine.arguments.contains("--selftest") {
    SelfTest.runAndExit()
}
if CommandLine.arguments.contains("--sensors") {
    SensorDump.runAndExit()
}
if CommandLine.arguments.contains("--uninstall") {
    Uninstaller.runAndExit()
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
