// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import CryptoKit
import LocalAuthentication
import Security

private final class AgentQuotaRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// How Antigravity quota is fetched:
/// - `automatic`: reads available CLI and authenticated local profiles.
/// - `officialCLI`: explicitly restricts reads to the official CLI.
/// - `t3AndOfficial`: official `agy` CLI plus optional T3 OAuth token polling.
/// - `t3Only`: legacy T3 OAuth token polling only.
enum AgentAntigravityQuotaSource: String, CaseIterable, Identifiable {
    case automatic
    case officialCLI
    case t3AndOfficial
    case t3Only

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Automatic (CLI + local profiles)"
        case .officialCLI: return "Official CLI (agy)"
        case .t3AndOfficial: return "Official CLI + T3"
        case .t3Only: return "T3 Only (Legacy)"
        }
    }

    var includesOfficialCLI: Bool { self != .t3Only }
    var includesT3: Bool { self != .officialCLI }

    static func current(in defaults: UserDefaults = .standard) -> AgentAntigravityQuotaSource {
        guard let raw = defaults.string(forKey: DefaultsKey.notchAgentsAntigravityQuotaSource),
              let parsed = AgentAntigravityQuotaSource(rawValue: raw) else {
            return .automatic
        }
        return parsed
    }
}

/// Quotas remain available via the official Antigravity CLI (`agy /usage`) and,
/// optionally, via signed-in T3 Antigravity OAuth token profiles.
final class AgentAntigravityQuota {
    struct CLIIdentity: Equatable {
        let fingerprint: String
        let label: String?

        static func decode(_ raw: Data) -> CLIIdentity {
            var data = raw
            if let text = String(data: raw, encoding: .utf8), text.hasPrefix("go-keyring-base64:"),
               let decoded = Data(base64Encoded: String(text.dropFirst("go-keyring-base64:".count))) {
                data = decoded
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let email = (json?["id_token_email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return CLIIdentity(fingerprint: SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined(),
                               label: email.flatMap { !$0.isEmpty && $0.count <= 320 ? $0 : nil })
        }
    }

    /// Extracts the signed-in account email emitted by `agy`'s own run log
    /// without touching Keychain secrets or OAuth tokens.
    static func cliLogAccountEmail(_ data: Data) -> String? {
        guard !data.isEmpty, data.count <= 1 << 20,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let markers = ["applyAuthResult: email=", "authenticated successfully as "]
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            for marker in markers {
                guard let range = line.range(of: marker) else { continue }
                let tail = line[range.upperBound...]
                let candidate = tail.prefix { !$0.isWhitespace && $0 != "," && $0 != ";" && $0 != ")" }
                let email = String(candidate).trimmingCharacters(in: .whitespacesAndNewlines)
                if isValidAccountEmail(email) { return email }
            }
        }
        return nil
    }

    private static func isValidAccountEmail(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 320,
              !value.contains(where: \.isWhitespace) else { return false }
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else { return false }
        return true
    }

    /// Identity fields only; never search descriptions or arbitrary usage text.
    /// JWT claims are a display hint, not an authentication decision.
    static func accountEmail(in json: [String: Any]) -> String? {
        for object in [json] + ["account", "user", "profile"].compactMap({ json[$0] as? [String: Any] }) {
            for key in ["email", "id_token_email", "account_email"] {
                if let email = object[key] as? String, isValidAccountEmail(email) { return email }
            }
        }
        guard let jwt = json["id_token"] as? String, jwt.utf8.count <= 16_384 else { return nil }
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let email = claims["email"] as? String, isValidAccountEmail(email) else { return nil }
        return email
    }

    static func displayAccountLabel(for account: AgentAccount, resolvedEmail: String?) -> String? {
        if let email = resolvedEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            return email
        }
        if account.isGenericAutoLabel { return nil }
        let trimmed = account.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Background reads stay silent. Only the explicit Settings authorization
    /// action may opt into native Keychain UI. Tokens are never retained.
    static func cliIdentity(allowUI: Bool = false,
                            copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching) -> CLIIdentity? {
        let context = LAContext()
        context.interactionNotAllowed = !allowUI
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
            kSecAttrService: "gemini", kSecAttrAccount: "antigravity",
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne, kSecUseAuthenticationContext: context,
            // The agy credential lives in the legacy login keychain. Keep its
            // UI policy explicit as well as the LocalAuthentication context.
            kSecUseAuthenticationUI: allowUI ? kSecUseAuthenticationUIAllow : kSecUseAuthenticationUIFail]
        var result: CFTypeRef?
        let status = NotchFaceUnlockKeychain.performRead(allowUI: allowUI) {
            copyMatching(query as CFDictionary, &result)
        }
        if status == errSecItemNotFound { return CLIIdentity(fingerprint: "signed-out", label: nil) }
        if status == errSecSuccess, let data = result as? Data { return CLIIdentity.decode(data) }
        // Item timestamps do not expose the credential. They still detect a
        // changed login immediately when access to its email is not granted.
        let metadataContext = LAContext()
        metadataContext.interactionNotAllowed = true
        var metadata = query
        metadata.removeValue(forKey: kSecReturnData)
        metadata[kSecReturnAttributes] = true
        metadata[kSecUseAuthenticationContext] = metadataContext
        metadata[kSecUseAuthenticationUI] = kSecUseAuthenticationUIFail
        result = nil
        let metadataStatus = NotchFaceUnlockKeychain.performRead {
            copyMatching(metadata as CFDictionary, &result)
        }
        guard metadataStatus == errSecSuccess, let values = result as? NSDictionary,
              let created = values[kSecAttrCreationDate] as? Date,
              let modified = values[kSecAttrModificationDate] as? Date else { return nil }
        let stamp = Data("\(created.timeIntervalSince1970):\(modified.timeIntervalSince1970)".utf8)
        return CLIIdentity(fingerprint: "metadata:" + SHA256.hash(data: stamp).map { String(format: "%02x", $0) }.joined(), label: nil)
    }
    struct CredentialSource: Equatable {
        let accountID: String
        let label: String
        let url: URL
    }

    struct Credential: Equatable {
        let clientID: String?
        let clientSecret: String?
        let refreshToken: String?
        let project: String?
        let accessToken: String?
        let expiry: Date?
        var email: String? = nil
        var allowsUserInfo = false

        // Bind cached identity and quotas to the login, not the profile folder.
        var fingerprint: String {
            let identity = [clientID ?? "", refreshToken ?? accessToken ?? ""].joined(separator: "\n")
            return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        static func decode(_ data: Data) -> Credential? {
            guard data.count <= 65536,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            func text(_ key: String) -> String? {
                guard let value = json[key] as? String, !value.isEmpty else { return nil }
                return value
            }
            let scopes = (json["scopes"] as? [String]) ?? (text("scope") ?? "").split(separator: " ").map(String.init)
            let allowsUserInfo = scopes.contains { $0 == "email" || $0 == "https://www.googleapis.com/auth/userinfo.email" }
            let email = AgentAntigravityQuota.accountEmail(in: json)
            if let id = text("client_id"), let secret = text("client_secret"), let refresh = text("refresh_token") {
                return Credential(clientID: id, clientSecret: secret, refreshToken: refresh,
                    project: text("project_id"), accessToken: nil, expiry: nil,
                    email: email, allowsUserInfo: allowsUserInfo)
            }
            guard let token = json["token"] as? [String: Any],
                  let access = token["access_token"] as? String, !access.isEmpty,
                  let rawExpiry = token["expiry"] as? String, let expiry = AgentTimestamp.parse(rawExpiry) else { return nil }
            return Credential(clientID: nil, clientSecret: nil, refreshToken: nil, project: nil,
                              accessToken: access, expiry: expiry,
                              email: email ?? AgentAntigravityQuota.accountEmail(in: token), allowsUserInfo: allowsUserInfo)
        }
    }

    static func credentialURLs(home: URL, defaults: UserDefaults = .standard) -> [URL] {
        credentialSources(home: home, defaults: defaults).map(\.url)
    }

    static func agyExecutable(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let paths = [home.appending(path: ".local/bin/agy").path,
                     home.appending(path: ".gemini/bin/agy").path,
                     home.appending(path: "bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/agy" }
        return paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    static func credentialSources(home: URL, defaults: UserDefaults = .standard) -> [CredentialSource] {
        let quotaSource = AgentAntigravityQuotaSource.current(in: defaults)
        guard quotaSource.includesT3 else { return [] }
        let fm = FileManager.default
        var sources: [CredentialSource] = []
        var seenPaths = Set<String>()

        let configured = AgentAccountRegistry.enabledAccounts(for: .antigravity, in: defaults, home: home)
        for account in configured where !account.sourcePath.isEmpty {
            if account.isOfficialAntigravityCLI,
               quotaSource != .automatic || agyExecutable(home: home) != nil { continue }
            let base = account.expandedURL
            let candidates = [
                base.appending(path: "acp_token.json"),
                base.appending(path: "antigravity-acp/acp_token.json"),
                base.appending(path: "antigravity-oauth-token"),
                base.appending(path: "antigravity-acp/antigravity-oauth-token"),
                base.appending(path: "jetski-standalone-oauth-token"),
                base.appending(path: "antigravity-cli/antigravity-oauth-token"),
                base.appending(path: "antigravity/antigravity-oauth-token"),
                base,
            ]
            if let match = candidates.first(where: {
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: $0.path, isDirectory: &isDir) && !isDir.boolValue
            }), seenPaths.insert(match.path).inserted {
                sources.append(CredentialSource(accountID: account.id, label: account.label, url: match))
            }
        }

        // Discovery already supplies local profiles. Do not scan around the
        // registry here: an empty enabled list can be the user's explicit choice.
        return sources
    }

    private struct TokenCache {
        var credential: Credential
        var access: String?
        var expires: Date = .distantPast
        var email: String? = nil
        var identityAttemptedAccess: String? = nil
    }

    private struct CachedWindow: Codable {
        let id: String
        let kind: String
        let minutes: Int?
        let scope: String?
        let usedPercent: Double
        let resetsAt: Date?
        let disabled: Bool
    }

    private struct CachedAccountLimits: Codable {
        let accountID: String
        let accountLabel: String?
        let observedAt: Date
        let windows: [CachedWindow]
        var identityFingerprint: String? = nil
    }

    private static let quotaCacheDefaultsKey = "notchAgentsAntigravityQuotaCache"

    private let home: URL
    private let defaults: UserDefaults
    private let queue: DispatchQueue
    private let changed: (AgentLimits) -> Void
    private let session: URLSession
    private var stopped = false
    private var inFlightAccounts = Set<String>()
    private var lastPoll = Date.distantPast
    private var lastCLIPoll = Date.distantPast
    private var caches: [String: TokenCache] = [:]
    private var previousSources: [String: CredentialSource] = [:]
    private var lastFileModified: [String: Date] = [:]
    private var hydratedCache = false
    private var cliProcess: Process?
    private var currentCLIIdentity: CLIIdentity?
    private var cliGeneration = 0
    private let readCLIIdentity: () -> CLIIdentity?

    init(queue: DispatchQueue, home: URL = FileManager.default.homeDirectoryForCurrentUser,
         defaults: UserDefaults = .standard,
         configuration: URLSessionConfiguration? = nil,
         readCLIIdentity: @escaping () -> CLIIdentity? = { AgentAntigravityQuota.cliIdentity() },
         changed: @escaping (AgentLimits) -> Void) {
        self.home = home; self.defaults = defaults; self.queue = queue; self.changed = changed
        self.readCLIIdentity = readCLIIdentity
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: AgentQuotaRedirectPolicy(), delegateQueue: nil)
    }

    func stop() {
        stopped = true
        if let cliProcess, cliProcess.isRunning { cliProcess.terminate() }
        cliProcess = nil
        session.invalidateAndCancel()
        caches.removeAll()
        inFlightAccounts.removeAll()
    }

    deinit { session.invalidateAndCancel() }

    func poll(now: Date, force: Bool = false) {
        guard !stopped else { return }
        let cliAccount = Self.cliAccount(home: home, defaults: defaults)
        let identity = cliAccount != nil
            ? (readCLIIdentity() ?? CLIIdentity(fingerprint: "unavailable", label: nil))
            : CLIIdentity(fingerprint: "unavailable", label: nil)
        if let cliAccount, identity != currentCLIIdentity {
            currentCLIIdentity = identity
            cliGeneration += 1
            if let cliProcess, cliProcess.isRunning { cliProcess.terminate() }
            cliProcess = nil
            lastCLIPoll = .distantPast
            // Clear the previous login's quota immediately, even if the next
            // request fails or an old process finishes after account switching.
            changed(AgentLimits(provider: .antigravity, windows: [], observedAt: now,
                                source: .account, accountID: cliAccount.id,
                                accountLabel: Self.displayAccountLabel(for: cliAccount, resolvedEmail: identity.label)))
        }
        let sources = Self.credentialSources(home: home, defaults: defaults).filter { $0.accountID != cliAccount?.id }
        let sourceIDs = Set(sources.map(\.accountID))
        for (id, source) in previousSources where !sourceIDs.contains(id) {
            caches.removeValue(forKey: id)
            clearLimits(source)
        }
        previousSources = Dictionary(uniqueKeysWithValues: sources.map { ($0.accountID, $0) })
        if !hydratedCache {
            hydratedCache = true
            var cachedTargets: [(accountID: String, label: String)] = sources.map { ($0.accountID, $0.label) }
            if let cliAccount {
                cachedTargets.append((cliAccount.id, cliAccount.label))
            }
            deliverCachedLimits(for: cachedTargets)
        }
        if let cliAccount, force || now.timeIntervalSince(lastCLIPoll) >= 15 {
            lastCLIPoll = now
            pollCLI(account: cliAccount)
        }
        let anyFileChanged = sources.contains { source in
            guard let mtime = (try? source.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return false }
            return lastFileModified[source.accountID] != mtime
        }
        guard force || anyFileChanged || now.timeIntervalSince(lastPoll) >= 60 else { return }
        lastPoll = now
        for source in sources {
            if let mtime = (try? source.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                lastFileModified[source.accountID] = mtime
            }
            pollSource(source, now: now)
        }
    }

    static func cliAccount(home: URL, defaults: UserDefaults = .standard) -> AgentAccount? {
        let mode = AgentAntigravityQuotaSource.current(in: defaults)
        guard mode.includesOfficialCLI else { return nil }
        let enabled = AgentAccountRegistry.enabledAccounts(for: .antigravity, in: defaults, home: home)
        if mode == .automatic, agyExecutable(home: home) == nil { return nil }
        return enabled.first(where: { $0.isOfficialAntigravityCLI })
    }

    /// Only structured command output is accepted, never a model's response text.
    /// Emits clean `Session` (5h) and `Week` (weekly) windows with `scope: nil`,
    /// matching Codex's compact readout format.
    static func cliLimits(_ data: Data, account: AgentAccount, resolvedEmail: String? = nil, observedAt: Date) -> AgentLimits? {
        guard data.count <= 1 << 20,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["status"] as? String == "SUCCESS",
              let command = root["command"] as? [String: Any], command["name"] as? String == "usage",
              let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]] else { return nil }
        var windows: [AgentLimitWindow] = []
        var seen = Set<String>()
        for group in groups {
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            for bucket in buckets {
                guard let id = bucket["id"] as? String, ["gemini-5h", "gemini-weekly"].contains(id),
                      let remaining = bucket["remaining_fraction"] as? NSNumber,
                      CFGetTypeID(remaining) != CFBooleanGetTypeID(),
                      remaining.doubleValue.isFinite, (0...1).contains(remaining.doubleValue),
                      let window = bucket["window"] as? String,
                      seen.insert(id).inserted else { continue }
                let reset = (bucket["reset_time"] as? String).flatMap(AgentTimestamp.parse)
                windows.append(AgentLimitWindow(id: "antigravity.cli.\(id)",
                    kind: window == "weekly" ? .weekly : (window == "5h" ? .session : .other),
                    minutes: window == "weekly" ? 10_080 : (window == "5h" ? 300 : nil),
                    scope: nil, usedPercent: (1 - remaining.doubleValue) * 100,
                    resetsAt: reset.flatMap { $0 > observedAt ? $0 : nil }))
            }
        }
        guard !windows.isEmpty else { return nil }
        windows.sort { ($0.minutes ?? .max) < ($1.minutes ?? .max) }
        return AgentLimits(provider: .antigravity, windows: windows, observedAt: observedAt,
                           source: .account, accountID: account.id,
                           accountLabel: Self.displayAccountLabel(for: account,
                               resolvedEmail: accountEmail(in: payload) ?? accountEmail(in: root) ?? resolvedEmail),
                           billing: .subscription)
    }

    private func pollCLI(account: AgentAccount) {
        guard !stopped, cliProcess == nil,
              let executable = Self.agyExecutable(home: home) else { return }
        let process = Process()
        let generation = cliGeneration
        let identity = currentCLIIdentity
        let logURL = FileManager.default.temporaryDirectory
            .appending(path: "vorssaint-agy-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--log-file", logURL.path, "usage", "--json"]
        process.currentDirectoryURL = home
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            try? FileManager.default.removeItem(at: logURL)
            return
        }
        cliProcess = process
        // Both the CLI timeout and a parent watchdog bound the request. Reading
        // stdout off the service queue keeps the panel responsive and drains pipes.
        queue.asyncAfter(deadline: .now() + 35) { [weak self, weak process] in
            guard let self, let process, self.cliProcess === process, process.isRunning else { return }
            process.terminate()
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { try? FileManager.default.removeItem(at: logURL) }
            var data = Data()
            while let chunk = try? output.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
                if data.count + chunk.count > 1 << 20 { process.terminate(); break }
                data.append(chunk)
            }
            process.waitUntilExit()
            let logData: Data? = {
                guard let handle = try? FileHandle(forReadingFrom: logURL) else { return nil }
                defer { try? handle.close() }
                return try? handle.read(upToCount: 1 << 20)
            }()
            let resolvedEmail = logData.flatMap(Self.cliLogAccountEmail) ?? identity?.label
            let result = process.terminationStatus == 0
                ? Self.cliLimits(data, account: account, resolvedEmail: resolvedEmail, observedAt: Date()) : nil
            self?.queue.async { [weak self] in
                guard let self, !self.stopped, self.cliProcess === process,
                      self.cliGeneration == generation else { return }
                self.cliProcess = nil
                // The login can change while agy is running, between timer ticks.
                let latest = self.readCLIIdentity() ?? CLIIdentity(fingerprint: "unavailable", label: nil)
                if latest != identity {
                    self.poll(now: Date(), force: true)
                    return
                }
                // Failures preserve the prior reading's timestamp, so stale
                // limits never appear to be a successful refresh.
                guard let result else { return }
                self.saveCachedLimits(result)
                self.changed(result)
            }
        }
    }

    private func deliverCachedLimits(for targets: [(accountID: String, label: String)]) {
        guard let data = defaults.data(forKey: Self.quotaCacheDefaultsKey),
              let saved = try? JSONDecoder().decode([String: CachedAccountLimits].self, from: data) else { return }
        let cliAccount = Self.cliAccount(home: home, defaults: defaults)
        for target in targets {
            guard let entry = saved[target.accountID] else { continue }
            let account = AgentAccountRegistry.accounts(in: defaults, home: home).first { $0.id == target.accountID }
            var cachedLabel = account.flatMap { Self.displayAccountLabel(for: $0, resolvedEmail: nil) } ?? ""
            if let source = Self.credentialSources(home: home, defaults: defaults).first(where: { $0.accountID == target.accountID }) {
                guard let credential = Self.readCredential(source), entry.identityFingerprint == credential.fingerprint else { continue }
                cachedLabel = entry.accountLabel ?? cachedLabel
            }
            if let cliAccount, target.accountID == cliAccount.id {
                guard let identity = currentCLIIdentity,
                      identity.fingerprint != "unavailable", identity.fingerprint != "signed-out",
                      entry.identityFingerprint == identity.fingerprint else { continue }
                let genericLabels: Set<String> = ["Antigravity (Official CLI)", "Antigravity (Standalone)", "Antigravity"]
                let candidateEmail = entry.accountLabel.flatMap { genericLabels.contains($0) ? nil : $0 }
                cachedLabel = Self.displayAccountLabel(for: cliAccount, resolvedEmail: identity.label ?? candidateEmail) ?? ""
            }
            let windows = entry.windows.map {
                AgentLimitWindow(
                    id: $0.id,
                    kind: AgentLimitWindow.Kind(rawValue: $0.kind) ?? .other,
                    minutes: $0.minutes,
                    scope: nil,
                    usedPercent: $0.usedPercent,
                    resetsAt: $0.resetsAt,
                    disabled: $0.disabled
                )
            }
            guard !windows.isEmpty else { continue }
            changed(AgentLimits(
                provider: .antigravity,
                windows: windows,
                observedAt: entry.observedAt,
                source: .account,
                accountID: target.accountID,
                accountLabel: cachedLabel.isEmpty ? nil : cachedLabel,
                billing: .subscription
            ))
        }
    }

    private func saveCachedLimits(_ limits: AgentLimits) {
        guard let accountID = limits.accountID else { return }
        var saved: [String: CachedAccountLimits] = [:]
        if let data = defaults.data(forKey: Self.quotaCacheDefaultsKey),
           let decoded = try? JSONDecoder().decode([String: CachedAccountLimits].self, from: data) {
            saved = decoded
        }
        saved[accountID] = CachedAccountLimits(
            accountID: accountID,
            accountLabel: limits.accountLabel,
            observedAt: limits.observedAt,
            windows: limits.windows.map {
                CachedWindow(
                    id: $0.id,
                    kind: $0.kind.rawValue,
                    minutes: $0.minutes,
                    scope: $0.scope,
                    usedPercent: $0.usedPercent,
                    resetsAt: $0.resetsAt,
                    disabled: $0.disabled
                )
            },
            identityFingerprint: limits.accountID == Self.cliAccount(home: home, defaults: defaults)?.id
                ? currentCLIIdentity?.fingerprint : caches[accountID]?.credential.fingerprint
        )
        if let encoded = try? JSONEncoder().encode(saved) {
            defaults.set(encoded, forKey: Self.quotaCacheDefaultsKey)
        }
    }

    private func pollSource(_ source: CredentialSource, now: Date) {
        guard !stopped else { return }
        guard let next = Self.readCredential(source) else {
            if caches.removeValue(forKey: source.accountID) != nil { clearLimits(source) }
            return
        }
        if caches[source.accountID]?.credential != next {
            let switched = caches[source.accountID] != nil
            caches[source.accountID] = TokenCache(credential: next, email: next.email)
            if switched { clearLimits(source) }
        }
        guard !inFlightAccounts.contains(source.accountID) else { return }
        inFlightAccounts.insert(source.accountID)

        if let cached = caches[source.accountID], let access = cached.access, cached.expires > now.addingTimeInterval(60) {
            fetchWithIdentity(access, credential: next, source: source)
            return
        }
        if let access = next.accessToken, !access.isEmpty {
            if let expiry = next.expiry, expiry > now.addingTimeInterval(60) {
                caches[source.accountID]?.access = access
                caches[source.accountID]?.expires = expiry
                fetchWithIdentity(access, credential: next, source: source)
                return
            }
            // If there is no client_id/client_secret to refresh locally, still attempt
            // the token once (Google may accept recently-expired tokens or return 401 cleanly).
            if next.clientID == nil || next.clientSecret == nil || next.refreshToken == nil {
                fetchWithIdentity(access, credential: next, source: source)
                return
            }
        }
        guard let id = next.clientID, let secret = next.clientSecret, let refresh = next.refreshToken else {
            inFlightAccounts.remove(source.accountID)
            return
        }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = [
            URLQueryItem(name: "client_id", value: id),
            URLQueryItem(name: "client_secret", value: secret),
            URLQueryItem(name: "refresh_token", value: refresh),
            URLQueryItem(name: "grant_type", value: "refresh_token"),
        ]
        request.httpBody = body.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        session.dataTask(with: request) { [weak self] data, response, _ in
            self?.queue.async { [weak self] in
                guard let self, self.isCurrent(next, source: source) else { return }
                guard (response as? HTTPURLResponse)?.statusCode == 200, let data, data.count <= 65536,
                      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let access = json["access_token"] as? String, !access.isEmpty,
                      let duration = json["expires_in"] as? Double, duration > 0 else {
                    self.inFlightAccounts.remove(source.accountID)
                    return
                }
                self.caches[source.accountID]?.access = access
                if let email = Self.accountEmail(in: json) { self.caches[source.accountID]?.email = email }
                self.caches[source.accountID]?.expires = Date().addingTimeInterval(duration)
                self.fetchWithIdentity(access, credential: next, source: source)
            }
        }.resume()
    }

    private static func readCredential(_ source: CredentialSource) -> Credential? {
        guard let size = (try? source.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 65_536,
              let data = try? Data(contentsOf: source.url) else { return nil }
        return Credential.decode(data)
    }

    private func clearLimits(_ source: CredentialSource) {
        changed(AgentLimits(provider: .antigravity, windows: [], observedAt: Date(),
                            source: .account, accountID: source.accountID, accountLabel: nil))
    }

    /// Every asynchronous stage must still belong to the same on-disk login.
    private func isCurrent(_ credential: Credential, source: CredentialSource) -> Bool {
        guard !stopped else { return false }
        guard caches[source.accountID]?.credential == credential,
              Self.readCredential(source) == credential else {
            inFlightAccounts.remove(source.accountID)
            clearLimits(source)
            queue.async { [weak self] in self?.poll(now: Date(), force: true) }
            return false
        }
        return true
    }

    private func fetchWithIdentity(_ access: String, credential: Credential, source: CredentialSource) {
        guard isCurrent(credential, source: source) else { return }
        guard caches[source.accountID]?.email == nil, credential.allowsUserInfo,
              caches[source.accountID]?.identityAttemptedAccess != access else {
            fetch(access, credential: credential, source: source)
            return
        }
        caches[source.accountID]?.identityAttemptedAccess = access
        // Google's fixed HTTPS endpoint; redirects are refused by the session.
        // Missing identity permission must never prevent quota retrieval.
        var request = URLRequest(url: URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        session.dataTask(with: request) { [weak self] data, response, _ in
            self?.queue.async { [weak self] in
                guard let self, self.isCurrent(credential, source: source) else { return }
                if (response as? HTTPURLResponse)?.statusCode == 200, let data, data.count <= 65_536,
                   let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    self.caches[source.accountID]?.email = Self.accountEmail(in: json)
                }
                self.fetch(access, credential: credential, source: source)
            }
        }.resume()
    }

    private func fetch(_ access: String, credential: Credential, source: CredentialSource, fallback: Bool = false) {
        guard isCurrent(credential, source: source) else { return }
        let project = credential.project
        let host = fallback ? "cloudcode-pa.googleapis.com" : "daily-cloudcode-pa.googleapis.com"
        var request = URLRequest(url: URL(string: "https://\(host)/v1internal:retrieveUserQuotaSummary")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("antigravity/hub/2.24.0 (aidev_client; os_type=darwin; arch=arm64; cl=963137146)", forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: project.map { ["project": $0] } ?? [:])
        session.dataTask(with: request) { [weak self] data, response, _ in
            self?.queue.async { [weak self] in
                guard let self, self.isCurrent(credential, source: source) else { return }
                if (response as? HTTPURLResponse)?.statusCode == 401 {
                    self.caches[source.accountID]?.expires = .distantPast
                }
                let reading = (response as? HTTPURLResponse)?.statusCode == 200 && (data?.count ?? .max) <= 1 << 20
                    ? data.flatMap { AgentAntigravityActivity.limits($0, observed: Date()) } : nil
                if var reading {
                    reading.accountID = source.accountID
                    let account = AgentAccountRegistry.accounts(in: self.defaults, home: self.home).first { $0.id == source.accountID }
                    reading.accountLabel = self.caches[source.accountID]?.email
                        ?? account.flatMap { Self.displayAccountLabel(for: $0, resolvedEmail: nil) }
                    self.inFlightAccounts.remove(source.accountID)
                    self.saveCachedLimits(reading)
                    self.changed(reading)
                } else if !fallback {
                    self.fetch(access, credential: credential, source: source, fallback: true)
                } else {
                    self.inFlightAccounts.remove(source.accountID)
                }
            }
        }.resume()
    }
}
