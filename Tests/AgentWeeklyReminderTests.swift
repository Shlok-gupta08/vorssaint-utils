// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

enum AgentWeeklyReminderTests {
    static func run(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        func reading(_ remaining: Double, hours: Double = 24, account: String? = nil,
                     billing: AgentQuotaBilling = .subscription, source: AgentLimits.Source = .account,
                     observed: Date? = nil, disabled: Bool = false, kind: AgentLimitWindow.Kind = .weekly) -> AgentLimits {
            AgentLimits(provider: .codex, windows: [AgentLimitWindow(id: "weekly", kind: kind, minutes: 10_080,
                scope: nil, usedPercent: 100 - remaining, resetsAt: now.addingTimeInterval(hours * 3600), disabled: disabled)],
                observedAt: observed ?? now, source: source, accountID: account, billing: billing)
        }
        func update(_ engine: inout AgentWeeklyReminders, _ value: AgentLimits,
                    settings: AgentWeeklyReminderSettings = .init(), at date: Date? = nil) -> (pending: [AgentWeeklyReminder], notifications: [AgentWeeklyReminder]) {
            engine.update(limits: [.codex: value], accounts: [:], providers: [.codex],
                          enabledAccounts: ["personal", "work"], settings: settings, now: date ?? now)
        }
        func fresh(_ value: AgentLimits, settings: AgentWeeklyReminderSettings = .init()) -> (pending: [AgentWeeklyReminder], notifications: [AgentWeeklyReminder]) {
            var engine = AgentWeeklyReminders()
            return update(&engine, value, settings: settings)
        }
        suite.expect(fresh(reading(40)).pending.first?.stage == .early, "40% at exactly 24h starts the persistent first alert")
        suite.expect(fresh(reading(39.9)).notifications.count == 1, "less than 40% but more than 20% gets a general notification")
        suite.expect(fresh(reading(20)).notifications.isEmpty && fresh(reading(20)).pending.isEmpty, "exactly 20% never gets the default general alert")
        suite.expect(fresh(reading(80, hours: 24.001)).pending.isEmpty, "no alert before the first time window")
        suite.expect(fresh(reading(20.01, hours: 12)).pending.first?.stage == .late, "more than 20% at exactly 12h starts the follow-up")
        suite.expect(fresh(reading(20, hours: 12)).pending.isEmpty, "the follow-up threshold is strictly greater than 20%")
        suite.expect(fresh(reading(40, hours: 12)).pending.map(\.stage) == [.late], "arriving within 12h emits one follow-up rather than two simultaneous alerts")
        suite.expect(fresh(reading(30, hours: 12.001)).notifications.count == 1, "a follow-up does not trigger early")

        var engine = AgentWeeklyReminders()
        let weekly = reading(60)
        let first = update(&engine, weekly).pending[0]
        suite.expect(update(&engine, weekly).pending == [first], "a live reminder stays pending across polling until acknowledged")
        engine.acknowledge(first)
        suite.expect(update(&engine, weekly).pending.isEmpty, "OK acknowledges this stage")
        var restarted = AgentWeeklyReminders(data: engine.data)
        suite.expect(update(&restarted, weekly).pending.isEmpty, "acknowledgement survives relaunch")
        let later = update(&restarted, weekly, at: now.addingTimeInterval(12 * 3600))
        suite.expect(later.pending.first?.stage == .late, "time alone triggers the follow-up after acknowledging the first alert")
        if let late = later.pending.first { restarted.acknowledge(late) }
        suite.expect(update(&restarted, weekly, at: now.addingTimeInterval(13 * 3600)).pending.isEmpty, "the second acknowledgement also persists for this reset")
        suite.expect(update(&restarted, reading(60, hours: 24 + 168), at: now.addingTimeInterval(168 * 3600)).pending.isEmpty,
                     "stale readings do not become next week's quota")
        let newNow = now.addingTimeInterval(168 * 3600)
        var newWeek = reading(60, hours: 24 + 168, observed: newNow)
        suite.expect(update(&restarted, newWeek, at: newNow).pending.count == 1, "a new weekly reset can alert again")
        newWeek.accountLabel = "different-account@example.test"
        suite.expect(update(&restarted, newWeek, at: newNow).pending.count == 1, "another login in the same profile has its own reminder identity")

        var regular = AgentWeeklyReminders()
        suite.expect(update(&regular, reading(30)).notifications.count == 1 && update(&regular, reading(30)).notifications.isEmpty,
                     "the general notification fires once per account and reset")
        var regularRestarted = AgentWeeklyReminders(data: regular.data)
        suite.expect(update(&regularRestarted, reading(30)).notifications.isEmpty, "normal notifications do not repeat after relaunch")
        suite.expect(update(&regularRestarted, reading(30), at: now.addingTimeInterval(12 * 3600)).pending.count == 1,
                     "a general reminder does not suppress the later persistent stage")
        suite.expect(update(&engine, reading(30)).notifications.isEmpty, "a normal notification does not follow an acknowledged higher-threshold alert in the same cycle")

        for excluded in [reading(60, billing: .api), reading(60, billing: .unknown, source: .sessionLog),
                         reading(60, hours: 0), reading(60, hours: -1), reading(60, disabled: true),
                         reading(60, kind: .session), reading(60, observed: now.addingTimeInterval(-86_401)),
                         reading(60, observed: now.addingTimeInterval(61)), reading(-1), reading(101), reading(.nan)] {
            let result = fresh(excluded)
            suite.expect(result.pending.isEmpty && result.notifications.isEmpty, "API, unverified, invalid, stale, expired and nonweekly data never alert")
        }
        suite.expect(fresh(reading(60, billing: .unknown, source: .claudeApp)).pending.count == 1,
                     "Claude app history is an explicitly known subscription quota source")
        suite.expect(fresh(reading(60, billing: .api, source: .claudeApp)).pending.isEmpty, "explicit API billing always wins")
        var unknownReset = reading(60)
        unknownReset.windows = [AgentLimitWindow(id: "weekly", kind: .weekly, minutes: 10_080, scope: nil, usedPercent: 40, resetsAt: nil)]
        suite.expect(fresh(unknownReset).pending.isEmpty, "missing reset time is never guessed")
        suite.expect(AgentQuotaBilling.plan("api") == .api && AgentQuotaBilling.plan("plus") == .subscription
                     && AgentQuotaBilling.plan(nil) == .unknown, "API and known subscription plans remain distinct")

        suite.expect(AgentQuotaBilling.codexAuthentication(Data(#"{"auth_mode":"apikey","OPENAI_API_KEY":"fixture"}"#.utf8)) == .api,
                     "switching a local account to API authentication excludes even older subscription readings")
        suite.expect(AgentQuotaBilling.codexAuthentication(Data(#"{"auth_mode":"chatgpt","OPENAI_API_KEY":"fixture"}"#.utf8)) == .subscription,
                     "an explicit subscription login takes precedence over an unused key field")
        suite.expect(AgentQuotaBilling.codexAuthentication(Data("{}".utf8)) == .unknown, "missing auth evidence never invents a billing mode")
        var custom = AgentWeeklyReminderSettings()
        custom.earlyHours = 48; custom.lateHours = 6; custom.earlyPercent = 70; custom.latePercent = 30
        suite.expect(fresh(reading(70, hours: 48), settings: custom).pending.first?.stage == .early,
                     "custom time and percentage boundaries are applied")
        suite.expect(fresh(reading(31, hours: 6), settings: custom).pending.first?.stage == .late,
                     "custom follow-up thresholds are applied")
        var oneReminder = AgentWeeklyReminders()
        var noFollowUp = AgentWeeklyReminderSettings()
        noFollowUp.lateHours = 0
        let initial = update(&oneReminder, weekly, settings: noFollowUp).pending[0]
        oneReminder.acknowledge(initial)
        suite.expect(update(&oneReminder, weekly, settings: noFollowUp, at: now.addingTimeInterval(18 * 3600)).pending.isEmpty,
                     "None disables the later reminder after acknowledging the first alert")
        suite.expect(fresh(reading(60, hours: 6), settings: noFollowUp).pending.first?.stage == .early,
                     "None still permits the initial alert when the app first sees an imminent reset")
        suite.expect(fresh(reading(30, hours: 6), settings: noFollowUp).notifications.count == 1,
                     "None preserves general notifications for allowances below the early threshold")
        custom.enabled = false
        suite.expect(fresh(reading(90), settings: custom).pending.isEmpty, "master toggle clears persistent reminders")
        custom = .init(); custom.persistent = false
        suite.expect(fresh(reading(90), settings: custom).pending.isEmpty && fresh(reading(90), settings: custom).notifications.count == 1,
                     "persistent alerts can be disabled while keeping general notifications")
        custom.general = false
        suite.expect(fresh(reading(90), settings: custom).notifications.isEmpty, "both presentation types can be disabled")
        var multi = AgentWeeklyReminders()
        let personal = reading(60, account: "personal"), work = reading(50, account: "work")
        let result = multi.update(limits: [.codex: reading(70)], accounts: ["personal": personal, "work": work],
                                  providers: [.codex], enabledAccounts: ["personal", "work"], settings: .init(), now: now)
        suite.expect(result.pending.count == 2 && Set(result.pending.compactMap(\.accountID)) == ["personal", "work"],
                     "accounts remain separate and aggregate copies cannot create duplicate reminders")
        if let item = result.pending.first { multi.acknowledge(item) }
        suite.expect(multi.update(limits: [:], accounts: ["personal": personal, "work": work], providers: [.codex],
                                 enabledAccounts: [], settings: .init(), now: now).pending.isEmpty,
                     "disabled accounts never create reminders")
        suite.expect(multi.update(limits: [.codex: reading(60)], accounts: [:], providers: [],
                                 enabledAccounts: [], settings: .init(), now: now).pending.isEmpty, "disabled providers never alert")
        suite.expect(multi.update(limits: [.codex: reading(60)], accounts: ["work": work], providers: [.codex],
                                 enabledAccounts: [], settings: .init(), now: now).pending.count == 1,
                     "disabled account copies cannot hide a valid account-independent reading")
        var snapshot = AgentUsageSnapshot()
        snapshot.weeklyReminders = [first]
        suite.expect(snapshot.live.isEmpty && snapshot.activityProviders == [.codex], "a reminder remains a live island activity when no agent is running")
        suite.expect(NotchAgentSupport.stripReading(snapshot, readout: .elapsed, display: .used, now: now).contains("Codex"),
                     "the compact reminder explicitly names its provider independently of usage display mode")
        suite.expect(first.message(now: now).contains("weekly") && first.title.contains("Codex"), "expanded alerts name the provider and explain the weekly reset")

        let name = "com.vorssaint.tests.weekly.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        suite.expect(AgentWeeklyReminderSettings.current(in: defaults) == .init(), "requested defaults are enabled on a fresh installation")
        defaults.set(0, forKey: DefaultsKey.notchAgentsWeeklyLateHours)
        suite.expect(AgentWeeklyReminderSettings.current(in: defaults).lateHours == 0,
                     "None persists as a zero follow-up duration across relaunch")
        defaults.set(Double.nan, forKey: DefaultsKey.notchAgentsWeeklyEarlyHours)
        defaults.set(200, forKey: DefaultsKey.notchAgentsWeeklyLateHours)
        defaults.set(-20, forKey: DefaultsKey.notchAgentsWeeklyEarlyPercent)
        defaults.set(200, forKey: DefaultsKey.notchAgentsWeeklyLatePercent)
        let settings = AgentWeeklyReminderSettings.current(in: defaults)
        suite.expect(settings.earlyHours == 24 && settings.lateHours == 23 && settings.earlyPercent == 5 && settings.latePercent == 5,
                     "invalid preferences are bounded without allowing the follow-up after the first reminder")
    }
}
