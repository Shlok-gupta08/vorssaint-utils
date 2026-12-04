// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Combine

/// Checks GitHub Releases for a newer version and, when asked, downloads the
/// release DMG and installs it over the running app. Self-update for an app
/// distributed outside the App Store, with no third-party framework.
final class UpdateService: ObservableObject {
    static let shared = UpdateService()

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String)
        /// nil while the total size is still unknown (indeterminate spinner).
        case downloading(progress: Double?)
        case installing
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastChecked: Date?
    /// Markdown release notes for the available update, shown in the pre-install
    /// preview. Set alongside `.available`; cleared otherwise.
    @Published private(set) var availableNotes: String?
    @Published private(set) var isUpdateDownloaded = false

    private let repository = AppInfo.repositorySlug
    private var downloadedDMG: URL?
    private var downloadSHA256: String?
    private var availableVersion: String?
    private var downloadURL: URL?
    /// Size the release advertises for the asset, used to bound the download.
    private var downloadExpectedBytes: Int64?
    private var refreshTimer: Timer?
    private var notifiedVersion: String?   // last release we posted a notification for
    private var downloadSession: URLSession?
    private var feedETag: String?
    private var cachedFeed: Data?
    private var retryAfter: Date?
    private var checkInFlight = false
    private var activeCheckManual = false
    private var lastBackgroundAttempt: Date?
    private var backgroundRetryWork: DispatchWorkItem?

    private init() {}

    var autoCheckEnabled: Bool {
        get { UserDefaults.standard.object(forKey: DefaultsKey.autoCheckUpdates) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: DefaultsKey.autoCheckUpdates)
            configureAutomaticChecks()
        }
    }

    var includeBetaUpdates: Bool {
        get {
            if let explicit = UserDefaults.standard.object(forKey: DefaultsKey.includeBetaUpdates) as? Bool {
                return explicit
            }
            return AppInfo.isBeta
        }
        set {
            UserDefaults.standard.set(newValue, forKey: DefaultsKey.includeBetaUpdates)
        }
    }

    // MARK: - Scheduling

    /// Checks shortly after launch and every hour, if enabled.
    func startAutomaticChecks() {
        consumeInstallResult()
        if AppInfo.isBeta && UserDefaults.standard.object(forKey: DefaultsKey.includeBetaUpdates) == nil {
            UserDefaults.standard.set(true, forKey: DefaultsKey.includeBetaUpdates)
        }
        // Keep the explicit preview override, without replacing a real bundle.
        if AppInfo.isDeveloperBuild && UserDefaults.standard.bool(forKey: DefaultsKey.simulateUpdate) {
            let simulatedVersion = AppInfo.isBeta ? "9.9.9-beta.1" : "9.9.9"
            state = .available(version: simulatedVersion)
            availableNotes = ReleaseNotes.rawNotes(for: AppInfo.version)
            return
        }
        configureAutomaticChecks()
        if autoCheckEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                self?.check(manual: false)
            }
        }
    }

    private func configureAutomaticChecks() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        backgroundRetryWork?.cancel()
        backgroundRetryWork = nil
        guard autoCheckEnabled else { return }
        let timer = Timer(timeInterval: UpdateServiceSupport.automaticCheckInterval, repeats: true) { [weak self] _ in
            self?.check(manual: false)
        }
        timer.tolerance = 5 * 60
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    // MARK: - Check

    func check(manual: Bool) {
        performCheck(manual: manual, retryAttempt: 0)
    }

    private func performCheck(manual: Bool, retryAttempt: Int) {
        if AppInfo.isDeveloperBuild && UserDefaults.standard.bool(forKey: DefaultsKey.simulateUpdate) {
            state = .available(version: "9.9.9")
            availableNotes = ReleaseNotes.rawNotes(for: AppInfo.version)
            lastChecked = Date()
            return
        }
        if case .downloading = state { return }
        if case .installing = state { return }
        if manual {
            backgroundRetryWork?.cancel()
            backgroundRetryWork = nil
        }
        if checkInFlight || state == .checking {
            if manual && !activeCheckManual {
                activeCheckManual = true
                state = .checking
            }
            return
        }
        if let retryAfter, retryAfter > Date() {
            if manual { state = .failed("Update checks temporarily paused. Retry after \(retryAfter.formatted(date: .omitted, time: .shortened)).") }
            return
        }
        checkInFlight = true
        activeCheckManual = manual
        if manual {
            state = .checking
        } else {
            lastBackgroundAttempt = Date()
        }

        // The release workflow publishes this public, repository-owned feed.
        // Clients never need GitHub credentials or the REST API's shared-IP quota.
        var request = URLRequest(url: UpdateServiceSupport.feedURL(repository: repository))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Vorssaint/\(AppInfo.version)", forHTTPHeaderField: "User-Agent")
        if let feedETag, cachedFeed != nil { request.setValue(feedETag, forHTTPHeaderField: "If-None-Match") }
        request.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            DispatchQueue.main.async {
                let wasManual = self.activeCheckManual
                self.checkInFlight = false
                self.activeCheckManual = false
                let now = Date()
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let http = response as? HTTPURLResponse
                self.retryAfter = UpdateServiceSupport.retryDate(status: status,
                    retryAfter: http?.value(forHTTPHeaderField: "Retry-After"),
                    rateLimitReset: http?.value(forHTTPHeaderField: "X-RateLimit-Reset"), now: now)
                let data = status == 304 ? self.cachedFeed : data
                guard let data, data.count <= 1 << 20, error == nil, status == 200 || status == 304 else {
                    if wasManual {
                        self.lastChecked = now
                        self.availableNotes = nil
                        self.state = .failed(error?.localizedDescription ?? (self.retryAfter != nil
                            ? "Update feed temporarily unavailable (HTTP \(status)). Automatic checks will retry later."
                            : "Update feed HTTP \(status)"))
                    } else {
                        // Background checks never interrupt the user with offline/network errors:
                        // retry a few times silently, then quietly ignore until the next hourly check.
                        self.scheduleSilentBackgroundRetryIfNeeded(status: status, error: error, retryAttempt: retryAttempt)
                    }
                    return
                }

                let releases: [GitHubRelease]
                if let list = try? JSONDecoder().decode([GitHubRelease].self, from: data) {
                    releases = list
                } else if let single = try? JSONDecoder().decode(GitHubRelease.self, from: data) {
                    releases = [single]
                } else {
                    if wasManual {
                        self.lastChecked = now
                        self.state = .failed("Invalid update feed")
                    }
                    return
                }
                self.lastChecked = now
                self.lastBackgroundAttempt = now
                self.backgroundRetryWork?.cancel()
                self.backgroundRetryWork = nil
                if status == 200 {
                    self.cachedFeed = data
                    self.feedETag = http?.value(forHTTPHeaderField: "ETag")
                }

                let candidates = releases.map { rel -> UpdateServiceSupport.ReleaseCandidate in
                    let name = AppInfo.isDeveloperBuild ? "Vorssaint-Developer.dmg" : "Vorssaint.dmg"
                    let asset = rel.assets.first {
                        $0.name == name && UpdateServiceSupport.isRepositoryAsset($0.browserDownloadURL, repository: self.repository)
                            && UpdateServiceSupport.trustedDigest($0.digest) != nil
                    }
                    return UpdateServiceSupport.ReleaseCandidate(
                        tagName: rel.tagName,
                        isPrerelease: rel.prerelease ?? false,
                        isDraft: rel.draft ?? false,
                        dmgURL: asset?.browserDownloadURL,
                        dmgExpectedBytes: asset?.size,
                        body: rel.body,
                        sha256: UpdateServiceSupport.trustedDigest(asset?.digest)
                    )
                }

                if let chosen = UpdateServiceSupport.selectUpdate(
                    from: candidates,
                    currentVersion: AppInfo.version,
                    includeBetas: self.includeBetaUpdates,
                    currentBuild: Int64(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
                ) {
                    let versionClean = chosen.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                    if self.downloadURL != chosen.dmgURL {
                        if let old = self.downloadedDMG { try? FileManager.default.removeItem(at: old) }
                        self.downloadedDMG = nil
                        self.isUpdateDownloaded = false
                    }
                    self.downloadURL = chosen.dmgURL
                    self.downloadSHA256 = chosen.sha256
                    self.availableVersion = versionClean
                    self.downloadExpectedBytes = chosen.dmgExpectedBytes
                    self.availableNotes = ReleaseNotes.inAppUpdateNotes(from: chosen.body)
                    self.state = .available(version: versionClean)
                    if self.autoCheckEnabled && !self.isUpdateDownloaded {
                        self.downloadUpdate(installWhenReady: false)
                    }
                    // Notify once per distinct release, not on every hourly re-check.
                    if !wasManual, versionClean != self.notifiedVersion {
                        self.notifiedVersion = versionClean
                        let s = L10n.shared.s
                        Notifier.post(title: s.updateNotifyTitle,
                                      body: "\(s.updateAvailablePrefix) \(versionClean)")
                    }
                } else {
                    if let old = self.downloadedDMG { try? FileManager.default.removeItem(at: old) }
                    self.downloadedDMG = nil
                    self.isUpdateDownloaded = false
                    self.downloadURL = nil
                    self.downloadSHA256 = nil
                    self.availableVersion = nil
                    self.availableNotes = nil
                    self.state = .upToDate
                }
            }
        }.resume()
    }

    private func scheduleSilentBackgroundRetryIfNeeded(status: Int, error: Error?, retryAttempt: Int) {
        backgroundRetryWork?.cancel()
        backgroundRetryWork = nil
        guard autoCheckEnabled,
              retryAfter == nil,
              UpdateServiceSupport.shouldRetryTransientFailure(status: status, error: error),
              retryAttempt < UpdateServiceSupport.backgroundRetryDelays.count else {
            return
        }
        let delay = UpdateServiceSupport.backgroundRetryDelays[retryAttempt]
        let nextAttempt = retryAttempt + 1
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.backgroundRetryWork = nil
            guard self.autoCheckEnabled else { return }
            self.performCheck(manual: false, retryAttempt: nextAttempt)
        }
        backgroundRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Re-checks only if the last check (or recent background attempt) is older than `maxAge` (1 hour).
    func checkIfStale(maxAge: TimeInterval = UpdateServiceSupport.automaticCheckInterval) {
        guard autoCheckEnabled, !checkInFlight, backgroundRetryWork == nil else { return }
        switch state {
        case .checking, .downloading, .installing: return
        default: break
        }
        let now = Date()
        if let last = lastChecked, now.timeIntervalSince(last) < maxAge { return }
        if let lastAttempt = lastBackgroundAttempt, now.timeIntervalSince(lastAttempt) < maxAge { return }
        check(manual: false)
    }

    // MARK: - Download & install

    func downloadAndInstall() {
        if AppInfo.isDeveloperBuild && UserDefaults.standard.bool(forKey: DefaultsKey.simulateUpdate) { return }
        if let downloadedDMG, isUpdateDownloaded {
            guard SettingsBackup.saveAutomaticSnapshot(tag: "pre-update") else {
                state = .failed("Could not back up settings before updating")
                return
            }
            state = .installing
            launchInstaller(dmgPath: downloadedDMG.path, offered: availableVersion)
            return
        }
        downloadUpdate(installWhenReady: true)
    }

    func downloadUpdate(installWhenReady: Bool = false) {
        if AppInfo.isDeveloperBuild && UserDefaults.standard.bool(forKey: DefaultsKey.simulateUpdate) { return }
        if case .downloading = state { return }
        if case .installing = state { return }
        guard let downloadURL, let digest = downloadSHA256 else { return }
        // Pre-flight BEFORE spending the download: a translocated app or one
        // running from a read-only volume (the mounted DMG) can never be
        // replaced in place, so say so now instead of after the download.
        if UpdateInstallerSupport.runsFromImmutableLocation(appPath: Bundle.main.bundlePath,
                                                            volumeIsReadOnly: Self.volumeIsReadOnly) {
            let s = L10n.shared.s
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = s.updateNeedsApplicationsTitle
            alert.informativeText = s.updateNeedsApplicationsBody
            alert.runModal()
            return
        }
        // Remember the offer so a failed download restores it (the user can retry)
        // instead of dropping to a dead .failed state that hides the update and
        // blocks checkIfStale for 15 min.
        let offered: String?
        if case let .available(version) = state { offered = version } else { offered = nil }
        state = .downloading(progress: nil)

        let expectedBytes = downloadExpectedBytes
        let byteLimit = UpdateInstallerSupport.downloadByteLimit(expectedBytes: expectedBytes)
        let delegate: BoundedUpdateDownloadDelegate
        do {
            delegate = try BoundedUpdateDownloadDelegate(
                byteLimit: byteLimit,
                progress: { [weak self] receivedBytes, responseExpectedBytes in
                    let totalBytes = expectedBytes ?? responseExpectedBytes
                    guard let totalBytes, totalBytes > 0 else { return }
                    let fraction = min(Double(receivedBytes) / Double(totalBytes), 1)
                    DispatchQueue.main.async {
                        guard let self, case let .downloading(current) = self.state else { return }
                        if UpdateInstallerSupport.progressStepAdvanced(from: current, to: fraction) {
                            self.state = .downloading(progress: fraction)
                        }
                    }
                },
                completion: { [weak self] tempURL, response, error in
                    guard let self else { return }
                    self.downloadSession?.finishTasksAndInvalidate()
                    DispatchQueue.main.async {
                        self.downloadSession = nil
                    }
                    guard let tempURL, error == nil else {
                        DispatchQueue.main.async {
                            self.state = offered.map { State.available(version: $0) }
                                ?? .failed(error?.localizedDescription ?? "-")
                        }
                        return
                    }
                    // A response that cannot be the asset is dropped here, before it is
                    // moved out of the scratch space and mounted. The installer still
                    // verifies the signature; this only keeps a wrong body from getting
                    // that far.
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    let received = (try? FileManager.default.attributesOfItem(atPath: tempURL.path))
                        .flatMap { $0[.size] as? NSNumber }?.int64Value ?? 0
                    guard UpdateInstallerSupport.downloadIsUsable(status: status,
                                                                  receivedBytes: received,
                                                                  expectedBytes: expectedBytes) else {
                        try? FileManager.default.removeItem(at: tempURL)
                        DispatchQueue.main.async {
                            self.state = offered.map { State.available(version: $0) }
                                ?? .failed("HTTP \(status)")
                        }
                        return
                    }
                    guard let data = try? Data(contentsOf: tempURL, options: .mappedIfSafe),
                          UpdateServiceSupport.sha256Matches(data, expectedHex: digest) else {
                        try? FileManager.default.removeItem(at: tempURL)
                        DispatchQueue.main.async { self.state = .failed("Update checksum did not match GitHub") }
                        return
                    }
                    // Move out of the session's scratch space before handing off.
                    let dmgURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("Vorssaint-update-\(UUID().uuidString).dmg")
                    try? FileManager.default.removeItem(at: dmgURL)
                    do {
                        try FileManager.default.moveItem(at: tempURL, to: dmgURL)
                    } catch {
                        DispatchQueue.main.async {
                            self.state = offered.map { State.available(version: $0) }
                                ?? .failed(error.localizedDescription)
                        }
                        return
                    }
                    DispatchQueue.main.async {
                        self.downloadedDMG = dmgURL
                        self.isUpdateDownloaded = true
                        self.state = offered.map { .available(version: $0) } ?? .idle
                        if installWhenReady { self.downloadAndInstall() }
                    }
                })
        } catch {
            DispatchQueue.main.async {
                self.state = offered.map { State.available(version: $0) }
                    ?? .failed(error.localizedDescription)
            }
            return
        }
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        downloadSession = session
        let task = session.dataTask(with: downloadURL)
        task.resume()
    }

    /// Hands the swap to a detached shell script: it waits for this process to
    /// quit, verifies and mounts the DMG, replaces the bundle, clears
    /// quarantine and relaunches. Running it outside the app means the bundle
    /// can be replaced safely while we exit. When the app's folder is not
    /// writable by this user (standard account with the app in /Applications),
    /// the script runs through an admin prompt instead of failing silently.
    private func launchInstaller(dmgPath: String, offered: String?) {
        let appPath = Bundle.main.bundlePath
        let pid = ProcessInfo.processInfo.processIdentifier
        let fm = FileManager.default

        guard let resultURL = Self.installResultURL, let offer = offered else {
            abortInstall(dmgPath: dmgPath, offered: offered)
            return
        }
        let expectedVersion = offer.components(separatedBy: "+").first ?? offer
        try? fm.createDirectory(at: resultURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        try? fm.removeItem(at: resultURL)
        try? fm.removeItem(at: resultURL.appendingPathExtension("progress"))

        let appDirectory = (appPath as NSString).deletingLastPathComponent
        let lastFailure = UserDefaults.standard.string(forKey: DefaultsKey.updateLastInstallFailure)
        if fm.isWritableFile(atPath: appDirectory),
           !UpdateInstallerSupport.shouldForceAdminInstall(afterFailureCode: lastFailure) {
            launchUserInstaller(appPath: appPath, dmgPath: dmgPath, pid: pid,
                                resultPath: resultURL.path, expectedVersion: expectedVersion)
        } else {
            // Either the folder is not writable, or the last attempt died at
            // the copy/swap step: retry with admin rights instead of failing
            // the same way twice.
            launchAdminInstaller(appPath: appPath, dmgPath: dmgPath, pid: pid,
                                 resultPath: resultURL.path, expectedVersion: expectedVersion)
        }
    }

    private func launchUserInstaller(appPath: String, dmgPath: String, pid: Int32,
                                     resultPath: String, expectedVersion: String) {
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vorssaint-update-\(pid)-\(UUID().uuidString).sh")
        do {
            try UpdateInstallerSupport.installerScript(expectedSHA256: downloadSHA256,
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.vorssaint.utils",
                expectedBuild: availableVersion.flatMap(UpdateServiceSupport.buildNumber).map(String.init))
                .write(to: scriptURL, atomically: true, encoding: .utf8)
        } catch {
            failInstall(dmgPath: dmgPath, message: error.localizedDescription)
            return
        }

        do {
            // Its own session: a plain child would be swept away with this
            // app's session and launchd job, before the swap it is here for.
            try DetachedProcess.spawn("/bin/sh",
                                      [scriptURL.path, appPath, dmgPath, "\(pid)", resultPath,
                                       "\(getuid())", expectedVersion])
        } catch {
            try? FileManager.default.removeItem(at: scriptURL)
            failInstall(dmgPath: dmgPath, message: error.localizedDescription)
            return
        }
        // Quit so the installer can replace the bundle; it relaunches us.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NSApp.terminate(nil)
        }
    }

    /// Same installer, behind the system admin prompt via AdminShell, which
    /// serializes prompts and brings this menu bar app forward so the dialog
    /// cannot open behind another window. The script goes inline inside the
    /// elevated command (never a user-writable file run as root), started in
    /// its own session so the prompt returns while the installer waits for our
    /// exit — and so it survives that exit.
    private func launchAdminInstaller(appPath: String, dmgPath: String, pid: Int32,
                                      resultPath: String, expectedVersion: String) {
        let command = UpdateInstallerSupport.elevatedInstallCommand(appPath: appPath,
                                                                    dmgPath: dmgPath,
                                                                    pid: pid,
                                                                    resultPath: resultPath,
                                                                    uid: getuid(),
                                                                    expectedVersion: expectedVersion,
                                                                    expectedSHA256: downloadSHA256,
                                                                    bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.vorssaint.utils",
                                                                    expectedBuild: availableVersion.flatMap(UpdateServiceSupport.buildNumber).map(String.init))
        // The in-process authorization holds the main thread until it is
        // answered, and the system dialog never appears while the Extra
        // Brightness overlay is on screen (#1917). Once the request waits,
        // nothing can take the overlay down, not even the menu, so it
        // leaves first and returns if the prompt is declined; an approved
        // install quits.
        ExtraBrightnessService.shared.stop()
        AdminShell.runInProcess(command, prompt: L10n.shared.s.adminPromptUpdate) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                if granted {
                    NSApp.terminate(nil)
                } else {
                    ExtraBrightnessService.shared.syncWithPreferences()
                    // The user dismissed the admin prompt: keep the offer so
                    // the button simply works again.
                    self.abortInstall(dmgPath: dmgPath, offered: expectedVersion)
                }
            }
        }
    }

    /// Puts the world back as if the install had not been attempted: the
    /// downloaded DMG is discarded and the offer (or idle state) returns.
    private func abortInstall(dmgPath: String, offered: String?) {
        try? FileManager.default.removeItem(atPath: dmgPath)
        downloadedDMG = nil
        isUpdateDownloaded = false
        if let offered {
            state = .available(version: offered)
        } else {
            state = .idle
        }
    }

    private func failInstall(dmgPath: String, message: String) {
        try? FileManager.default.removeItem(atPath: dmgPath)
        downloadedDMG = nil
        isUpdateDownloaded = false
        state = .failed(message)
    }

    /// Whether the volume holding `path` is mounted read-only (the DMG). An
    /// unanswerable query counts as read-only: refusing with a clear message
    /// beats quitting for an install that cannot happen.
    private static func volumeIsReadOnly(_ path: String) -> Bool {
        let values = try? URL(fileURLWithPath: path)
            .resourceValues(forKeys: [.volumeIsReadOnlyKey])
        return values?.volumeIsReadOnly ?? true
    }

    // MARK: - Install result

    /// Marker the installer script writes; read on the next launch so a swap
    /// that failed after the app quit is reported instead of looking like the
    /// update was simply ignored.
    private static var installResultURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first,
              let bundleID = Bundle.main.bundleIdentifier
        else { return nil }
        return base
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("update-install-result", isDirectory: false)
    }

    private func consumeInstallResult() {
        guard let url = Self.installResultURL else { return }
        // A leftover progress file means an installer died mid-run (or is
        // still running right now); it is never a finished verdict.
        try? FileManager.default.removeItem(at: url.appendingPathExtension("progress"))
        guard let marker = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        guard let code = UpdateInstallerSupport.installFailureCode(fromMarker: marker) else {
            // The swap finished: this launch IS the new version, so any
            // remembered failure no longer applies.
            UserDefaults.standard.removeObject(forKey: DefaultsKey.updateLastInstallFailure)
            return
        }
        // Remember the failing step so the next attempt can route around it
        // (copy/swap failures retry through the admin prompt), and check
        // again soon so the update offer comes right back instead of
        // looking silently dropped.
        UserDefaults.standard.set(code, forKey: DefaultsKey.updateLastInstallFailure)
        let s = L10n.shared.s
        Notifier.post(title: s.updateNotifyTitle,
                      body: "\(s.updateInstallFailedBody) (\(code))")
        if !AppInfo.isDeveloperBuild {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.check(manual: false)
            }
        }
    }

    // MARK: - Version compare

    /// True when `latest` is a higher semantic version than `current`.
    static func isNewer(_ latest: String, than current: String) -> Bool {
        UpdateServiceSupport.isNewer(latest, than: current)
    }
}

/// Writes a response to a scratch file and abandons it once it passes
/// `byteLimit`, so a body that never ends cannot fill the disk. Shared by the
/// app update download and the What's New showcase video.
final class BoundedUpdateDownloadDelegate: NSObject, URLSessionDataDelegate {
    private let byteLimit: Int64
    private let progress: (Int64, Int64?) -> Void
    private let completion: (URL?, URLResponse?, Error?) -> Void
    private let fileURL: URL
    private let fileHandle: FileHandle
    private var response: URLResponse?
    private var responseExpectedBytes: Int64?
    private var receivedBytes: Int64 = 0
    private var completed = false
    private var exceededLimit = false
    private var writeError: Error?

    init(byteLimit: Int64,
         progress: @escaping (Int64, Int64?) -> Void,
         completion: @escaping (URL?, URLResponse?, Error?) -> Void) throws {
        self.byteLimit = byteLimit
        self.progress = progress
        self.completion = completion
        let temporaryFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Vorssaint-update-\(UUID().uuidString).download")
        fileURL = temporaryFileURL
        guard FileManager.default.createFile(atPath: temporaryFileURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            fileHandle = try FileHandle(forWritingTo: temporaryFileURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryFileURL)
            throw error
        }
    }

    deinit {
        try? fileHandle.close()
        try? FileManager.default.removeItem(at: fileURL)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response
        responseExpectedBytes = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        guard writeError == nil, !exceededLimit else { return }
        let chunkBytes = Int64(data.count)
        guard chunkBytes <= byteLimit - receivedBytes else {
            exceededLimit = true
            dataTask.cancel()
            return
        }
        do {
            try fileHandle.write(contentsOf: data)
            receivedBytes += chunkBytes
            progress(receivedBytes, responseExpectedBytes)
        } catch {
            writeError = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        let closeError: Error?
        do {
            try fileHandle.close()
            closeError = nil
        } catch {
            closeError = error
        }
        if let writeError {
            complete(location: nil, response: response, error: writeError)
        } else if exceededLimit {
            complete(location: nil, response: response, error: POSIXError(.EFBIG))
        } else if let error {
            complete(location: nil, response: response, error: error)
        } else if let closeError {
            complete(location: nil, response: response, error: closeError)
        } else {
            complete(location: fileURL, response: response, error: nil)
        }
    }

    private func complete(location: URL?, response: URLResponse?, error: Error?) {
        guard !completed else { return }
        completed = true
        if location == nil {
            try? FileManager.default.removeItem(at: fileURL)
        }
        completion(location, response, error)
    }
}

// MARK: - GitHub API shapes

private struct GitHubRelease: Decodable {
    let tagName: String
    let prerelease: Bool?
    let draft: Bool?
    let assets: [Asset]
    let body: String?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case prerelease
        case draft
        case assets
        case body
    }

    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: URL
        let size: Int64?
        let digest: String?

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
            case digest
        }
    }
}
