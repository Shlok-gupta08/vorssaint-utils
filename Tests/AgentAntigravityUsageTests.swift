// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3
import LocalAuthentication
import Security

enum AgentAntigravityUsageTests {
    private static func varint(_ number: Int) -> Data {
        var n = UInt64(number), result = Data()
        while n >= 128 { result.append(UInt8(n & 127) | 128); n >>= 7 }
        result.append(UInt8(n)); return result
    }
    private static func number(_ field: Int, _ value: Int) -> Data { varint(field << 3) + varint(value) }
    private static func bytes(_ field: Int, _ value: Data) -> Data { varint(field << 3 | 2) + varint(value.count) + value }
    private static func text(_ field: Int, _ value: String) -> Data { bytes(field, Data(value.utf8)) }
    private static func hex(_ data: Data) -> String { "X'" + data.map { String(format: "%02x", $0) }.joined() + "'" }

    static func run(_ suite: TestSuite) {
        var privacy = NotchAgentAccountPrivacy()
        suite.expect(!privacy.isRevealed("first@example.test", expanded: true), "accounts start hidden")
        privacy.toggle("first@example.test")
        suite.expect(privacy.isRevealed("first@example.test", expanded: true)
                     && !privacy.isRevealed("second@example.test", expanded: true)
                     && !privacy.isRevealed("first@example.test", expanded: false),
                     "reveal applies only to the clicked account in an expanded island")
        privacy.hide()
        suite.expect(!privacy.isRevealed("first@example.test", expanded: true), "collapsing resets account privacy before reopening")
        privacy.toggle("first@example.test", generation: 1)
        suite.expect(!privacy.isRevealed("first@example.test", expanded: true, generation: 2),
                     "even a coalesced collapse/reopen cannot reveal the previous presentation's account")
        cliQuota(suite)
        do { try accountSwitching(suite) } catch { suite.expect(false, "Antigravity account switching fixtures: \(error)") }
        do { try database(suite) } catch { suite.expect(false, "Antigravity database fixtures: \(error)") }
    }

    private static func accountSwitching(_ suite: TestSuite) throws {
        var originalUI = DarwinBoolean(true)
        _ = SecKeychainGetUserInteractionAllowed(&originalUI)
        var keychainReads = 0
        let denied = AgentAntigravityQuota.cliIdentity { query, _ in
            keychainReads += 1
            let values = query as NSDictionary
            suite.expect(values[kSecUseAuthenticationUI] as? String == kSecUseAuthenticationUIFail as String
                && (values[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == true,
                "background account lookup disallows both legacy Keychain and biometric authentication UI")
            var legacyUI = DarwinBoolean(true)
            suite.expect(SecKeychainGetUserInteractionAllowed(&legacyUI) == errSecSuccess && !legacyUI.boolValue,
                         "legacy login-keychain ACL dialogs are disabled during background identity reads")
            return errSecInteractionNotAllowed
        }
        suite.expect(denied == nil && keychainReads == 2,
                     "denied access only attempts one silent metadata fallback")
        var restoredUI = DarwinBoolean(false)
        suite.expect(SecKeychainGetUserInteractionAllowed(&restoredUI) == errSecSuccess
            && restoredUI.boolValue == originalUI.boolValue,
            "a denied identity read restores the prior Keychain interaction policy")
        func metadataIdentity(_ modified: TimeInterval) -> AgentAntigravityQuota.CLIIdentity? {
            AgentAntigravityQuota.cliIdentity { query, result in
                let values = query as NSDictionary
                guard values[kSecReturnAttributes] as? Bool == true else { return errSecInteractionNotAllowed }
                result?.pointee = NSDictionary(dictionary: [kSecAttrCreationDate as String: Date(timeIntervalSince1970: 1),
                    kSecAttrModificationDate as String: Date(timeIntervalSince1970: modified)])
                return errSecSuccess
            }
        }
        suite.expect(metadataIdentity(2)?.fingerprint != metadataIdentity(3)?.fingerprint
            && metadataIdentity(2)?.label == nil,
            "credential metadata invalidates switched-account quotas without reading a token or inventing an email")
        let first = Data(#"{"id_token_email":"first@example.test","token":{"access_token":"fixture-one"}}"#.utf8)
        let second = Data(#"{"id_token_email":"second@example.test","token":{"access_token":"fixture-two"}}"#.utf8)
        let identity1 = AgentAntigravityQuota.CLIIdentity.decode(first)
        let identity2 = AgentAntigravityQuota.CLIIdentity.decode(second)
        let wrapped = Data(("go-keyring-base64:" + first.base64EncodedString()).utf8)
        suite.expect(identity1.label == "first@example.test"
                     && AgentAntigravityQuota.CLIIdentity.decode(wrapped).label == identity1.label,
                     "active agy email decodes from raw and go-keyring-wrapped credentials")
        suite.expect(identity1.fingerprint != identity2.fingerprint
                     && AgentAntigravityQuota.CLIIdentity.decode(Data("malformed".utf8)).label == nil,
                     "account changes invalidate identity and malformed credentials never fabricate a name")
        let sampleLog = Data("""
        W1204 20:24:54.848538 67 cache.go:269] Cache(userInfo): You are not logged into Antigravity.
        I1204 20:24:54.927279 1 server_oauth.go:221] applyAuthResult: email=first@example.test, authMethod=consumer, quotaProject=
        I1204 20:24:54.927386 1 server_oauth.go:226] OAuth: authenticated successfully as first@example.test
        """.utf8)
        suite.expect(AgentAntigravityQuota.cliLogAccountEmail(sampleLog) == "first@example.test",
                     "agy run log parser extracts the authenticated email without touching Keychain")
        let fallbackLog = Data("I1204 20:24:54.927386 1 server_oauth.go:226] OAuth: authenticated successfully as second@example.test\n".utf8)
        suite.expect(AgentAntigravityQuota.cliLogAccountEmail(fallbackLog) == "second@example.test"
                     && AgentAntigravityQuota.cliLogAccountEmail(Data("applyAuthResult: email=not-an-email, authMethod=consumer\n".utf8)) == nil,
                     "agy run log parser supports fallback OAuth lines and rejects invalid email tokens")
        let home = FileManager.default.temporaryDirectory.appending(path: "vorssaint-agy-switch-\(UUID().uuidString)")
        let executable = home.appending(path: ".local/bin/agy")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let payload = home.appending(path: "quota.json")
        let emailFile = home.appending(path: "email.txt")
        let script = """
        #!/bin/sh
        LOG_PATH=""
        if [ "$1" = "--log-file" ]; then
            LOG_PATH="$2"
            shift 2
        fi
        [ "$1" = usage ] && [ "$2" = --json ] || exit 2
        if [ -n "$LOG_PATH" ] && [ -f email.txt ]; then
            EMAIL="$(/bin/cat email.txt)"
            printf 'I1204 20:24:54.927279 1 server_oauth.go:221] applyAuthResult: email=%s, authMethod=consumer, quotaProject=\\n' "$EMAIL" > "$LOG_PATH"
        fi
        /bin/cat quota.json
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        func writeQuota(_ remaining: Double, email: String) throws {
            try Data("{\"status\":\"SUCCESS\",\"command\":{\"name\":\"usage\",\"data\":{\"groups\":[{\"buckets\":[{\"id\":\"gemini-5h\",\"window\":\"5h\",\"remaining_fraction\":\(remaining)}]}]}}}".utf8).write(to: payload, options: .atomic)
            try Data(email.utf8).write(to: emailFile, options: .atomic)
        }
        let name = "com.vorssaint.tests.agy-switch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(AgentAntigravityQuotaSource.officialCLI.rawValue, forKey: DefaultsKey.notchAgentsAntigravityQuotaSource)
        let account = AgentAccount(id: AgentAccountRegistry.officialAntigravityCLIID, provider: .antigravity,
            label: "Antigravity (Official CLI)", sourcePath: home.appending(path: ".gemini").path)
        AgentAccountRegistry.save([account], in: defaults)
        let queue = DispatchQueue(label: "test.agy-switch")
        let delivered = DispatchSemaphore(value: 0)
        // Use metadata-only Keychain identities (label == nil) to match the real
        // no-prompt macOS path where the active email comes from agy's run log.
        let meta1 = AgentAntigravityQuota.CLIIdentity(fingerprint: "metadata:one", label: nil)
        let meta2 = AgentAntigravityQuota.CLIIdentity(fingerprint: "metadata:two", label: nil)
        var identity = meta1
        var readings: [AgentLimits] = []
        let reader = AgentAntigravityQuota(queue: queue, home: home, defaults: defaults, readCLIIdentity: { identity }) { limits in
            readings.append(limits)
            if !limits.windows.isEmpty { delivered.signal() }
        }
        defer { queue.sync { reader.stop() } }
        try writeQuota(0.25, email: "first@example.test")
        let now = Date()
        queue.sync { reader.poll(now: now) }
        suite.expect(delivered.wait(timeout: .now() + 5) == .success, "initial agy quota completes")
        let old = queue.sync { readings.last }
        suite.expect(old?.accountLabel == "first@example.test" && old?.windows.first?.usedPercent == 75,
                     "official quota extracts the active login email from agy's run log without Keychain access")
        try writeQuota(0.90, email: "second@example.test")
        queue.sync { identity = meta2; reader.poll(now: now.addingTimeInterval(2)) }
        let cleared = queue.sync { readings.last(where: { $0.windows.isEmpty }) }
        suite.expect(cleared?.windows.isEmpty == true && cleared?.accountLabel == nil,
                     "switching accounts clears the old quota without showing a generic Official CLI placeholder")
        suite.expect(delivered.wait(timeout: .now() + 5) == .success, "new account quota refreshes immediately")
        let fresh = queue.sync { readings.last }
        suite.expect(fresh?.accountLabel == "second@example.test" && abs((fresh?.windows.first?.usedPercent ?? -1) - 10) < 0.001,
                     "new login receives its own quota and email without restarting the reader")
        let before = queue.sync { readings.count }
        queue.sync {
            identity = meta1
            reader.poll(now: Date(), force: true)
            // Change the credential while the old subprocess is still in flight,
            // without another timer tick to notify the reader.
            identity = meta2
        }
        suite.expect(delivered.wait(timeout: .now() + 5) == .success,
                     "an account switch during the CLI request schedules a fresh request")
        let subsequent = queue.sync { Array(readings.dropFirst(before)) }
        suite.expect(subsequent.filter { !$0.windows.isEmpty }.allSatisfy { $0.accountLabel == "second@example.test" },
                     "late results from the old login cannot be published under the new account")
        let tiles = NotchAgentSupport.customizedTiles(cards: [.limits], providers: [.antigravity],
                                                      accounts: [account], config: .default)
        suite.expect(tiles.first?.accountLabel == nil,
                     "generic Official CLI auto-discovered label never leaks onto the island card header")
    }

    private static func cliQuota(_ suite: TestSuite) {
        let account = AgentAccount(id: AgentAccountRegistry.officialAntigravityCLIID, provider: .antigravity,
                                   label: "Antigravity (Official CLI)", sourcePath: "~/.gemini")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fixture = Data(#"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.78,"reset_time":"2030-01-01T00:00:00Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":0.55},
            {"id":"invalid","window":"5h","remaining_fraction":2},
            {"id":"boolean","window":"5h","remaining_fraction":true}]}]}}}
        """#.utf8)
        let reading = AgentAntigravityQuota.cliLimits(fixture, account: account, observedAt: now)
        suite.expect(reading?.accountID == account.id && reading?.accountLabel == nil,
                     "CLI quota is attributed to the concrete official CLI account without emitting a generic placeholder label")
        let resolvedReading = AgentAntigravityQuota.cliLimits(fixture, account: account, resolvedEmail: "active@example.test", observedAt: now)
        suite.expect(resolvedReading?.accountID == account.id && resolvedReading?.accountLabel == "active@example.test",
                     "CLI quota carries the resolved account email when available")
        suite.expect(reading?.windows.count == 2 && reading?.observedAt == now,
                     "CLI quota shows only Gemini five-hour and weekly buckets, excluding Claude/GPT")
        let session = reading?.windows.first
        let weekly = reading?.windows.last
        suite.expect(session?.kind == .session && session?.minutes == 300 && session?.scope == nil && session?.resetsAt == nil,
                     "Session window comes first with clean nil scope and strips epoch reset sentinel")
        suite.expect(weekly?.kind == .weekly && weekly?.minutes == 10_080 && weekly?.scope == nil
                     && abs((weekly?.usedPercent ?? -1) - 22) < 0.001 && weekly?.resetsAt != nil,
                     "Week window converts remaining fraction to used percent with clean nil scope and valid reset")
        suite.expect(AgentAntigravityQuota.cliLimits(Data(#"{"status":"ERROR"}"#.utf8), account: account, observedAt: now) == nil,
                     "failed commands cannot publish fresh limits")
        suite.expect(AgentAntigravityQuota.cliLimits(Data(#"{"status":"SUCCESS","response":"78%"}"#.utf8), account: account, observedAt: now) == nil,
                     "unstructured model response cannot masquerade as quota")

        // Verify explicit separation of Official CLI vs T3 quota sources.
        let suiteName = "com.vorssaint.tests.antigravity.quota.source.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempHome = FileManager.default.temporaryDirectory.appending(path: "vorssaint-ag-home-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempHome.appending(path: ".gemini"), withIntermediateDirectories: true)
        let t3Dir = tempHome.appending(path: ".t3/userdata/providers/antigravity/hash1/antigravity-acp")
        try? FileManager.default.createDirectory(at: t3Dir, withIntermediateDirectories: true)
        try? Data("{}".utf8).write(to: t3Dir.appending(path: "antigravity-oauth-token"))
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let officialAccount = AgentAccount(id: AgentAccountRegistry.officialAntigravityCLIID, provider: .antigravity,
                                           label: "Antigravity (Official CLI)", sourcePath: tempHome.appending(path: ".gemini").path)
        let t3Account = AgentAccount(id: "t3:antigravity:hash1", provider: .antigravity,
                                     label: "Antigravity 2", sourcePath: t3Dir.path, t3InstanceID: "antigravity_antigravity_2")
        AgentAccountRegistry.save([t3Account, officialAccount], in: defaults)

        defaults.set(AgentAntigravityQuotaSource.officialCLI.rawValue, forKey: DefaultsKey.notchAgentsAntigravityQuotaSource)
        suite.expect(AgentAntigravityQuota.cliAccount(home: tempHome, defaults: defaults)?.id == officialAccount.id,
                     "officialCLI selects the dedicated Official CLI account instead of hijacking T3 Antigravity 2")
        suite.expect(AgentAntigravityQuota.credentialSources(home: tempHome, defaults: defaults).isEmpty,
                     "officialCLI disables legacy T3 OAuth token polling")

        defaults.set(AgentAntigravityQuotaSource.t3AndOfficial.rawValue, forKey: DefaultsKey.notchAgentsAntigravityQuotaSource)
        suite.expect(AgentAntigravityQuota.cliAccount(home: tempHome, defaults: defaults)?.id == officialAccount.id
                     && AgentAntigravityQuota.credentialSources(home: tempHome, defaults: defaults).map(\.accountID) == [t3Account.id],
                     "t3AndOfficial keeps Official CLI and T3 token polling cleanly separated per account")

        defaults.set(AgentAntigravityQuotaSource.t3Only.rawValue, forKey: DefaultsKey.notchAgentsAntigravityQuotaSource)
        suite.expect(AgentAntigravityQuota.cliAccount(home: tempHome, defaults: defaults) == nil
                     && AgentAntigravityQuota.credentialSources(home: tempHome, defaults: defaults).map(\.accountID) == [t3Account.id],
                     "t3Only disables Official CLI polling and polls only T3 token accounts")
    }

    private static func database(_ suite: TestSuite) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vorssaint-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "conversation.db")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        suite.expect(sqlite3_open(file.path, &db) == SQLITE_OK, "Antigravity fixture opens")
        func execute(_ sql: String) { suite.expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "Antigravity metadata fixture SQL succeeds") }
        execute("PRAGMA journal_mode=WAL; CREATE TABLE gen_metadata(idx INTEGER PRIMARY KEY, data BLOB); CREATE TABLE steps(idx INTEGER PRIMARY KEY, metadata BLOB); CREATE TABLE trajectory_metadata_blob(data BLOB);")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp = number(1, Int(now.timeIntervalSince1970) - 10)
        execute("INSERT INTO trajectory_metadata_blob VALUES (\(hex(bytes(2, stamp))))")
        func usage(_ input: Int, request: String = "request", extra: Data = Data(), model: Int = 1318) -> Data {
            number(1, model) + number(2, input) + number(3, 15) + number(4, 20) + number(5, 1000)
                + number(9, 10) + number(10, 10) + text(11, request) + extra
        }
        func generation(_ input: Int) -> Data {
            bytes(1, number(3, 1318) + text(19, "gemini-3.8-flash-n")
                + bytes(4, usage(input, extra: text(12, "bridge")))
                + bytes(17, bytes(2, usage(5, request: "retry"))) + bytes(9, bytes(4, stamp)))
        }
        execute("INSERT INTO gen_metadata VALUES (0, \(hex(generation(100))))")
        // A step bridges a different request alias to the same generation.
        let step = bytes(9, usage(120, request: "step-request", extra: text(12, "bridge"))) + bytes(8, stamp)
        execute("INSERT INTO steps VALUES (0, \(hex(step)))")
        execute("INSERT INTO gen_metadata VALUES (1, X'0AFF')")
        let reader = AgentAntigravityUsageReader()
        let horizon = now.addingTimeInterval(-3600)
        let first = reader.read(roots: [folder, folder], since: horizon, now: now, force: true) ?? []
        suite.expect(first.count == 2, "step/generation aliases deduplicate, retries count separately, malformed metadata is skipped")
        suite.expect(first.reduce(0) { $0 + $1.record.tokens.input } == 125,
                     "duplicate counters use maxima without adding the same request twice")
        suite.expect(first.allSatisfy { $0.record.tokens.output == 20 && $0.record.tokens.reasoning == 10 },
                     "thinking and visible output are included once, even when provider output lags")
        suite.expect(first.allSatisfy { $0.record.model == "gemini-3.8-flash-n" && $0.record.cost != nil },
                     "concrete model metadata teaches unnamed steps and preserves the Flash n identity")
        suite.expect(AgentPricing.price(for: "gemini-3.8-flash-n") == AgentPricing.price(for: "gemini-3.8-flash-high")
                     && AgentPricing.price(for: "gemini-3.8-flash-n")?.input == 0.75,
                     "Flash n uses the requested Flash high estimate")
        suite.expect(AgentPricing.price(for: "gemini-3-flash-agent-a") == AgentPricing.price(for: "gemini-3.5-flash")
                        && AgentPricing.price(for: "gemini-3-flash-thinking") == AgentPricing.price(for: "gemini-3-flash-preview")
                        && AgentPricing.price(for: "gemini-3.9-flash-n") == nil
                        && AgentPricing.price(for: "gemini-3.8-flash-cyber") == nil,
                     "known runtime aliases resolve while new versions and specialized siblings stay unpriced")
        let inputCost: Double = 125 * 0.75
        let cacheWriteCost: Double = 40 * 0.75
        let cacheReadCost: Double = 2000 * 0.075
        let outputCost: Double = 40 * 3.75
        let expected = (inputCost + cacheWriteCost + cacheReadCost + outputCost) / 1_000_000
        suite.expectClose(first.reduce(0) { $0 + ($1.record.cost ?? 0) }, expected,
                          "input, cache writes, cache reads and output are priced independently", tol: 0.0000001)
        suite.expect(reader.read(roots: [folder], since: horizon, now: now.addingTimeInterval(11)) == nil,
                     "unchanged databases reuse their decoded metadata")
        execute("UPDATE gen_metadata SET data=\(hex(generation(200))) WHERE idx=0")
        let updated = reader.read(roots: [folder], since: horizon, now: now.addingTimeInterval(22)) ?? []
        suite.expect(updated.count == 2 && updated.reduce(0) { $0 + $1.record.tokens.input } == 205,
                     "WAL-only updates refresh existing usage without counting another response")
        suite.expect(reader.read(roots: [folder], since: horizon, now: now, force: true, shouldContinue: { false }) == nil,
                     "cancelling a scan preserves the last snapshot")
        let copy = folder.appending(path: "copied.db")
        execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try FileManager.default.copyItem(at: file, to: copy)
        let copied = reader.read(roots: [folder], since: horizon, now: now.addingTimeInterval(33)) ?? []
        suite.expect(copied.count == 2, "copied conversation databases cannot double-count request identities")
        let unknown = bytes(1, bytes(4, usage(7, request: "unknown", model: 999999)))
        execute("INSERT INTO gen_metadata VALUES (2, \(hex(unknown)))")
        let withUnknown = reader.read(roots: [folder], since: horizon, now: now.addingTimeInterval(44)) ?? []
        suite.expect(withUnknown.contains { $0.record.model == "antigravity-model-999999" && $0.record.cost == nil },
                     "unknown models retain tokens and stay unpriced instead of fabricating cost")
        let store = AgentUsageStore()
        let codex = AgentUsageRecord(provider: .codex, date: now, model: "gpt-6-luna", project: "", session: "other",
                                     tokens: AgentTokens(input: 1), cost: 0, savings: 0)
        store.apply([.usage(key: "codex:test", record: codex, billable: AgentBillable(tokens: codex.tokens))],
                    file: "codex", provider: .codex, tracksTurns: false, modified: now)
        store.replaceAntigravityUsage(first)
        store.replaceAntigravityUsage(updated)
        suite.expect(store.records.count == 3 && store.records.filter { $0.provider == .antigravity }.reduce(0) { $0 + $1.tokens.input } == 205,
                     "database snapshots replace stale usage instead of adding on top of it")
        store.apply([.usage(key: "codex:test", record: codex, billable: AgentBillable(tokens: codex.tokens))],
                    file: "codex", provider: .codex, tracksTurns: false, modified: now)
        suite.expect(store.records.count == 3, "replacing Antigravity preserves other providers' deduplication indices")
        store.replaceAntigravityUsage([])
        suite.expect(store.records == [codex], "deleted database usage is removed without deleting another provider's usage")
    }
}
