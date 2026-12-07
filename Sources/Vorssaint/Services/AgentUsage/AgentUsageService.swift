// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Combine
import Foundation

/// Reads Claude Code and Codex usage from their local session logs, and
/// OpenCode usage from its database, while the AI section is on, along with
/// the plan limits the Claude app saves. The files are read where they are,
/// incrementally, and nothing is copied or sent: only counters are kept, in
/// memory and in the app's private folder so the next launch reads only what
/// the agents wrote meanwhile. OpenCode's stay in memory only, and its
/// database is read again at each launch. The one request it makes fetches
/// the public price list, when the person keeps prices up to date.
///
/// Reading happens on a private queue; the main thread and that queue hand
/// work to each other asynchronously, except that a stop waits for progress
/// to be saved. The queue never waits for the main thread.
final class AgentUsageService: ObservableObject {
    static let shared = AgentUsageService()

    @Published private(set) var snapshot = AgentUsageSnapshot()
    /// When the Claude app last saved the plan's limits; nil when it never has.
    @Published private(set) var claudeAppChecked: Date?
    /// The day of the price list in use.
    @Published private(set) var pricesUpdated: Date?
    let events = PassthroughSubject<AgentUsageEvent, Never>()

    /// The history the island can show: thirteen weeks for the activity map.
    static let horizon = TimeInterval(AgentUsageSnapshot.dayCount) * 86_400
    private static let tick: TimeInterval = 30
    /// File events report a written file only once it closes, and some
    /// agents keep their log open for the whole session: logs written in the
    /// last half hour, or holding a turn, are checked this often instead.
    private static let poll: TimeInterval = 2
    private static let pollWindow: TimeInterval = 30 * 60
    /// Coalesce a live log's bursts into one history and display update.
    private static let publishDelay: TimeInterval = 1
    /// How often progress is saved while agents write, besides on quit and
    /// pause; a launch after a crash reads again only what came after.
    private static let saveInterval: TimeInterval = 5 * 60

    private let queue = DispatchQueue(label: "com.vorssaint.agent-usage", qos: .utility, autoreleaseFrequency: .workItem)
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let antigravityUsage = AgentAntigravityUsageReader()

    /// Lets a stop end a first read that is still going on the queue.
    private final class Cancellation {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    // Main thread.
    private var running = false
    /// Reading waits while the island is away; what was read stays.
    private var paused = false
    private var session = 0
    private var cancellation = Cancellation()
    private var timer: Timer?
    private var providers: [AgentProvider] = []
    private var pricesInFlight = false
    private var pricesAttempted = Date.distantPast
    private var pricesFailed = false
    /// When the list on disk was downloaded; nil until the queue has looked.
    private var pricesSaved: Date?

    // Confined to `queue`.
    private var readerSession = -1
    private var readerCancellation: Cancellation?
    private var enabled: Set<AgentProvider> = []
    private var store = AgentUsageStore()
    private var cursors: [String: AgentLogCursor] = [:]
    private var watcher: AgentLogWatcher?
    private var watchedRoots: [AgentLogRoot] = []
    private var poller: DispatchSourceTimer?
    private var publishScheduled = false
    /// The last snapshot handed over, to tell when time alone changes it.
    private var published = AgentUsageSnapshot()
    private var claudePlan: AgentPlan?
    /// The organization Claude Code signs in to, when its profile says.
    private var claudeOrganization: String?
    private var claudeProfileModified: Date?
    private var claudeAppModified: Date?
    private var claudeAppSamples: [AgentClaudeAppUsage.Sample] = []
    private var shippedPrices: AgentPriceList?
    private var limitNotifications = AgentLimitNotifications()
    private var weeklyReminders = AgentWeeklyReminders(data: UserDefaults.standard.data(forKey: AgentWeeklyReminders.historyKey))
    private var budgetDay: Date?
    private var lastRootCheck = Date.distantPast
    /// Tells whether reading moved on since progress was last saved.
    /// Nil until this reading saved or resumed progress: the first save
    /// always replaces what is on disk, which may hold agents now off.
    private var savedMark: Int?
    private var lastSave = Date.distantPast
    private var antigravityActivity: AgentAntigravityActivity?
    private var antigravityLive: [AgentLiveSession] = []
    private var antigravityPlan: AgentPlan?
    private var codexAccountEmail: String?
    private var codexAuthModified: Date?
    private var codexAccountLookupInFlight = false
    private var codexAccountLookupAttempted = Date.distantPast

    private init() {}

    static func isNeeded(in defaults: UserDefaults = .standard) -> Bool {
        NotchAgentSupport.isEnabled(in: defaults)
            || needsAutomation(in: defaults)
    }

    static func needsAutomation(in defaults: UserDefaults = .standard) -> Bool {
        AppFeature.keepAwake.isAvailable(in: defaults) && defaults.bool(forKey: DefaultsKey.keepAwakeAIAgents)
    }

    static func canPauseForVisibility(in defaults: UserDefaults = .standard) -> Bool {
        !needsAutomation(in: defaults)
    }

    func syncWithPreferences() {
        guard Self.isNeeded() else { stop(); return }
        let wanted = NotchAgentSupport.providers()
        // An agent turned off is no longer read at all, and one turned on is
        // read from its start: both take a fresh reading, which would not
        // resume progress saved for the old set, so it goes at once.
        if running, wanted != providers { stop(keepingProgress: false) }
        if !running {
            running = true
            session += 1
            cancellation = Cancellation()
            providers = wanted
            start(session: session, providers: Set(wanted), cancellation: cancellation)
        } else if paused {
            resume()
        }
        syncPrices()
    }

    /// Stops reading while the island is away, as with the display asleep or
    /// the Mac locked, and keeps what was read: reading every log again on the
    /// way back costs far more than the pause saves.
    func pause() {
        guard running, !paused, Self.canPauseForVisibility() else { return }
        paused = true
        timer?.invalidate()
        timer = nil
        queue.async { [self] in
            poller?.cancel()
            poller = nil
            antigravityActivity?.stop()
            antigravityActivity = nil
            antigravityPlan = nil
            watcher?.stop()
            saveProgress()
        }
    }

    /// Reads what the agents wrote meanwhile, from where each log stopped.
    private func resume() {
        paused = false
        startTimer()
        queue.async { [self] in
            guard readerSession >= 0 else { return }
            watch(AgentLogRoot.all(home: home).filter { enabled.contains($0.provider) })
            filesChanged([], rescan: true)
            startPolling()
            // Time went by meanwhile: a window or the day may have moved on.
            schedulePublish()
        }
    }

    func stop(keepingProgress keeps: Bool = true) {
        // A first read still going stops at its next chunk, so the wait
        // below is short.
        if running { cancellation.cancel() }
        settleArchive(keeping: keeps && Self.isNeeded())
        guard running else { return }
        running = false
        paused = false
        session += 1
        timer?.invalidate()
        timer = nil
        providers = []
        pricesInFlight = false
        pricesSaved = nil
        snapshot = AgentUsageSnapshot()
        claudeAppChecked = nil
        queue.async { [self] in
            readerSession = -1
            antigravityActivity?.stop()
            antigravityActivity = nil
            antigravityLive = []
            antigravityPlan = nil
            codexAccountEmail = nil
            codexAuthModified = nil
            codexAccountLookupInFlight = false
            codexAccountLookupAttempted = .distantPast
            readerCancellation = nil
            poller?.cancel()
            poller = nil
            watcher?.stop()
            watcher = nil
            watchedRoots = []
            store = AgentUsageStore()
            antigravityUsage.reset()
            cursors.removeAll()
            published = AgentUsageSnapshot()
            limitNotifications = AgentLimitNotifications()
            budgetDay = nil
            claudePlan = nil
            claudeOrganization = nil
            claudeProfileModified = nil
            claudeAppModified = nil
            claudeAppSamples = []
            savedMark = nil
            lastSave = .distantPast
        }
    }

    /// Limits an agent read from the account on request, newer than its
    /// logs until it writes again: after a banked reset, right away.
    func noteLimits(_ reading: AgentLimits) {
        guard running else { return }
        queue.async { [self] in
            guard readerSession >= 0, enabled.contains(reading.provider) else { return }
            store.updateLimits(reading)
            checkLimits()
            schedulePublish()
        }
    }

    /// Only OK acknowledges a live reminder; opening or collapsing never does.
    func acknowledgeWeeklyReminder(_ id: String) {
        guard let reminder = snapshot.weeklyReminders.first(where: { $0.id == id }) else { return }
        queue.async { [self] in
            guard readerSession >= 0 else { return }
            weeklyReminders.acknowledge(reminder)
            UserDefaults.standard.set(weeklyReminders.data, forKey: AgentWeeklyReminders.historyKey)
            publish()
        }
    }

    func noteCodexAccountEmail(_ email: String) {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard running, !trimmed.isEmpty else { return }
        queue.async { [self] in
            guard readerSession >= 0, enabled.contains(.codex), codexAccountEmail != trimmed else { return }
            codexAccountEmail = trimmed
            schedulePublish()
        }
    }

    /// Opening the page shows the latest limits the Claude app saved.
    func pageDidAppear() {
        guard running else { return }
        queue.async { [self] in
            guard readerSession >= 0 else { return }
            readClaudeApp(now: Date())
            refreshCodexAccountIfNeeded(now: Date())
            antigravityActivity?.refreshLimits()
            checkLimits()
            publish()
        }
    }

    // MARK: Reading

    private func startTimer() {
        let timer = Timer(timeInterval: Self.tick, repeats: true) { [weak self] _ in self?.tickTimer() }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func start(session: Int, providers: Set<AgentProvider>, cancellation: Cancellation) {
        startTimer()
        queue.async { [self] in
            readerSession = session
            readerCancellation = cancellation
            enabled = providers
            store = AgentUsageStore()
            cursors.removeAll()
            // Prices first, so the first read is already priced.
            loadPrices()
            let horizon = Date().addingTimeInterval(-Self.horizon)
            let roots = AgentLogRoot.all(home: home).filter { providers.contains($0.provider) }
            let files = AgentLogReader.discover(roots, since: horizon)
            // Resumes where the last launch stopped, among the logs there now.
            if let saved = AgentUsageArchive.load(), saved.providers == providers {
                let resumed = AgentUsageArchive.resume(saved, logs: Set(files.map(\.path)), since: horizon)
                (store, cursors) = (resumed.store, resumed.cursors)
                // What the resume took back leaves the disk at the next save.
                if resumed.unchanged { savedMark = progressMark }
            }
            for file in files {
                // A stop while reading leaves the rest for the next start.
                guard !cancellation.isCancelled else { return }
                read(file.path, provider: file.provider)
            }
            guard !cancellation.isCancelled else { return }
            let now = Date()
            readAntigravityUsage(now: now, force: true)
            // A turn left open by a crash would otherwise stay working.
            store.closeIdleTurns(now: now, after: NotchAgentSupport.idleTurn)
            closeEndedTurns(roots, atLaunch: true)
            // The account Claude Code uses picks the Claude app's readings.
            readClaudePlan()
            refreshCodexAccountIfNeeded(now: now)
            readClaudeApp(now: now)
            store.reportsTransitions = true
            _ = limitNotifications.update(limits: store.limits, accounts: store.accountLimits,
                                          threshold: NotchAgentSupport.limitThreshold() ?? NotchAgentSupport.defaultLimitThreshold)
            // A budget already passed before launch is history, not news.
            let today = Calendar.autoupdatingCurrent.startOfDay(for: now)
            if let budget = NotchAgentSupport.dailyBudget(),
               store.records.lazy.filter({ $0.date >= today }).reduce(0.0, { $0 + ($1.cost ?? 0) }) >= budget {
                budgetDay = today
            }
            watch(roots)
            startPolling()
            publish()
            saveProgress()
        }
    }

    /// Saves progress, or removes it once the section is off, even what an
    /// earlier launch saved. Quitting stops the service too and ends the
    /// process right after, so this returns only once the file is settled.
    /// Main thread.
    private func settleArchive(keeping keeps: Bool) {
        queue.sync {
            if keeps { saveProgress() } else { AgentUsageArchive.remove() }
        }
    }

    /// Saves what was read, when reading moved on since the last save. Runs
    /// on `queue`.
    private func saveProgress() {
        guard readerSession >= 0 else { return }
        let mark = progressMark
        lastSave = Date()
        guard mark != savedMark else { return }
        // A log that started over while running still counts what its old
        // contents gave. Left out, the next launch reads it as rewritten.
        // OpenCode's database and Antigravity's rewritten transcripts keep
        // their per-session progress in memory and are read each launch.
        let kept = cursors.values.filter { !$0.restarted && $0.provider != .opencode && $0.provider != .antigravity }
        let contents = AgentUsageArchive.Contents(providers: enabled, store: store.saved, cursors: kept.map(\.saved))
        if AgentUsageArchive.save(contents) { savedMark = mark }
    }

    /// Changes whenever a log is read further, replaced or let go. OpenCode,
    /// which is never saved, leaves it alone.
    private var progressMark: Int {
        let records = store.records.reduce(0) { $1.provider == .opencode ? $0 : $0 + 1 }
        return cursors.values.reduce(records) { mark, cursor in
            guard cursor.provider != .opencode else { return mark }
            var hasher = Hasher()
            hasher.combine(cursor.path)
            hasher.combine(cursor.offset)
            hasher.combine(cursor.identity)
            return mark &+ hasher.finalize()
        }
    }

    /// Runs on `queue`.
    private func startPolling() {
        antigravityActivity?.stop()
        antigravityActivity = nil
        // Always run the T3/Antigravity activity monitor when any provider is enabled
        // because T3 Code can run Antigravity, Codex, and Claude multi-instance threads.
        if !enabled.isEmpty {
            let reader = AgentAntigravityActivity(queue: queue, changed: { [weak self] live in
                guard let self, self.readerSession >= 0 else { return }
                self.antigravityLive = live.filter { self.enabled.contains($0.provider) }
                self.schedulePublish()
            }, limitsChanged: { [weak self] limits in
                self?.noteLimits(limits)
            }, planChanged: { [weak self] plan in
                guard let self, self.readerSession >= 0 else { return }
                self.antigravityPlan = plan
                self.schedulePublish()
            })
            antigravityActivity = reader
            reader.start()
        }
        poller?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.poll, repeating: Self.poll, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let read = self.pollOpenLogs(within: Self.pollWindow)
            let usageRead = self.readAntigravityUsage(now: Date())
            let stopped = self.store.closeSettledTurns(now: Date())
            // After the logs, so a turn its last lines ended ends as usual.
            guard self.closeEndedTurns(self.watchedRoots) || read || usageRead || stopped else { return }
            self.checkLimits()
            self.schedulePublish()
        }
        timer.resume()
        poller = timer
    }

    /// Reads the logs that grew, were replaced or disappeared since the last
    /// look, among those an agent may still be writing. True when that
    /// changed what is stored.
    private func pollOpenLogs(within window: TimeInterval) -> Bool {
        guard readerSession >= 0 else { return false }
        let now = Date()
        // A turn gone quiet, as while it waits for an approval, is noticed
        // as soon as its work resumes.
        var working = Set(store.turns.keys).union(store.waiting.keys)
        // An OpenCode turn is kept by database and session.
        for key in working {
            if let mark = key.firstIndex(of: "#") { working.insert(String(key[..<mark])) }
        }
        var changed = false
        for (path, cursor) in cursors
        where working.contains(path) || now.timeIntervalSince(cursor.modified) < window {
            if cursor.provider == .opencode {
                // A database changes in place: its write-ahead log grows instead.
                if let modified = AgentOpenCodeReader.modified(path), modified <= cursor.modified { continue }
                if read(path, provider: cursor.provider) { changed = true }
                continue
            }
            var info = stat()
            let exists = stat(path, &info) == 0
            let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                                + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            guard !exists || UInt64(max(0, info.st_size)) != cursor.offset
                    || UInt64(info.st_ino) != cursor.identity
                    || ((cursor.provider == .antigravity || path.hasSuffix(".jsonl.zst")) && modified != cursor.modified) else { continue }
            if read(path, provider: cursor.provider) { changed = true }
        }
        return changed
    }

    /// Ends the Claude turns whose process is gone. True when one was showing.
    @discardableResult
    private func closeEndedTurns(_ roots: [AgentLogRoot], atLaunch: Bool = false) -> Bool {
        guard store.showsClaudeTurn else { return false }
        let folders = roots.filter { $0.provider == .claude }
            .map { $0.url.deletingLastPathComponent().appending(path: "sessions", directoryHint: .isDirectory) }
        return store.closeEndedTurns(AgentSessionRegistry.read(folders), atLaunch: atLaunch)
    }

    /// True when the log had entries to apply, or was gone and took a
    /// working turn with it.
    @discardableResult
    private func read(_ path: String, provider: AgentProvider) -> Bool {
        guard let cancellation = readerCancellation, !cancellation.isCancelled else { return false }
        guard FileManager.default.fileExists(atPath: path) else {
            cursors[path] = nil
            return store.forget(file: path)
        }
        let cursor = cursors[path] ?? AgentLogCursor(path: path, provider: provider)
        cursors[path] = cursor
        if provider == .antigravity {
            // Include the product directory: App/IDE/CLI can share a UUID.
            let url = URL(fileURLWithPath: path)
            let session = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            cursor.state.session = session.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                + ":" + session.lastPathComponent
        }
        var changed = false
        let now = Date()
        AgentLogReader.readAppended(cursor, since: now.addingTimeInterval(-Self.horizon),
                                    shouldContinue: { !cancellation.isCancelled }) { line in
            // Apply in log order while the chunk is alive instead of retaining
            // every parsed entry until a potentially multi-gigabyte file ends.
            let entries: [AgentLogEntry]
            switch provider {
            case .claude: entries = AgentLogParser.parseClaude(line, state: &cursor.state, now: now)
            case .codex: entries = AgentLogParser.parseCodex(line, state: &cursor.state, now: now)
            case .opencode: entries = AgentLogParser.parseOpenCode(line, state: &cursor.state, now: now)
            case .antigravity: entries = AgentLogParser.parseAntigravity(line, state: &cursor.state, now: now)
            }
            guard !entries.isEmpty else { return }
            changed = true
            let isSubagent = provider == .opencode && !cursor.state.parentSession.isEmpty
            let turnFile = provider == .opencode && !cursor.state.session.isEmpty ? "\(path)#\(cursor.state.session)" : path
            let tracksTurns = isSubagent ? false : cursor.tracksTurns
            let parent = isSubagent ? "\(path)#\(cursor.state.parentSession)" : cursor.parent
            let finished = store.apply(entries, file: turnFile, provider: provider, tracksTurns: tracksTurns,
                                       parent: parent, modified: cursor.modified, now: now)
            finished.forEach(report)
        }
        return changed
    }

    private func watch(_ roots: [AgentLogRoot]) {
        let existing = roots.filter(\.exists)
        watchedRoots = existing
        lastRootCheck = Date()
        if watcher == nil {
            watcher = AgentLogWatcher(queue: queue) { [weak self] paths, rescan in
                self?.filesChanged(paths, rescan: rescan)
            }
        }
        if existing.isEmpty { watcher?.stop() } else { watcher?.start(existing.map(\.url.path)) }
    }

    private func filesChanged(_ paths: [String], rescan: Bool) {
        guard readerSession >= 0, !watchedRoots.isEmpty else { return }
        var changed = false
        if rescan {
            for file in AgentLogReader.discover(watchedRoots, since: Date().addingTimeInterval(-Self.horizon)) {
                if read(file.path, provider: file.provider) { changed = true }
            }
        } else {
            for path in Set(paths) where AgentLogReader.isLog(path) {
                let actualPath = path.hasSuffix("-wal") ? String(path.dropLast(4)) : path
                guard let root = watchedRoots.first(where: { actualPath.hasPrefix($0.url.path + "/") }),
                      root.provider != .opencode
                        || actualPath == root.url.appending(path: AgentOpenCodeReader.database).path else { continue }
                if root.provider == .antigravity,
                   !actualPath.hasSuffix("/.system_generated/logs/transcript.jsonl") { continue }
                if read(actualPath, provider: root.provider) { changed = true }
            }
        }
        // Saved tool output and lines with nothing to keep do not change the
        // summary or require a display update.
        guard changed else { return }
        checkLimits()
        schedulePublish()
    }

    /// Bursts of writes publish once.
    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        queue.asyncAfter(deadline: .now() + Self.publishDelay) { [self] in
            publishScheduled = false
            publish()
        }
    }

    @discardableResult
    private func readAntigravityUsage(now: Date, force: Bool = false) -> Bool {
        guard enabled.contains(.antigravity), let cancellation = readerCancellation,
              let entries = antigravityUsage.read(roots: AgentAntigravityUsageReader.roots(home: home),
                since: now.addingTimeInterval(-Self.horizon), now: now, force: force,
                shouldContinue: { !cancellation.isCancelled }) else { return false }
        store.replaceAntigravityUsage(entries)
        return true
    }

    private func tickTimer() {
        guard running else { return }
        syncPrices()
        queue.async { [self] in
            guard readerSession >= 0 else { return }
            let now = Date()
            let before = inputs
            store.closeIdleTurns(now: now, after: NotchAgentSupport.idleTurn)
            store.dropRecords(before: now.addingTimeInterval(-Self.horizon))
            // A log kept open through a long pause reports nothing when work
            // resumes; the day's logs are looked at less often than recent ones.
            var changed = pollOpenLogs(within: 86_400)
            // A folder that appears later, like a first Codex session, is
            // picked up without a restart.
            if now.timeIntervalSince(lastRootCheck) > 300 {
                let roots = AgentLogRoot.all(home: home).filter { enabled.contains($0.provider) }
                if roots.filter(\.exists) != watchedRoots {
                    for file in AgentLogReader.discover(roots, since: now.addingTimeInterval(-Self.horizon)) {
                        if read(file.path, provider: file.provider) { changed = true }
                    }
                    watch(roots)
                }
                lastRootCheck = now
                readClaudePlan()
            }
            readClaudeApp(now: now)
            refreshCodexAccountIfNeeded(now: now)
            checkLimits()
            reportRenewals(now: now)
            if now.timeIntervalSince(lastSave) >= Self.saveInterval { saveProgress() }
            // Publish only when stored values or sliding time windows change.
            if changed || inputs != before || AgentUsageSummary.movesWithClock(published, now: now)
                || AgentWeeklyReminderSettings.current().enabled {
                schedulePublish()
            }
        }
    }

    /// Runs on `queue`. Reads the active Codex account email via `codex app-server`
    /// (watching only `~/.codex/auth.json`'s modification date to detect sign-in changes).
    private func refreshCodexAccountIfNeeded(now: Date) {
        guard readerSession >= 0, enabled.contains(.codex), !codexAccountLookupInFlight else { return }
        let authURL = home.appending(path: ".codex/auth.json")
        let modified = (try? authURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let authChanged = modified != codexAuthModified
        if authChanged && codexAuthModified != nil {
            codexAccountEmail = nil
        }
        guard authChanged || (codexAccountEmail == nil && now.timeIntervalSince(codexAccountLookupAttempted) >= 60) else {
            return
        }
        codexAccountLookupInFlight = true
        codexAccountLookupAttempted = now
        codexAuthModified = modified
        let session = readerSession
        let home = self.home
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let apps = AgentCodexServer.appIdentifiers.flatMap {
                NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0)
            }
            let email: String?
            if let executable = AgentCodexServer.executable(apps: apps, home: home) {
                let env = AgentCodexServer.environment(for: executable, searchPath: nil)
                email = AgentCodexServer.readAccountEmail(executable, environment: env)
            } else {
                email = nil
            }
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.codexAccountLookupInFlight = false
                guard self.readerSession == session else { return }
                if self.codexAccountEmail != email {
                    self.codexAccountEmail = email
                    self.schedulePublish()
                }
            }
        }
    }

    /// The stored state a snapshot is made from, compared across a tick.
    private struct Inputs: Equatable {
        let records: Int
        let turns: [String: AgentLiveSession]
        let limits: [AgentProvider: AgentLimits]
        let codexPlan: String?
        let codexAccountEmail: String?
        let claudePlan: AgentPlan?
        let claudeOrganization: String?
        let claudeApp: [AgentClaudeAppUsage.Sample]
    }

    /// Runs on `queue`.
    private var inputs: Inputs {
        Inputs(records: store.records.count, turns: store.turns, limits: store.limits, codexPlan: store.codexPlan,
               codexAccountEmail: codexAccountEmail, claudePlan: claudePlan,
               claudeOrganization: claudeOrganization, claudeApp: claudeAppSamples)
    }

    /// Runs on `queue` and hands the finished snapshot to the main thread.
    private func publish() {
        let session = readerSession
        guard session >= 0 else { return }
        var plans: [AgentProvider: AgentPlan] = [:]
        if let claudePlan { plans[.claude] = claudePlan }
        if let codex = AgentPlans.codex(planType: store.codexPlan) { plans[.codex] = codex }
        if let antigravityPlan { plans[.antigravity] = antigravityPlan }
        var next = store.snapshot(plans: plans, providers: enabled, now: Date())
        next.accountLimits = store.accountLimits.filter { enabled.contains($0.value.provider) }
        if let email = codexAccountEmail {
            if var codexLimits = next.limits[.codex],
               codexLimits.accountLabel == nil || codexLimits.accountLabel == "Codex (Default)" {
                codexLimits.accountLabel = email
                next.limits[.codex] = codexLimits
            }
            if var defaultCodex = next.accountLimits["default:codex"],
               defaultCodex.accountLabel == nil || defaultCodex.accountLabel == "Codex (Default)" {
                defaultCodex.accountLabel = email
                next.accountLimits["default:codex"] = defaultCodex
            }
        }
        // Transcripts remain a source of historical counters, never a live
        // signal for Antigravity. T3 multi-instance live runs for any enabled
        // provider merge cleanly alongside file-log turns.
        next.live.removeAll { $0.provider == .antigravity }
        let existingIDs = Set(next.live.map(\.id))
        for session in antigravityLive where enabled.contains(session.provider) && !existingIDs.contains(session.id) {
            next.live.append(session)
            next.seen.insert(session.provider)
        }
        for (_, limits) in next.accountLimits {
            next.seen.insert(limits.provider)
        }
        next.live.sort { $0.started < $1.started }
        var reminderSettings = AgentWeeklyReminderSettings.current()
        reminderSettings.enabled = reminderSettings.enabled && NotchAgentSupport.isEnabled()
        let previousHistory = weeklyReminders.data
        let allAccounts = AgentAccountRegistry.accounts()
        let configuredAccounts = allAccounts.filter(\.enabled)
        var reminderLimits = next.limits
        var reminderAccounts = next.accountLimits
        for provider in [AgentProvider.codex, .claude] {
            let id = "default:\(provider.rawValue)"
            if allAccounts.contains(where: { $0.id == id }), reminderLimits[provider]?.accountID == nil {
                reminderLimits[provider]?.accountID = id
            }
        }
        func usesCodexAPI(_ base: URL) -> Bool {
            let url = base.appending(path: "auth.json")
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 1 << 20,
                  let data = try? Data(contentsOf: url) else { return false }
            return AgentQuotaBilling.codexAuthentication(data) == .api
        }
        if usesCodexAPI(home.appending(path: ".codex")) { reminderLimits[.codex]?.billing = .api }
        for account in configuredAccounts where account.provider == .codex && !account.sourcePath.isEmpty {
            if usesCodexAPI(account.expandedURL) { reminderAccounts[account.id]?.billing = .api }
        }
        let reminders = weeklyReminders.update(limits: reminderLimits, accounts: reminderAccounts,
            providers: enabled, enabledAccounts: Set(configuredAccounts.map(\.id)),
            settings: reminderSettings, now: next.now)
        next.weeklyReminders = reminders.pending
        if weeklyReminders.data != previousHistory {
            UserDefaults.standard.set(weeklyReminders.data, forKey: AgentWeeklyReminders.historyKey)
        }
        for reminder in reminders.notifications { report(.weeklyReminder(reminder)) }
        published = next
        checkBudget(next)
        let checked = enabled.contains(.claude) ? claudeAppSamples.last(where: {
            claudeOrganization == nil || $0.organization == nil || $0.organization == claudeOrganization
        })?.date : nil
        let listed = AgentPricing.list.updated
        let prices = listed == AgentPriceList.empty.updated ? nil : listed
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running, self.session == session else { return }
            if self.claudeAppChecked != checked { self.claudeAppChecked = checked }
            if self.pricesUpdated != prices { self.pricesUpdated = prices }
            if self.snapshot != next { self.snapshot = next }
        }
    }

    // MARK: Alerts

    /// Filters by the person's choices on the main thread, where they live.
    private func report(_ event: AgentUsageEvent) {
        let session = readerSession
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running, self.session == session else { return }
            switch event {
            case .finished(let provider, let duration, _, _, _):
                guard self.providers.contains(provider), let minimum = NotchAgentSupport.finishMinimum(),
                      duration >= minimum else { return }
            case .limitWarning(let provider, _), .limitReset(let provider, _):
                guard self.providers.contains(provider), NotchAgentSupport.limitThreshold() != nil else { return }
            case .weeklyReminder(let reminder):
                let settings = AgentWeeklyReminderSettings.current()
                guard self.providers.contains(reminder.provider), settings.enabled, settings.general else { return }
            case .budgetReached:
                guard NotchAgentSupport.dailyBudget() != nil else { return }
            }
            self.events.send(event)
        }
    }

    /// Runs on `queue` whenever limits may have changed.
    private func checkLimits() {
        guard store.reportsTransitions else { return }
        let threshold = NotchAgentSupport.limitThreshold() ?? NotchAgentSupport.defaultLimitThreshold
        for event in limitNotifications.update(limits: store.limits, accounts: store.accountLimits,
                                               threshold: threshold) {
            report(event)
        }
    }

    /// A warned window that renews brings its agent back: worth a word.
    private func reportRenewals(now: Date) {
        for event in limitNotifications.renewals(now: now) { report(event) }
    }

    private func checkBudget(_ snapshot: AgentUsageSnapshot) {
        guard store.reportsTransitions, let budget = NotchAgentSupport.dailyBudget() else { return }
        let today = Calendar.autoupdatingCurrent.startOfDay(for: snapshot.now)
        let spent = snapshot.usage(.today).total.cost
        guard spent >= budget, budgetDay != today else { return }
        budgetDay = today
        report(.budgetReached(spent: spent, budget: budget))
    }

    // MARK: Plans and limits

    /// The plan comes from the account profile Claude Code caches; nothing
    /// else in that file is kept.
    private func readClaudePlan() {
        guard enabled.contains(.claude) else { return }
        let url = home.appending(path: ".claude.json")
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard modified != claudeProfileModified else { return }
        claudeProfileModified = modified
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let account = json["oauthAccount"] as? [String: Any] else {
            claudePlan = nil
            claudeOrganization = nil
            return
        }
        claudeOrganization = account["organizationUuid"] as? String
        claudePlan = AgentPlans.claude(organizationType: account["organizationType"] as? String,
                                       rateLimitTier: account["organizationRateLimitTier"] as? String
                                        ?? account["userRateLimitTier"] as? String)
    }

    /// Reads the limits the Claude app saved when the file changes, and
    /// places them at `now` on every call, since a session ages out between
    /// saves. Runs on `queue`.
    private func readClaudeApp(now: Date) {
        guard enabled.contains(.claude) else {
            if store.limits[.claude]?.source == .claudeApp { store.clearLimits(.claude) }
            claudeAppModified = nil
            claudeAppSamples = []
            return
        }
        let url = AgentClaudeAppUsage.historyURL(home: home)
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if modified != claudeAppModified {
            claudeAppModified = modified
            claudeAppSamples = modified == nil ? []
                : (try? Data(contentsOf: url)).flatMap(AgentClaudeAppUsage.samples) ?? []
        }
        // Claude Code's own first request can place the session's start.
        let start = AgentClaudeAppUsage.sessionStart(store.records, samples: claudeAppSamples,
                                                     organization: claudeOrganization)
        if let limits = AgentClaudeAppUsage.limits(from: claudeAppSamples, now: now, sessionStart: start,
                                                   organization: claudeOrganization) {
            store.setLimits(limits)
        } else if store.limits[.claude]?.source == .claudeApp {
            store.clearLimits(.claude)
        }
    }

    // MARK: Prices

    /// The newer of the list inside the app and the last one downloaded.
    /// Runs on `queue`.
    private func loadPrices() {
        if shippedPrices == nil { shippedPrices = AgentPriceSource.bundled() }
        let cached = AgentPriceSource.cached()
        AgentPricing.install(AgentPriceList.newer(shippedPrices, cached?.list) ?? .empty)
        let saved = cached?.saved ?? .distantPast
        let session = readerSession
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running, self.session == session else { return }
            self.pricesSaved = saved
            self.syncPrices()
        }
    }

    /// Looks for a newer price list at most once a day, and again a few hours
    /// after a failure. The last good list stays in use meanwhile.
    private func syncPrices() {
        guard running, NotchAgentSupport.updatesPrices(), !pricesInFlight, let saved = pricesSaved else { return }
        let now = Date()
        let wait = pricesFailed ? AgentPriceSource.retryInterval : AgentPriceSource.refreshInterval
        guard now.timeIntervalSince(saved) >= AgentPriceSource.refreshInterval,
              now.timeIntervalSince(pricesAttempted) >= wait else { return }
        pricesInFlight = true
        pricesAttempted = now
        let session = self.session
        AgentPriceSource.download { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.session == session else { return }
                self.pricesInFlight = false
                guard let result else {
                    self.pricesFailed = true
                    return
                }
                let (data, list) = result
                self.pricesFailed = false
                self.pricesSaved = Date()
                self.queue.async {
                    AgentPriceSource.save(data)
                    guard self.readerSession == session,
                          AgentPricing.install(AgentPriceList.newer(self.shippedPrices, list) ?? list) else { return }
                    self.store.reprice()
                    self.publish()
                }
            }
        }
    }
}
