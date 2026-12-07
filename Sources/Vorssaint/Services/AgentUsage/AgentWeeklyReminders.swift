// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import CryptoKit

struct AgentWeeklyReminderSettings: Equatable {
    var enabled = true
    var persistent = true
    var general = true
    var earlyHours = 24.0
    var lateHours = 12.0
    var earlyPercent = 40.0
    var latePercent = 20.0

    static func current(in defaults: UserDefaults = .standard) -> Self {
        func flag(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
        func number(_ key: String, fallback: Double, range: ClosedRange<Double>) -> Double {
            guard let value = defaults.object(forKey: key) as? Double, value.isFinite else { return fallback }
            return min(range.upperBound, max(range.lowerBound, value))
        }
        let earlyHours = number(DefaultsKey.notchAgentsWeeklyEarlyHours, fallback: 24, range: 2...72)
        let earlyPercent = number(DefaultsKey.notchAgentsWeeklyEarlyPercent, fallback: 40, range: 5...95)
        return Self(enabled: flag(DefaultsKey.notchAgentsWeeklyReminders),
                    persistent: flag(DefaultsKey.notchAgentsWeeklyPersistent),
                    general: flag(DefaultsKey.notchAgentsWeeklyGeneral), earlyHours: earlyHours,
                    lateHours: number(DefaultsKey.notchAgentsWeeklyLateHours, fallback: 12, range: 0...(earlyHours - 1)),
                    earlyPercent: earlyPercent,
                    latePercent: number(DefaultsKey.notchAgentsWeeklyLatePercent, fallback: 20, range: 1...earlyPercent))
    }
}

struct AgentWeeklyReminder: Equatable, Identifiable {
    enum Stage: String { case early, late, general }
    let id: String
    let provider: AgentProvider
    let accountID: String?
    let accountLabel: String?
    let window: AgentLimitWindow
    let stage: Stage

    var compactText: String { "\(provider.displayName) · \(AgentFormat.percent(window.remainingFraction)) unused" }
    var title: String { "\(provider.displayName) weekly allowance resets soon" }
    func message(now: Date) -> String {
        let time = AgentFormat.duration(max(0, (window.resetsAt ?? now).timeIntervalSince(now)), locale: .autoupdatingCurrent, units: 2)
        let scope = window.scope.map { " for \($0)" } ?? ""
        return "Last reported: \(AgentFormat.percent(window.remainingFraction)) of your weekly allowance\(scope) is unused. It resets in \(time). Use your remaining allowance wisely before it resets."
    }
}

/// Confined to the usage queue. Acknowledgements and one-shot notifications
/// survive relaunch, but never survive the window's actual reset.
struct AgentWeeklyReminders {
    static let historyKey = "notchAgentsWeeklyReminderHistory"
    private var completed: [String: TimeInterval]

    init(data: Data? = nil) {
        completed = data.flatMap { $0.count <= 1 << 20 ? try? JSONDecoder().decode([String: TimeInterval].self, from: $0) : nil } ?? [:]
    }
    var data: Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(completed)
    }

    mutating func acknowledge(_ reminder: AgentWeeklyReminder) {
        guard let reset = reminder.window.resetsAt else { return }
        completed[reminder.id] = reset.timeIntervalSince1970
    }

    mutating func update(limits: [AgentProvider: AgentLimits], accounts: [String: AgentLimits],
                         providers: Set<AgentProvider>, enabledAccounts: Set<String>,
                         settings: AgentWeeklyReminderSettings, now: Date) -> (pending: [AgentWeeklyReminder], notifications: [AgentWeeklyReminder]) {
        completed = completed.filter { $0.value.isFinite && $0.value > now.timeIntervalSince1970 }
        guard settings.enabled else { return ([], []) }
        var readings: [String: AgentLimits] = [:]
        let accountProviders = Set(accounts.values.filter {
            $0.accountID.map(enabledAccounts.contains) ?? false
        }.map(\.provider))
        for reading in Array(limits.values) + Array(accounts.values) {
            guard providers.contains(reading.provider), reading.billing == .subscription || reading.source == .claudeApp,
                  reading.billing != .api, reading.observedAt <= now.addingTimeInterval(60),
                  now.timeIntervalSince(reading.observedAt) <= 24 * 3600 else { continue }
            if let id = reading.accountID {
                guard enabledAccounts.contains(id) else { continue }
            } else if accountProviders.contains(reading.provider) { continue }
            let key = "\(reading.provider.rawValue):\(reading.accountID ?? "default")"
            if readings[key].map({ $0.observedAt > reading.observedAt }) != true { readings[key] = reading }
        }
        var pending: [AgentWeeklyReminder] = []
        var notifications: [AgentWeeklyReminder] = []
        for reading in readings.values {
            for window in reading.windows {
                guard window.kind == .weekly, !window.disabled, window.usedPercent.isFinite,
                      (0...100).contains(window.usedPercent), let reset = window.resetsAt,
                      reset > now, reset.timeIntervalSince(now) <= settings.earlyHours * 3600 else { continue }
                let remaining = 100 - window.usedPercent
                let stage: AgentWeeklyReminder.Stage
                if settings.persistent, settings.lateHours > 0, reset.timeIntervalSince(now) <= settings.lateHours * 3600,
                   remaining > settings.latePercent { stage = .late }
                else if settings.persistent, remaining >= settings.earlyPercent { stage = .early }
                else if settings.general, remaining > settings.latePercent { stage = .general }
                else { continue }
                // No account email is written to the history key.
                let identity = [reading.provider.rawValue, reading.accountID ?? "default", reading.accountLabel ?? "",
                                window.id, window.scope ?? ""].joined(separator: "\n")
                let hash = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
                let id = "\(hash):\(Int(reset.timeIntervalSince1970.rounded())):\(stage.rawValue)"
                guard completed[id] == nil else { continue }
                if stage == .general {
                    let cycle = "\(hash):\(Int(reset.timeIntervalSince1970.rounded())):"
                    if completed[cycle + "early"] != nil || completed[cycle + "late"] != nil { continue }
                }
                let reminder = AgentWeeklyReminder(id: id, provider: reading.provider, accountID: reading.accountID,
                                                   accountLabel: reading.accountLabel, window: window, stage: stage)
                if stage == .general {
                    notifications.append(reminder)
                    acknowledge(reminder)
                } else { pending.append(reminder) }
            }
        }
        func ordered(_ a: AgentWeeklyReminder, _ b: AgentWeeklyReminder) -> Bool {
            let left = a.window.resetsAt ?? .distantFuture, right = b.window.resetsAt ?? .distantFuture
            return left != right ? left < right : a.id < b.id
        }
        return (pending.sorted(by: ordered), notifications.sorted(by: ordered))
    }
}
