// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import ApplicationServices
import Combine
import IOKit.ps
import SwiftUI

struct NotchNotice: Equatable {
    let event: NotchEvent
    let title: String
    let detail: String
    let symbol: String
    var level: Double? = nil
    var notification: NotchNotificationContent? = nil
    var notificationID: UUID? = nil
    /// The agent an AI notice is about, which tints its mark.
    var agent: AgentProvider? = nil
    /// The Focus state a Focus On/Off pill represents, which tints its mark and status.
    var focusState: NotchFocusState? = nil
    /// A banner that replaces one still on screen keeps at least its width,
    /// so a burst of messages does not resize the island with each one.
    var minimumWingWidth: CGFloat = 0

    /// These key-driven meters unfold below a physical camera. Floating
    /// capsules keep their existing compact, end-to-end level animation.
    var isLevelFeedback: Bool {
        level != nil && (event == .volume || event == .brightness || event == .keyboardLight)
    }

    var preferredWingWidth: CGFloat {
        if let notification { return max(minimumWingWidth, NotchNotificationBannerLayout.wing(for: notification)) }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let leading = ((level == nil ? title : detail) as NSString).size(withAttributes: [.font: font]).width
        let trailing = level == nil ? (detail as NSString).size(withAttributes: [.font: font]).width : 0
        // Reserve enough for the widest percentage without giving the short
        // label the same oversized wing used by text notices.
        if level != nil, event != .accessory { return 80 }
        // Long accessory names still use bounded truncation.
        let maximum: CGFloat = event == .accessory && level == nil ? 160 : 240
        return min(maximum, max(88, ceil(max(leading + 18 + 8, trailing)) + 16 + additionalOuterPadding + cameraGap))
    }

    /// A little extra clearance for the charging icon and percentage at
    /// the curved outside edges, without widening other notice types.
    var additionalOuterPadding: CGFloat { event == .battery ? 4 : 0 }

    /// Two lines of text sit at the island's two ends, each as far from its
    /// curved edge, so a short one leaves its spare room beside the camera
    /// rather than at one end. Levels and banners keep their own layout.
    var readsFromEnds: Bool { level == nil && notification == nil }

    /// Room text keeps from the camera; battery labels need breathing room
    /// at both the curved edge and the camera.
    var cameraGap: CGFloat { event == .battery ? 16 : readsFromEnds ? 6 : 0 }

    var accessibilityText: String {
        notification?.accessibilityText ?? [title, detail].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    func previewContentHeight(width: CGFloat) -> CGFloat {
        guard let notification else { return 0 }
        return NotchNotificationPreviewLayout.contentHeight(for: notification, width: width)
    }
}

/// Owns presentation only. Clipboard, files, captures, audio and metrics keep
/// their original owners, gates and privacy rules.
final class NotchService: ObservableObject {
    static let shared = NotchService()
    static let fullscreenVisibilityDidChange = Notification.Name("NotchFullscreenVisibilityDidChange")

    @Published private(set) var geometry = NotchGeometry(
        screen: CGRect(x: 0, y: 0, width: 1440, height: 900), safeAreaTop: 0, cameraWidth: 0)
    private(set) var expandedViewLayout: NotchExpandedViewLayout?
    var expandedViewGeometry: NotchGeometry { expandedViewLayout?.geometry ?? expandedGeometry }
    var expandedViewSize: CGSize { expandedViewLayout?.size ?? expandedSize }
    var expandedViewContentSize: CGSize { expandedViewLayout?.contentSize ?? contentSize }
    @Published private(set) var expanded = false {
        didSet { if oldValue && !expanded { accountPrivacyGeneration &+= 1 } }
    }
    @Published private(set) var accountPrivacyGeneration = 0
    @Published private(set) var hidingExpandedForHover = false
    private var completesHiddenHoverCollapse = false
    private var expandedDeckPrimaryActivity: NotchCompactActivity?
    @Published private(set) var expandedPillActivity: NotchCompactActivity?
    @Published private(set) var showingCall = false
    @Published private(set) var dictationPhase: DictationPhase = .idle
    var showsDictation: Bool { dictationPhase.presentsIsland && AppFeature.dictation.isAvailable }
    @Published private(set) var peeking = false
    @Published private(set) var dragPlaceholder = false
    @Published private(set) var choosingFileDropDestination = false
    @Published private(set) var targetsMediaDrop = false
    @Published private(set) var selectedMetric: MetricDetailKind?
    @Published private(set) var captureControls: ScreenCaptureSelectionOptions?
    @Published private(set) var captureControlsCollapsed = false
    @Published private(set) var captureSelectionInProgress = false
    @Published var pinned = false
    @Published private(set) var selected: NotchModule = .controls
    @Published private(set) var showingAppPanel = false
    @Published private(set) var showingSections = false
    @Published private(set) var sectionQuery = ""
    @Published var highlightedSection: NotchModule? { didSet { revealHighlightedSection() } }
    /// The gallery's first visible row; the rows above it have stepped away.
    @Published private(set) var sectionRow = 0
    @Published private(set) var modules: [NotchModule] = []
    @Published private(set) var notice: NotchNotice?
    @Published private(set) var noticeExpanded = false
    /// A compact notice stays drawn while the island closes around it.
    @Published private(set) var departingNotice: NotchNotice?
    @Published private(set) var departingMusic: NotchCompactMusicSnapshot?
    /// The compact track on screen when a new song arrives, kept while the
    /// song's notice waits for playback to settle, so the notice rather than
    /// the strip is where the new song first appears.
    @Published private(set) var heldMusic: NotchCompactMusicSnapshot?
    @Published private(set) var isMusicPausedHolding = false
    private var musicPauseHoldWork: DispatchWorkItem?
    @Published private(set) var captureActions: AnyView?
    @Published private(set) var captureContent: AnyView?
    /// Bumped when Command-W asks the Scratchpad page to close its selected
    /// pad, so the confirmation stays in the page as it does in the floating pad.
    @Published private(set) var scratchpadCloseSerial = 0
    /// Find runs against the island's own text view, which the page holds;
    /// the key arrives here, so it is passed on the way Command-W already is.
    @Published private(set) var scratchpadFindSerial = 0
    private(set) var scratchpadFindAction = NSTextFinder.Action.showFindInterface
    /// The last ⌘1–⌘9 pressed on the Clipboard page, which the page turns
    /// into a paste of the entry at that place.
    @Published private(set) var clipboardPastePress: NotchClipboardPastePress?
    /// Whether the island panel holds the keyboard. Opened by hover, or left
    /// open while another app is active, it does not, and its shortcuts then
    /// reach the app in front instead.
    @Published private(set) var panelIsKey = false
    @Published private var captureContentHeight: CGFloat?
    /// Kept after closing, so the next Fan Control detail opens at its size.
    @Published private var fanDetailHeight: CGFloat?
    @Published private(set) var power = PowerReading()
    @Published private var musicDetailVisible = false

    private var windowHost: NotchWindowHost?
    private var panel: NotchPanel? { windowHost?.panel }
    private var captureControlsCancel: (() -> Void)?
    private var captureControlsSubscription: AnyCancellable?
    private var captureControlsWork: DispatchWorkItem?
    private var heldDrag = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var subscriptions = Set<AnyCancellable>()
    private var eventMonitors: [Any] = []
    private var screenEdgeClickMonitors: [Any] = []
    private var screenEdgePressArea: CGRect?
    private var captureControlsMonitors: [Any] = []
    private var hiddenHoverMonitors: [Any] = []
    private var hoverExitMonitors: [Any] = []
    private var hoverWork: DispatchWorkItem?
    private var noticeWork: DispatchWorkItem?
    private var weeklyReminderNotices: [AgentWeeklyReminder] = []
    private var weeklyReminderWork: DispatchWorkItem?
    private var departureWork: DispatchWorkItem?
    private var musicDepartureWork: DispatchWorkItem?
    private var presentedMusic: NotchCompactMusicSnapshot?
    private var trackWork: DispatchWorkItem?
    /// A new song with no strip song to keep in its place stays out of the
    /// closed island until its notice, as scheduleTrackNotice() explains.
    private var awaitsTrackNotice = false
    private var powerSource: CFRunLoopSource?
    private var powerSampler: PowerSampler?
    private var captureID: UUID?
    private var captureFallback: (() -> Void)?
    private var captureClose: (() -> Void)?
    private var captureHover: ((Bool) -> Void)?
    private var captureClosesOnCollapse = false
    private var inside = false
    private var hoverEmphasized = false
    private var activitySelection = NotchActivitySelection()
    private var activityPickerMenuOpen = false
    private var hoverState = NotchHoverState()
    private var openedByHover = false
    /// A click inside the open island, which may be what brings another app forward.
    private var clickedSinceOpening = false
    /// Whether the open detail was reached from inside the island, so Escape
    /// steps back to its page as the Back button does. A detail the island
    /// opened on, from the menu bar for instance, has nothing behind it and
    /// closes like the menu panel.
    private var detailHasPage = false
    /// What a page shows over its own content, such as the mixer's options or
    /// the month grid, and how to close it; Escape closes it before the page.
    private var pageLayers: [NotchModule: () -> Void] = [:]
    private var trackingMenu = false
    private var fileInteractionActive = false
    /// Decode the saved layout once per presentation update, rather than
    /// repeatedly while measuring headers and activity viewports.
    private var configuredQuickAccess = NotchQuickAccessConfiguration.current()
    private var keepsWorkingSurface: Bool {
        pinned || trackingMenu || NSApp.modalWindow != nil || panel?.attachedSheet != nil
            || NotchLyricsService.shared.isImporting
            // Like the lyrics chooser, these panels stand beside the island
            // instead of hanging from it; a click in them is not a click away.
            || (expanded && MediaWorkspaceView.panelModalActive)
            || (expanded && selected == .downloads && NotchDownloadService.shared.isChoosingFolder)
            || (expanded && selected == .scratchpad && ScratchpadService.shared.modalInteractionActive)
            || (expanded && !showingSections && selected == .calendar && Permissions.shared.keepsCalendarPrompt)
            || (expanded && !showingSections && selected == .files && fileInteractionActive)
            || CameraPreviewService.shared.keepsNotchPermissionPrompt
            || (expanded && !showingSections && selected == .captures && captureContent != nil)
            || (expanded && !showingSections && selected == .tools && (QuickLauncherService.shared.activeUtility != nil || QuickLauncherService.shared.isEditing))
    }
    private var running = false
    private var session = NotchSessionState()
    private var suspended: Bool { !session.canPresent }
    @Published private(set) var hiddenInFullscreen = false {
        didSet {
            guard hiddenInFullscreen != oldValue else { return }
            NotificationCenter.default.post(name: Self.fullscreenVisibilityDidChange, object: self,
                                            userInfo: ["hidden": hiddenInFullscreen])
        }
    }
    private var settingsSignature = ""
    private var gesture = NotchGestureSupport()
    private var sectionScroll = NotchSectionScroll()
    private var volumeBaseline: Double?
    private var muteBaseline: Bool?
    private var volumeDeviceUID: String?
    /// System uptime until which an output change counts as the island's own.
    private var ownVolumeAdjustmentUntil: TimeInterval = 0
    private var notchNeedsMonitor = false
    private var menuSpaceTimer: Timer?
    private var menuSpaceReading = false
    private var menuSpaceGeneration = 0
    private var menuBarMeasurements = NotchMenuBarMeasurements()
    private var screenRefreshWork: DispatchWorkItem?
    private var preferenceSyncWork: DispatchWorkItem?
    private let menuSpaceQueue = DispatchQueue(label: "com.vorssaint.notch-menu-space", qos: .utility)
    /// The display the island is on. The pointer choice keeps it there until
    /// the island rests, so a preference sync never moves an open island.
    private(set) var displayID: CGDirectDisplayID?
    private var followsPointer = false
    /// Every other display shows a copy of the closed island.
    private var showsOnAllDisplays = false
    /// Retained for the title-transition clock; floating music capsules now
    /// keep the song title visible for the complete activity.
    @Published private(set) var capsuleMusicTitleShown = false
    /// Side pills can be widened in place without taking the central slot.
    /// This is intentionally session state: live activities disappear and a
    /// stale layout should not be restored for unrelated work tomorrow.
    @Published private(set) var widenedPillActivities = Set<NotchCompactActivity>()
    @Published private(set) var pillActivitySides: [NotchCompactActivity: NotchPillSide] = [:]
    private var musicTitleWork: DispatchWorkItem?
    private var pillHoverWork: DispatchWorkItem?
    private var hoveredPillActivity: NotchCompactActivity?
    private static let musicTitleDuration: TimeInterval = 4
    private var mirrors: [CGDirectDisplayID: NotchMirror] = [:]
    private var mirrorNotificationHoverWork: [CGDirectDisplayID: DispatchWorkItem] = [:]
    private var mirrorHoldsNotification: Bool {
        mirrors.values.contains { $0.model.pointerInside && $0.model.notice?.notification != nil }
    }
#if VORSSAINT_DEVELOPMENT
    private var probingConnectedDisplays = false
#endif
    private struct MirrorMenuReading {
        let geometry: NotchGeometry
        let pid: pid_t
        let room: CGFloat?
        let date: Date
    }
    private var mirrorMenuReadings: [CGDirectDisplayID: MirrorMenuReading] = [:]
    private var mirrorMenuTimer: Timer?
    private var pendingMirrorMenuReads: Set<CGDirectDisplayID> = []
    /// Displays showing a full-screen Space, read as Spaces change.
    private var fullscreenDisplays: Set<CGDirectDisplayID> = []
    private var pointerMonitors: [Any] = []
    private var pointerFollowWork: DispatchWorkItem?
    private var dictationRouteGeneration = UUID()
    /// How long the pointer stays on another display before the island
    /// follows, so passing over a display edge does not move it.
    private static let pointerFollowDelay: TimeInterval = 0.2

    private init() {}

    private var userHiddenUntilHover: Bool {
        geometry.isNotched && UserDefaults.standard.bool(forKey: DefaultsKey.notchHideUntilHover)
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
    }

    private var automaticallyHiddenWithoutNotch: Bool {
        !geometry.isNotched && hiddenInFullscreen && NotchSupport.autoHidesWithoutNotch()
    }

    private var opensOnHover: Bool {
        hiddenAtRestInFullscreen || automaticallyHiddenWithoutNotch
            || UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
    }

    private var hiddenUntilHover: Bool {
        ((!hiddenInFullscreen && (userHiddenUntilHover || (automaticallyHiddenWithoutNotch && notice == nil)))
            || (hiddenInFullscreen && !geometry.isNotched && notice == nil))
            && !hasCallActivity && !expanded && !peeking && !dragPlaceholder && captureControls == nil && !showsDictation
    }

    /// A physical notch keeps a clickable black cutout in full screen. A
    /// simulated island has no hardware to cover, so it uses the invisible
    /// hover target instead.
    var fullscreenCompact: Bool {
        hiddenInFullscreen && geometry.isNotched && !hasCallActivity && !expanded && !peeking && !showsDictation
    }

    /// A simulated cutout covers no camera, so in full screen it stays out of
    /// the picture until hover, a shortcut or transient feedback reveals it.
    private var hiddenAtRestInFullscreen: Bool {
        hiddenInFullscreen && !geometry.isNotched && !hasCallActivity && !expanded && !peeking && notice == nil && !showsDictation
    }

    var isPlayerActive: Bool {
        guard NotchSupport.hidesMusicWhenPlayerActive() else { return false }
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return NotchMusicSupport.isPlayerActive(
            playback: NotchMusicService.shared.playback,
            selectedPID: NotchMusicService.shared.selectedSourcePID,
            frontPID: front.processIdentifier,
            frontBundle: front.bundleIdentifier
        )
    }

    /// A Mac without a battery has no charge to show, so a saved battery
    /// choice rests empty there; playing music still shows as before.
    var idleContent: NotchIdleContent {
        let content = NotchSupport.visibleIdleContent(isPlaying: !awaitsTrackNotice && NotchMusicService.shared.playback?.isPlaying == true, isHoldingPause: isMusicPausedHolding && NotchMusicService.shared.playback != nil, isPlayerActive: isPlayerActive)
        return content == .battery && !PowerSampler.hasInternalBattery ? .none : content
    }

    var hasTimerActivity: Bool {
        NotchTimerSupport.isEnabled() && NotchTimerService.shared.session.hasSession
    }

    var hasRecordingActivity: Bool {
        NotchSupport.routesRecordingLiveActivity() && NotchSystemRecordingService.shared.isActive(on: displayID)
    }

    var hasShelfActivity: Bool {
        NotchSupport.routesShelf() && ShelfService.shared.hasLiveActivity
    }

    var hasTeleprompterActivity: Bool {
        TeleprompterWordAligner.isEnabled()
            && (NotchTeleprompterService.shared.isPlaying || NotchTeleprompterService.shared.isPaused)
    }

    var hasWatchActivity: Bool {
        NotchWatchSupport.isEnabled() && NotchWatchService.shared.isActive
    }

    var hasDownloadActivity: Bool {
        NotchSupport.routes(.download)
            && NotchDownloadService.shared.items.contains { $0.active && !$0.completed }
    }

    var hasMusicActivity: Bool {
        NotchSupport.showsMusicActivity(isPlaying: NotchMusicService.shared.playback?.isPlaying == true, isHoldingPause: isMusicPausedHolding && NotchMusicService.shared.playback != nil, isPlayerActive: isPlayerActive)
    }

    var hasAgentActivity: Bool {
        !AgentUsageService.shared.snapshot.weeklyReminders.isEmpty
            || (NotchAgentSupport.showsLiveActivity() && !AgentUsageService.shared.snapshot.live.isEmpty)
    }

    var hasCalendarActivity: Bool {
        let calendar = NotchCalendarService.shared
        guard let countdown = calendar.countdown,
              countdown.ongoing ? NotchCalendarSupport.showsTimeLeft()
                : NotchCalendarSupport.showsCountdown(chosen: calendar.isChosen(countdown.event))
        else { return false }
        return countdown.isShown(at: Date())
    }

    var hasKeepAwakeActivity: Bool {
        NotchKeepAwakeSupport.showsActivity() && KeepAwakeManager.shared.isActive
    }

    var hasShortcutActivity: Bool { NotchShortcutsService.shared.primary != nil }

    var hasCallActivity: Bool { NotchCallSupport.isAvailable && NotchCallService.shared.primary != nil }

    private var liveActivitiesEnabledOnDisplay: Bool {
        guard let screen = NSScreen.screens.first(where: { $0.notchDisplayID == displayID }) else { return true }
        return NotchDisplayPreference.current(for: screen.notchPersistentID).liveActivities
    }

    private var copiesNeedMusic: Bool {
        showsOnAllDisplays && eligibleScreens.count > 1 && NotchSupport.watchesMusicActivity()
    }

    var compactActivity: NotchCompactActivity? {
        guard liveActivitiesEnabledOnDisplay else { return nil }
        return sharedCompactActivity
    }

    private var sharedCompactActivity: NotchCompactActivity? {
        // A new song waiting for its notice is not drawn yet.
        let available = awaitsTrackNotice ? compactActivities.filter { $0 != .music } : compactActivities
        if available.contains(.call) { return .call }
        let musicPlaying = NotchMusicService.shared.playback?.isPlaying == true
        if available.contains(.music), musicPlaying {
            return .music
        }
        if available.contains(.shortcuts) { return .shortcuts }
        return activitySelection.current(available: pillActivityOrder.filter { available.contains($0) })
    }

    var pillActivityOrder: [NotchCompactActivity] {
        let countdown = NotchCalendarService.shared.countdown
        let imminent = countdown.map { !$0.ongoing && (0...300).contains($0.event.start.timeIntervalSinceNow) } ?? false
        let finishing = NotchDownloadService.shared.items.contains { $0.active && !$0.completed && ($0.fraction ?? 0) >= 0.95 }
        return NotchPillActivityLayout.ordered(compactActivities, preferred: activitySelection.preferred,
            context: .init(musicPlaying: NotchMusicService.shared.playback?.isPlaying == true,
                           agentsActive: hasAgentActivity,
                           calendarImminent: imminent, downloadsFinishing: finishing))
    }

    var compactActivities: [NotchCompactActivity] {
        NotchSupport.compactActivities(timer: hasTimerActivity, recording: hasRecordingActivity,
                                      watch: hasWatchActivity, downloads: hasDownloadActivity,
                                      shelf: hasShelfActivity, agents: hasAgentActivity,
                                      calendar: hasCalendarActivity, music: hasMusicActivity,
                                      keepAwake: hasKeepAwakeActivity, call: hasCallActivity,
                                      shortcuts: hasShortcutActivity, teleprompter: hasTeleprompterActivity)
    }

    var showsCompactActivityPicker: Bool {
        !usesPillActivityDeck && !geometry.floats && (inside || activityPickerMenuOpen) && !hiddenInFullscreen && !hiddenUntilHover && !expanded && !peeking
            && !dragPlaceholder && notice == nil && captureControls == nil
            && compactActivities.count > 1
    }

    /// Every silhouette keeps independent activity surfaces. The hardware
    /// notch reserves its camera in the primary; satellites have no camera.
    var usesPillActivityDeck: Bool {
        (compactActivity != nil || (expanded && expandedPillActivity != nil))
            && !fullscreenCompact && !showsDictation
            && (!expanded || (expandedPillActivity != nil && !showingSections && !showingAppPanel && selectedMetric == nil))
            && !peeking && !dragPlaceholder && captureControls == nil
    }

    var pillDeckPrimaryActivity: NotchCompactActivity? {
        if expanded, let opened = expandedPillActivity, let anchor = expandedDeckPrimaryActivity,
           anchor == opened || compactActivities.contains(anchor) {
            return anchor
        }
        return compactActivity ?? (expanded ? expandedPillActivity : nil)
    }

    var activitySatelliteGeometry: NotchGeometry {
        geometry.floats ? geometry : NotchAttachedActivityLayout.satelliteGeometry(geometry)
    }

    var expandedActivityFrame: CGRect? {
        guard expanded, usesPillActivityDeck, let activity = expandedPillActivity,
              let primary = pillDeckPrimaryActivity else { return nil }
        let layout = NotchActivityDeckPresentation(primary: primary, primarySize: pillSize(for: primary),
            left: leftPillActivities.map { ($0, pillSize(for: $0)) },
            right: rightPillActivities.map { ($0, pillSize(for: $0)) })
        guard let item = layout.items.first(where: { $0.activity == activity }) else { return nil }
        return CGRect(x: item.x - item.size.width / 2, y: 0, width: item.size.width, height: item.size.height)
    }

    var expandedQuickAccess: NotchQuickAccessConfiguration {
        configuredQuickAccess
    }

    private var pillDeckCandidates: [NotchCompactActivity] {
        var result = Array(pillActivityOrder.prefix(NotchPillActivityLayout.maximumVisible))
        if expanded, let activity = expandedPillActivity, !result.contains(activity) {
            if result.count == NotchPillActivityLayout.maximumVisible { result.removeLast() }
            result.append(activity)
        }
        return result
    }

    private var pillAvailableWidth: CGFloat {
        let measured = NotchCapsuleLayout.availableWidth(geometry)
        return hasCallActivity && (hiddenInFullscreen || geometry.compactSideRoom == nil)
            ? min(geometry.screen.width - 24, max(380, measured)) : measured
    }

    var visiblePillActivities: [NotchCompactActivity] {
        let candidates = pillDeckCandidates
        guard let primary = pillDeckPrimaryActivity, candidates.contains(primary) else { return candidates }
        if expanded { return candidates }
        // A transient message may extend past the compact menu-bar budget,
        // just as an open page does. Keep side activities when the display
        // still has room for their independent surfaces.
        let available = notice == nil ? pillAvailableWidth : geometry.screen.width - 24
        var result = [primary]
        let primaryWidth = pillSize(for: primary).width
        var left: CGFloat = 0
        var right: CGFloat = 0
        for activity in candidates where activity != primary {
            let sideIndex = result.count - 1
            let width = pillSize(for: activity).width
            var nextLeft = left, nextRight = right
            if pillSide(for: activity, defaultIndex: sideIndex) == .left {
                nextLeft += (nextLeft > 0 ? NotchPillActivityLayout.spacing : 0) + width
            } else {
                nextRight += (nextRight > 0 ? NotchPillActivityLayout.spacing : 0) + width
            }
            let side = max(nextLeft, nextRight)
            let wanted = primaryWidth
                + (side > 0 ? (side + NotchPillActivityLayout.spacing) * 2 : 0)
            guard wanted <= available + 0.5 else { continue }
            result.append(activity)
            left = nextLeft; right = nextRight
        }
        return result
    }

    var leftPillActivities: [NotchCompactActivity] {
        let sides = visiblePillActivities.filter { $0 != pillDeckPrimaryActivity }
        return Array(sides.enumerated().compactMap {
            pillSide(for: $0.element, defaultIndex: $0.offset) == .left ? $0.element : nil
        }.reversed())
    }

    var rightPillActivities: [NotchCompactActivity] {
        visiblePillActivities.filter { $0 != pillDeckPrimaryActivity }.enumerated()
            .compactMap { pillSide(for: $0.element, defaultIndex: $0.offset) == .right ? $0.element : nil }
    }

    func pillSide(for activity: NotchCompactActivity, defaultIndex: Int? = nil) -> NotchPillSide {
        pillActivitySides[activity] ?? NotchPillActivityLayout.defaultSide(at: defaultIndex ?? 0)
    }

    var compactActivityPickerLayout: NotchActivityPickerLayout {
        let activities = compactActivities
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let labelWidth = activities.map {
            ($0.title(L10n.shared.language) as NSString).size(withAttributes: [.font: font]).width
        }.max() ?? 0
        let combinations = compactActivityCombinations
        let sizes = activities.map { compactStripSize(for: $0) }
            + combinations.map { compactStripSize(for: $0.primary, companion: $0.companion) }
        // Switching the chosen strip must not move the buttons under the pointer.
        let strip = CGSize(width: sizes.map(\.width).max() ?? geometry.cameraWidth,
                           height: sizes.map(\.height).max() ?? geometry.stripHeight)
        return NotchActivityPickerLayout(count: activities.count, labelWidth: labelWidth,
                                         stripSize: strip, screenWidth: geometry.screen.width,
                                         hasCombinations: !combinations.isEmpty)
    }

    func selectCompactActivity(_ activity: NotchCompactActivity) {
        guard compactActivities.contains(activity) else { return }
        hoverWork?.cancel(); hoverWork = nil
        switchCompactSelection {
            activitySelection.select(activity, available: compactActivities)
            if expanded { expandedDeckPrimaryActivity = compactActivity }
        }
    }

    func useAutomaticPillPriority() {
        switchCompactSelection {
            activitySelection = NotchActivitySelection()
            if expanded { expandedDeckPrimaryActivity = compactActivity }
        }
    }

    /// Opening an activity never changes the primary. Layout changes belong
    /// to the explicit Make Primary and Automatic Priority menu commands.
    func activatePillActivity(_ activity: NotchCompactActivity) {
        open(activity.module, activity: activity)
    }

    func togglePillWidth(_ activity: NotchCompactActivity) {
        guard activity != compactActivity, visiblePillActivities.contains(activity) else { return }
        if widenedPillActivities.contains(activity) { widenedPillActivities.remove(activity) }
        else {
            widenedPillActivities.insert(activity)
            // Refuse the wider state if it would push the activity out of
            // the available menu-bar envelope; the compact choice remains.
            if !visiblePillActivities.contains(activity) { widenedPillActivities.remove(activity) }
        }
        refreshPresentation()
    }

    func movePillActivity(_ activity: NotchCompactActivity, to side: NotchPillSide) {
        guard activity != compactActivity, visiblePillActivities.contains(activity) else { return }
        let previous = pillActivitySides[activity]
        pillActivitySides[activity] = side
        // An overfull side would clip the very control that moved it.
        if !visiblePillActivities.contains(activity) { pillActivitySides[activity] = previous }
        refreshPresentation()
    }

    /// Each pill owns its hover target. After the normal activation delay its
    /// activity opens directly, rather than whichever activity happened to be
    /// central when the pointer entered the overall island window.
    func hoverPillActivity(_ activity: NotchCompactActivity, entered: Bool) {
        if !entered {
            if hoveredPillActivity == activity, pillActivityUnderPointer() != activity {
                hoveredPillActivity = nil
                pillHoverWork?.cancel(); pillHoverWork = nil
            }
            return
        }
        guard usesPillActivityDeck, !pinned, !heldDrag, !keepsWorkingSurface,
              captureControls == nil, !hidingExpandedForHover else { return }
        guard let activity = pillActivityUnderPointer() else {
            hoveredPillActivity = nil
            pillHoverWork?.cancel(); pillHoverWork = nil
            return
        }
        // Staying on the open card must also cancel a pending handoff back
        // from a neighbour. No exit from the overall island is required.
        if expanded, expandedPillActivity == activity {
            hoveredPillActivity = nil
            pillHoverWork?.cancel(); pillHoverWork = nil
            return
        }
        guard !expanded || expandedPillActivity != nil else { return }
        if hoveredPillActivity == activity, let pillHoverWork, !pillHoverWork.isCancelled { return }
#if VORSSAINT_DEVELOPMENT
        NotchHoverTrace.mark("activity deadline scheduled")
#endif
        let source = expanded ? expandedPillActivity : nil
        hoveredPillActivity = activity
        pillHoverWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Release the deadline even when a dialog or another presentation
            // interrupted it, so a subsequent hover can schedule a fresh one.
            guard self.hoveredPillActivity == activity else { return }
            self.pillHoverWork = nil
            guard self.running, !self.suspended, self.usesPillActivityDeck,
                  !self.pinned, !self.heldDrag, !self.keepsWorkingSurface,
                  self.captureControls == nil, !self.hidingExpandedForHover,
                  (self.expanded ? self.expandedPillActivity : nil) == source,
                  self.pillActivityUnderPointer() == activity,
                  self.visiblePillActivities.contains(activity) else { return }
#if VORSSAINT_DEVELOPMENT
            NotchHoverTrace.mark("activity deadline fired")
#endif
            guard self.notice == nil || activity != self.compactActivity else { return }
            // Replace the deck's expanded owner in one presentation update.
            // Both viewports keep their springs and animate concurrently.
            self.open(activity.module, takeFocus: false, activity: activity)
        }
        pillHoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchPillActivityLayout.hoverDelay, execute: work)
    }

    private func pillActivityUnderPointer() -> NotchCompactActivity? {
        guard usesPillActivityDeck, let primary = pillDeckPrimaryActivity else { return nil }
        let layout = NotchActivityDeckPresentation(primary: primary, primarySize: pillSize(for: primary),
            left: leftPillActivities.map { ($0, pillSize(for: $0)) },
            right: rightPillActivities.map { ($0, pillSize(for: $0)) })
        let point = NSEvent.mouseLocation
        return layout.activity(at: CGPoint(x: point.x - geometry.screen.midX,
            y: geometry.screen.maxY - geometry.floatingDrop - point.y))
    }

    /// The picker keeps its size whatever is chosen, so the choice moves inside
    /// the surface, the highlight sliding and the strip changing in place,
    /// instead of the whole content fading through the host.
    private func switchCompactSelection(_ change: () -> Void) {
        let animation: Animation? = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil : VorssaintMotion.switchSpring
        withAnimation(animation) {
            objectWillChange.send()
            change()
        }
        // A song chosen away is not music disappearing, which the host would
        // fade out through the whole picker as another activity takes its place.
        presentedMusic = nil
        if let selected = compactActivity { widenedPillActivities.remove(selected) }
        refreshPresentation()
    }

    func selectCompactCombination(_ combination: NotchActivityCombination) {
        let companions = compactCompanions(of: combination.primary)
        guard companions.contains(combination.companion) else { return }
        hoverWork?.cancel(); hoverWork = nil
        switchCompactSelection {
            activitySelection.select(combination.primary, companion: combination.companion,
                                     available: compactActivities, companions: companions)
        }
    }

    /// The pairs `primary` supports now.
    func compactCompanions(of primary: NotchCompactActivity) -> [NotchCompactActivity] {
        NotchSupport.compactCompanions(of: primary, timer: hasTimerActivity,
                                       running: NotchTimerService.shared.session.isRunning,
                                       downloads: hasDownloadActivity, agents: hasAgentActivity,
                                       calendar: hasCalendarActivity, music: hasMusicActivity)
    }

    /// Every pair the picker offers, in the activities' own order.
    var compactActivityCombinations: [NotchActivityCombination] {
        compactActivities.flatMap { primary in
            compactCompanions(of: primary).map { NotchActivityCombination(primary: primary, companion: $0) }
        }
    }

    /// A single activity never borrows another activity's wing implicitly.
    var compactCompanion: NotchCompactActivity? {
        guard !usesPillActivityDeck else { return nil }
        guard let activity = compactActivity, activity == activitySelection.preferred else { return nil }
        return activitySelection.companion(available: compactCompanions(of: activity))
    }

    private var compactActivityIsVisible: Bool {
        !showsDictation && !fullscreenCompact && !expanded && !peeking && !dragPlaceholder && notice == nil && captureControls == nil
            && compactActivity != nil
    }

    private var compactMusicIsVisible: Bool { compactActivityIsVisible && compactActivity == .music }

    var compactActivityGeometry: NotchGeometry {
        compactGeometry(for: compactActivity, companion: compactCompanion)
    }

    /// On the island's own display unless `base` is another display's.
    func compactGeometry(for activity: NotchCompactActivity?, companion: NotchCompactActivity? = nil,
                                 base: NotchGeometry? = nil) -> NotchGeometry {
        var geometry = base ?? self.geometry
        if base == nil, showsCompactActivityPicker {
            let room = max(0, (geometry.screen.width - 24 - NotchActivityPickerLayout.horizontalInset * 2
                               - geometry.cameraWidth) / 2)
            geometry.compactSideRoom = min(geometry.compactSideRoom ?? 0, room)
        }
        switch activity {
        case .shortcuts: return geometry.compactShortcutsGeometry()
        case .call: return geometry.compactTimerGeometry(showsDownloads: false, wing: 100)
        case .music:
            if companion == .agents {
                return musicAgentStripGeometry(in: geometry)
            }
            return geometry.compactMusicGeometry
        case .timer:
            return geometry.compactTimerGeometry(showsDownloads: companion == .downloads,
                                                 wing: timerStripWing(for: companion, in: geometry))
        case .recording:
            return geometry.compactTimerGeometry(showsDownloads: false, wing: 72)
        case .shelf:
            return geometry.compactTimerGeometry(showsDownloads: false, wing: 66)
        case .teleprompter:
            return geometry.compactTimerGeometry(showsDownloads: false, wing: 66)
        case .downloads:
            let name = NotchDownloadService.shared.items.first { $0.active && !$0.completed }?.name
            return geometry.compactDownloadGeometry(wing: NotchDownloadSupport.compactWing(for: name, in: geometry))
        case .agents: return geometry.compactAgentGeometry(wing: agentStripWing(in: geometry))
        case .watch: return geometry.compactWatchGeometry(wing: watchStripWing(in: geometry))
        case .calendar:
            return geometry.compactCalendarGeometry(wing: calendarStripWing(for: companion, in: geometry),
                                                    paired: companion != nil)
        // Its reading is a countdown like the timer's, so it takes the timer's wings.
        case .keepAwake: return geometry.compactTimerGeometry(showsDownloads: false, wing: keepAwakeStripWing(in: geometry))
        default: return geometry
        }
    }

    private func musicAgentStripGeometry(in geometry: NotchGeometry) -> NotchGeometry {
        geometry.compactMusicAgentGeometry(working: AgentUsageService.shared.snapshot.activityProviders.count)
    }

    /// The wider side: the eye at the left end, or the reading, or the
    /// area's own picture when it has no text, with air beside the camera.
    private func watchStripWing(in geometry: NotchGeometry) -> CGFloat {
        let provisional = geometry.compactWatchGeometry(wing: NotchWatchSupport.stripWingRange.lowerBound)
        let watch = NotchWatchService.shared
        let size = NotchTimerSupport.stripTextSize(height: provisional.compactActivityContentHeight)
        let reading = watch.showsThumbnail ? NotchWatchSupport.thumbnailWidth
            : (watch.headline as NSString).size(withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
            ]).width.rounded(.up)
        let inset = provisional.compactActivityEdgeInset(boxHeight: size * 0.72, radius: 0)
        return reading + inset + NotchTimerSupport.stripCameraGap
    }

    private func keepAwakeStripWing(in geometry: NotchGeometry) -> CGFloat {
        NotchKeepAwakeSupport.stripWing(until: KeepAwakeManager.shared.endDate, now: Date(),
                                        locale: Locale(identifier: L10n.shared.language.rawValue), in: geometry)
    }

    /// The wider of the two sides, measured with the strip's fonts and its
    /// clearance from the curve: alone, the event's title or its clock and
    /// the time beside it; paired, the event's dot and clock or the mark of
    /// what shares the island, with air beside the camera.
    private func calendarStripWing(for companion: NotchCompactActivity?, in geometry: NotchGeometry) -> CGFloat {
        guard let countdown = NotchCalendarService.shared.countdown else {
            return NotchGeometry.calendarWingRange.upperBound
        }
        // Measured at the narrowest wing the strip may take.
        let provisional = geometry.compactCalendarGeometry(wing: 0, paired: companion != nil)
        let inset = provisional.compactActivityEdgeInset(boxHeight: 9, radius: 0)
        if let companion {
            let sides = max(inset + calendarClockWidth, companionMarkWidth(companion, in: provisional))
                + NotchTimerSupport.stripCameraGap
            // A download keeps room for its percentage, as beside a timer.
            return companion == .downloads ? max(80, sides) : sides
        }
        func width(_ text: String, _ font: NSFont) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        }
        let language = L10n.shared.language
        let trimmed = countdown.event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? FeatureStrings.notchCalendar(language).untitled : trimmed
        let titleSide = NotchCalendarSupport.stripDotWidth + NotchCalendarSupport.stripTitleSpacing
            + width(title, .systemFont(ofSize: 11, weight: .semibold))
        // The widest clock the hour can show, so the island keeps its size
        // while the minutes count down.
        let clockSide = width("00:00", .monospacedDigitSystemFont(ofSize: 13, weight: .medium))
            + NotchCalendarSupport.stripClockSpacing
            + width(NotchCalendarSupport.timeText(countdown, locale: language.formattingLocale()),
                    .monospacedDigitSystemFont(ofSize: 11, weight: .medium))
        return inset + max(titleSide, clockSide)
    }

    /// The wider of the two sides, the timer's reading or what shares the
    /// island with it, drawn as the strip draws them, with the clearance
    /// from the silhouette's curve and air beside the camera.
    private func timerStripWing(for companion: NotchCompactActivity?, in geometry: NotchGeometry) -> CGFloat {
        let provisional = geometry.compactTimerGeometry(showsDownloads: false,
                                                        wing: NotchTimerSupport.stripWingRange.lowerBound)
        let height = provisional.compactActivityContentHeight
        let timer = NotchTimerService.shared
        let size = NotchTimerSupport.stripTextSize(height: height)
        let text = NotchTimerSupport.compactText(for: timer.session, at: timer.now,
                                                 locale: Locale(identifier: L10n.shared.language.rawValue))
        let reading = (NotchAgentSupport.readingShape(text) as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
        ]).width.rounded(.up) + provisional.compactActivityEdgeInset(boxHeight: size * 0.72, radius: 0)
        return max(reading, companionMarkWidth(companion, in: provisional)) + NotchTimerSupport.stripCameraGap
    }

    /// The width of the mark at a strip's left end, the timer's own without a
    /// companion, drawn as `NotchCompanionMark` draws it, with its clearance
    /// from the silhouette's curve.
    private func companionMarkWidth(_ companion: NotchCompactActivity?, in provisional: NotchGeometry) -> CGFloat {
        let height = provisional.compactActivityContentHeight
        switch companion {
        case .music:
            return provisional.compactMusicArtworkSide + provisional.compactMusicArtworkInset
        case .agents:
            let working = AgentUsageService.shared.snapshot.activityProviders.count
            let side = NotchTimerSupport.stripAgentMarkSize(height: height, working: working)
            return NotchAgentSupport.stripMarksWidth(working: working, height: height)
                + provisional.compactActivityEdgeInset(boxHeight: side + 4, radius: (side + 4) / 2)
        case .calendar:
            return provisional.compactActivityEdgeInset(boxHeight: 9, radius: 0) + calendarClockWidth
        default:
            // Every mark the strip shows is about a square of its point size.
            let side = NotchTimerSupport.stripIconSize(height: height)
            return side + provisional.compactActivityEdgeInset(boxHeight: side, radius: side / 2)
        }
    }

    /// An event's dot and the widest clock its hour can show, so the island
    /// keeps its size while the minutes count down.
    private var calendarClockWidth: CGFloat {
        NotchCalendarSupport.stripDotWidth + NotchCalendarSupport.stripClockSpacing
            + ("00:00" as NSString).size(withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            ]).width.rounded(.up)
    }

    /// The wider of the two sides, the reading or the working agents' marks,
    /// with the clearance from the silhouette's curve that the strip keeps
    /// and air beside the camera.
    private func agentStripWing(in geometry: NotchGeometry) -> CGFloat {
        let provisional = geometry.compactAgentGeometry(wing: NotchAgentSupport.stripWingRange.lowerBound)
        let size = NotchAgentSupport.stripTextSize(height: provisional.compactActivityContentHeight)
        let shape = NotchAgentSupport.readingShape(NotchAgentSupport.stripReading(
            AgentUsageService.shared.snapshot, readout: NotchAgentSupport.readout(),
            display: NotchAgentSupport.limitDisplay(), focus: NotchAgentSupport.limitFocus(), now: Date()))
        let width = (shape as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
        ]).width
        let reading = width.rounded(.up) + NotchAgentSupport.stripTextOuterInset(geometry: provisional)
        // Size the wing for every full-size mark, with space between them.
        let working = AgentUsageService.shared.snapshot.activityProviders.count
        let marks = NotchAgentSupport.stripMarksWing(working: working, geometry: provisional)
        return max(reading + NotchAgentSupport.stripCameraGap, marks)
    }

    var expandedSize: CGSize {
        if expandedPillActivity == .shortcuts && !showingSections {
            return CGSize(width: min(360, geometry.screen.width - 32), height: geometry.safeContentTop + 68)
        }
        if expandedPillActivity == .recording && !showingSections {
            return CGSize(width: min(392, geometry.screen.width - 32), height: geometry.safeContentTop + 82)
        }
        if showingCall {
            return CGSize(width: min(420, geometry.screen.width - 32), height: geometry.safeContentTop + 250)
        }
        if showingSections {
            return geometry.sectionPickerSize(count: filteredSections.count)
        }
        let musicExtras = NotchLyricsSupport.isEnabled() || NotchQueueSupport.isEnabled()
        let launcher = QuickLauncherService.shared
        var result = pageSize(in: expandedGeometry, module: showingAppPanel ? .tools : selected,
                        detail: selectedMetric != nil, panel: showingAppPanel,
                        detailHeight: selectedMetric == .fan ? fanDetailHeight : nil,
                        musicExtraHeight: musicExtras && musicDetailVisible ? geometry.musicExtrasHeight : 0,
                        fileMediaHeight: !choosingFileDropDestination && AppFeature.mediaTools.isAvailable
                            && NotchFileToolsService.shared.mediaPresented ? NotchFileToolsService.shared.mediaContentHeight : nil,
                        toolCount: launcher.isEditing || launcher.activeUtility != nil ? nil : launcher.visibleItems.count,
                        capturePreviewHeight: captureContent == nil ? nil : captureContentHeight)
        if expandedPillActivity != nil, expandedPillActivity != pillDeckPrimaryActivity {
            let primaryWidth = pillDeckPrimaryActivity.map { pillSize(for: $0).width } ?? 160
            result.width = min(result.width, max(220, (geometry.screen.width - 32) / 2 - primaryWidth / 2 - 170))
        }
        return result
    }

    /// The open island as Settings previews a section: at rest, with no
    /// detail, app panel, capture or media editor in front of the page.
    func previewSize(for module: NotchModule) -> CGSize {
        pageSize(in: previewGeometry(for: module), module: module, detail: false, panel: false, detailHeight: nil, musicExtraHeight: 0,
                 fileMediaHeight: nil, toolCount: QuickLauncherService.shared.visibleItems.count, capturePreviewHeight: nil)
    }

    /// The island around a previewed section, whose title sits beside the
    /// camera only where the island's would.
    func previewGeometry(for module: NotchModule) -> NotchGeometry {
        previewGeometry(for: module, sectionsButton: previewShowsSectionsButton)
    }

    private func previewGeometry(for module: NotchModule, sectionsButton: Bool) -> NotchGeometry {
        var result = geometry
        result.headerTitleWidth = NotchLayout.headerTitleWidth(module.title(L10n.shared.language), button: sectionsButton)
        return result
    }

    /// Settings previews the island while it is off too, when the floating
    /// buttons are not read for it, so a preview reads them as it draws.
    private var previewShowsSectionsButton: Bool {
        !NotchQuickAccessConfiguration.current().actions.contains(.explore)
    }

    /// The tallest island a preview can show: a page that fills the budget,
    /// below the row the widest title may need.
    var previewLargestSize: CGSize {
        let sectionsButton = previewShowsSectionsButton
        var tallest = geometry
        tallest.headerTitleWidth = NotchModule.allCases
            .map { previewGeometry(for: $0, sectionsButton: sectionsButton).headerTitleWidth }.max() ?? 0
        return tallest.expandedSize(module: .calendar)
    }

    private func pageSize(in geometry: NotchGeometry, module: NotchModule, detail: Bool, panel: Bool,
                          detailHeight: CGFloat?, musicExtraHeight: CGFloat, fileMediaHeight: CGFloat?, toolCount: Int?,
                          capturePreviewHeight: CGFloat?) -> CGSize {
        let controls = NotchSupport.controls()
        let sliders = controls.filter { $0 == .volume || $0 == .brightness }.count
        let shortcuts = controls.filter { $0 != .volume && $0 != .brightness && $0 != .music }.count
        let musicExtras = NotchLyricsSupport.isEnabled() || NotchQueueSupport.isEnabled()
        let agents = module == .agents && !detail && !panel
            ? agentsContentSize(width: geometry.contentWidth) : nil
        return geometry.expandedSize(module: module, detail: detail, panel: panel, detailHeight: detailHeight,
                                     shortcutCount: shortcuts,
                                     sliderCount: sliders, controlsHaveMusic: controls.contains(.music),
                                     controlsHaveSourceTabs: NotchMusicService.shared.sources.count > 1,
                                     musicHasContent: NotchMusicService.shared.playback != nil,
                                     musicHasSourceTabs: NotchMusicService.shared.sources.count > 1,
                                     musicHasTimeline: NotchMusicService.shared.hasPlaybackTimeline,
                                     musicHasControlsRow: AppFeature.mixer.isAvailable || musicExtras,
                                     musicExtraHeight: musicExtraHeight, fileMediaHeight: fileMediaHeight,
                                     systemCards: NotchSupport.systemCardCount(hasBattery: PowerSampler.hasInternalBattery,
                                                                               fans: SystemMonitor.shared.snapshot.fanSpeeds.count),
                                     toolCount: toolCount, capturePreviewHeight: capturePreviewHeight,
                                     timerHasSession: NotchTimerService.shared.session.hasSession,
                                     timerMode: NotchTimerService.shared.session.hasSession
                                        ? NotchTimerService.shared.session.mode : NotchTimerSupport.savedMode(),
                                     timerShowsSeconds: NotchTimerService.shared.showsSeconds,
                                     agentsHeight: agents?.height, agentsTrendHeight: agents?.trendHeight)
    }

    /// The AI page is as tall as the cards it shows; nil while the logs are
    /// first read, when the page fills the island with its progress.
    private func agentsContentSize(width: CGFloat) -> (height: CGFloat, trendHeight: CGFloat)? {
        let usage = AgentUsageService.shared.snapshot
        guard usage.loaded else { return nil }
        let providers = NotchAgentSupport.providers().filter(usage.seen.contains)
        guard !providers.isEmpty || !usage.weeklyReminders.isEmpty else { return (0, 0) }
        let config = NotchAgentLayoutConfig.current()
        let accounts = AgentAccountRegistry.accounts()
        let tiles = NotchAgentSupport.customizedTiles(
            cards: NotchAgentSupport.cards(),
            providers: providers,
            accounts: accounts,
            config: config
        )
        let rows = NotchAgentSupport.rows(tiles, width: width, config: config)
        let remindersHeight = CGFloat(min(3, usage.weeklyReminders.count)) * 116
        return (NotchAgentSupport.contentHeight(rows, config: config) + remindersHeight,
                NotchAgentSupport.heightThroughTrend(rows) + remindersHeight)
    }
    var expandedGeometry: NotchGeometry {
        var result = expandedPillActivity != nil && expandedPillActivity != pillDeckPrimaryActivity
            ? activitySatelliteGeometry : geometry
        // Capture editing has a full toolbar whose actions must stay reachable.
        result.requiresFullWidthHeader = selected == .captures && captureActions != nil
            && !showingSections && !showingAppPanel && selectedMetric == nil
        result.headerTitleWidth = headerTitleWidth
        return result
    }
    /// The open header's title and the button before it, as the header draws
    /// them. Choosing a section shows only its search beside the camera, which
    /// takes the room its side leaves.
    private var headerTitleWidth: CGFloat {
        guard !showingSections else { return 0 }
        let detail = showingAppPanel || selectedMetric != nil
        guard detail || modules.isEmpty else {
            return NotchLayout.headerTitleWidth(selected.title(L10n.shared.language), button: !expandedQuickAccess.actions.contains(.explore))
        }
        return NotchLayout.headerTitleWidth(detailTitle, font: NotchLayout.detailTitleFont, button: detail)
    }
    /// A detail's title, the app panel's, or the island's own with no sections.
    var detailTitle: String {
        if showingAppPanel { return "Vorssaint" }
        let language = L10n.shared.language
        guard let metric = selectedMetric else { return FeatureStrings.notch(language).title }
        // The fan card opens Fan Control, so its page shares that title.
        return metric == .fan ? FeatureStrings.fanControl(language).title : metric.title(L10n.shared.s)
    }
    var contentSize: CGSize { expandedGeometry.contentSize(for: expandedSize) }
    var usesGlassSurface: Bool {
        !showsDictation && (expanded || peeking || dragPlaceholder || noticeExpanded
            || (captureControls != nil && !captureControlsCollapsed)
        )
    }

    /// The open capture controls, measured with their title's font.
    var captureControlsLayout: NotchCaptureControlsLayout {
        NotchCaptureControlsLayout(
            geometry: geometry,
            titleWidth: NotchCaptureControlsLayout.titleWidth(FeatureStrings.screenshot(L10n.shared.language).screenCaptureTitle),
            capturesAudio: captureControls?.selectedTool.capturesAudio == true)
    }

    var surfaceSize: CGSize {
        if showsDictation {
            return CGSize(width: min(geometry.screen.width - 32, max(380, geometry.cameraWidth + 144)),
                          height: geometry.safeContentTop + (dictationPhase == .failed ? 156 : dictationPhase == .completed ? 122 : 118))
        }
        if usesPillActivityDeck && (expanded || compactActivity != nil) { return pillActivityDeckSize }
        if let capsule = capsuleSurfaceSize { return capsule }
        if fullscreenCompact { return geometry.bareCutout }
        if captureControls != nil {
            if captureControlsCollapsed {
                return CGSize(width: geometry.cameraWidth + 56, height: geometry.stripHeight)
            }
            return captureControlsLayout.size
        }
        if expanded { return expandedSize }
        if dragPlaceholder { return CGSize(width: geometry.peek.width, height: geometry.safeContentTop + 66) }
        if let notice {
            if geometry.isNotched, notice.isLevelFeedback { return geometry.underNotchLevelSize }
            guard noticeExpanded else { return geometry.noticeSize(wingWidth: notice.preferredWingWidth) }
            return geometry.notificationPreviewSize(
                contentHeight: notice.previewContentHeight(width: geometry.notificationPreviewContentWidth))
        }
        if peeking { return geometry.peek }
        if showsCompactActivityPicker { return compactActivityPickerLayout.size }
        if compactActivity != nil {
            let resting = compactActivityGeometry.compactActivitySize
            return hoverEmphasized ? NotchHoverEmphasis.size(from: resting, geometry: geometry) : resting
        }
        let resting = geometry.restingSize(showsContent: idleContent != .none)
        return hoverEmphasized ? NotchHoverEmphasis.size(from: resting, geometry: geometry) : resting
    }

    /// A floating capsule's closed strips run from one round end to the
    /// other and are as wide as what they show. Open, peeking or choosing an
    /// activity, it takes the island's own sizes. Nil when the island hangs.
    private var capsuleSurfaceSize: CGSize? {
        guard geometry.floats, !fullscreenCompact, !dragPlaceholder else { return nil }
        if expanded && usesPillActivityDeck { return pillActivityDeckSize }
        guard !expanded else { return nil }
        if captureControls != nil { return captureControlsCollapsed ? NotchCapsuleLayout.captureSurface(geometry: geometry) : nil }
        if usesPillActivityDeck, compactActivity != nil { return pillActivityDeckSize }
        if let notice { return noticeExpanded ? nil : capsuleNoticeSize(notice) }
        if peeking || showsCompactActivityPicker { return nil }
        // At rest the charge or the allowance fits inside the bare capsule.
        let resting = compactActivity.map { capsuleStripSize(for: $0, companion: compactCompanion) }
            ?? geometry.restingSize(showsContent: false)
        return hoverEmphasized ? NotchHoverEmphasis.size(from: resting, geometry: geometry) : resting
    }

    /// The last banner's capsule. A banner replacing it keeps at least its
    /// width, so a burst of messages does not resize the island with each one.
    private var bannerCapsuleWidth: CGFloat = 0

    private func capsuleNoticeSize(_ notice: NotchNotice) -> CGSize {
        var size = capsuleNoticeSurface(notice)
        guard notice.notification != nil else { return size }
        if notice.minimumWingWidth > 0 { size.width = max(size.width, bannerCapsuleWidth) }
        bannerCapsuleWidth = size.width
        return size
    }

    /// A notice's own capsule, which it keeps while the island closes around it.
    func capsuleNoticeSurface(_ notice: NotchNotice, in base: NotchGeometry? = nil) -> CGSize {
        let geometry = base ?? self.geometry
        let layout = NotchCapsuleLayout.self
        guard let content = notice.notification else {
            return layout.surface(content: layout.noticeContent(title: notice.title, detail: notice.detail,
                                                                level: notice.level != nil),
                                  maximum: layout.Maximum.notice, geometry: geometry)
        }
        return layout.surface(content: layout.notificationContent(title: content.compactTitle, message: content.compactDetail,
                                                                 geometry: geometry),
                              maximum: layout.Maximum.notification, geometry: geometry)
    }

    /// The closed strip an activity takes on its own: a capsule as wide as
    /// what it shows, or the hanging strip around the camera.
    func compactStripSize(for activity: NotchCompactActivity, companion: NotchCompactActivity? = nil) -> CGSize {
        geometry.floats ? capsuleStripSize(for: activity, companion: companion)
            : compactGeometry(for: activity, companion: companion).compactActivitySize
    }

    func pillSize(for activity: NotchCompactActivity) -> CGSize {
        let size = unemphasizedPillSize(for: activity)
        guard hoverEmphasized, activity == pillDeckPrimaryActivity, !expanded,
              !peeking, notice == nil else { return size }
        return NotchHoverEmphasis.size(from: size, geometry: geometry)
    }

    private func unemphasizedPillSize(for activity: NotchCompactActivity) -> CGSize {
        if expanded && !hidingExpandedForHover && activity == expandedPillActivity { return expandedSize }
        guard activity == pillDeckPrimaryActivity else {
            return CGSize(width: pillSecondaryWidth(for: activity), height: geometry.stripHeight)
        }
        // Hardware keeps the original measured logo/readout wings. Titles
        // and flexible centre content belong to simulated islands only.
        if geometry.isNotched, notice == nil { return compactGeometry(for: activity).compactActivitySize }
        let full: CGSize
        if activity == compactActivity, let notice {
            // Notices own their measured surface. Compact activity budgets
            // must yield to the message, rather than truncating it to a pill.
            if noticeExpanded {
                return geometry.notificationPreviewSize(contentHeight: notice.previewContentHeight(
                    width: geometry.notificationPreviewContentWidth))
            }
            else if geometry.isNotched {
                return notice.isLevelFeedback ? geometry.underNotchLevelSize : geometry.noticeSize(wingWidth: notice.preferredWingWidth)
            } else { return capsuleNoticeSize(notice) }
        } else {
            full = capsuleStripSize(for: activity, companion: nil)
        }
        if activity == pillDeckPrimaryActivity {
            let sides = pillActivityOrder.prefix(NotchPillActivityLayout.maximumVisible).filter { $0 != activity }
            var left: CGFloat = 0, right: CGFloat = 0
            for (index, side) in sides.enumerated() {
                let width = pillSecondaryWidth(for: side)
                if pillSide(for: side, defaultIndex: index) == .left {
                    left += (left > 0 ? NotchPillActivityLayout.spacing : 0) + width
                } else {
                    right += (right > 0 ? NotchPillActivityLayout.spacing : 0) + width
                }
            }
            let reserve = sides.isEmpty ? 0 : (max(left, right) + NotchPillActivityLayout.spacing) * 2
            let width = min(full.width, max(geometry.isNotched ? geometry.cameraWidth : 80,
                                           min(300, pillAvailableWidth - reserve)))
            return CGSize(width: width, height: full.height)
        }
        return CGSize(width: pillSecondaryWidth(for: activity), height: geometry.stripHeight)
    }

    func pillSecondaryWidth(for activity: NotchCompactActivity, in base: NotchGeometry? = nil) -> CGFloat {
        let base = base ?? self.geometry
        let geometry = base.floats ? base : NotchAttachedActivityLayout.satelliteGeometry(base)
        var compact = max((activity == .timer || activity == .recording) ? 68 : 0,
                          NotchPillActivityLayout.compactWidth(bodyHeight: geometry.stripBodyHeight,
                                                             shoulder: NotchCapsuleLayout.side(geometry)))
        if activity == .agents {
            let snapshot = AgentUsageService.shared.snapshot
            let providers = snapshot.activityProviders.count
            let reading = NotchAgentSupport.stripReading(snapshot, readout: .elapsed, display: .remaining, now: Date())
            compact = max(compact, NotchCapsuleLayout.agentCompactSurface(
                providers: providers, reading: reading, geometry: geometry).width)
        }
        if activity == .shortcuts {
            let reading = NotchShortcutsService.shared.primary?.elapsed(at: Date()) ?? "0:00"
            compact = max(compact, NotchAttachedActivityLayout.compactWidth(reading: reading, providers: 0,
                shoulder: NotchCapsuleLayout.side(geometry)))
        }
        if base.isNotched {
            let now = Date()
            let reading: String?
            var providers = 0
            switch activity {
            case .agents:
                let snapshot = AgentUsageService.shared.snapshot
                providers = max(1, snapshot.activityProviders.count)
                reading = NotchAgentSupport.stripReading(snapshot, readout: .elapsed, display: .remaining, now: now)
            case .shortcuts:
                reading = NotchShortcutsService.shared.primary?.elapsed(at: now)
            case .timer:
                let timer = NotchTimerService.shared
                reading = NotchTimerSupport.compactText(for: timer.session, at: timer.now, locale: .current)
            case .recording:
                reading = NotchSystemRecordingService.shared.elapsedLabel
            case .shelf:
                reading = ShelfLiveActivitySupport.countdownText(ShelfService.shared.liveActivityRemaining)
            case .teleprompter:
                reading = "\(Int((NotchTeleprompterService.shared.progress * 100).rounded()))%"
            case .calendar:
                reading = NotchCalendarService.shared.countdown.map {
                    NotchCalendarSupport.countdownText(until: $0.target, now: now)
                }
            case .keepAwake:
                reading = KeepAwakeManager.shared.endDate.map {
                    NotchKeepAwakeSupport.compactText(until: $0, now: now, locale: .current)
                }
            default: reading = nil
            }
            compact = NotchAttachedActivityLayout.compactWidth(reading: reading, providers: providers,
                shoulder: NotchCapsuleLayout.side(geometry))
        }
        guard widenedPillActivities.contains(activity) else { return compact }
        let room = max(compact, (NotchCapsuleLayout.availableWidth(base) - 80) / 2 - NotchPillActivityLayout.spacing)
        return min(room, NotchPillActivityLayout.widenedMaximum,
                   max(compact + 24, capsuleStripSize(for: activity, companion: nil, geometry: geometry).width))
    }

    var pillActivityDeckSize: CGSize {
        guard let primary = pillDeckPrimaryActivity else { return geometry.restingSize(showsContent: false) }
        func extent(_ activities: [NotchCompactActivity]) -> CGFloat {
            let widths = activities.map { pillSize(for: $0).width }
            return widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * NotchPillActivityLayout.spacing
        }
        let primarySize = pillSize(for: primary)
        let primaryWidth = primarySize.width
        let side = max(extent(leftPillActivities), extent(rightPillActivities))
        let width = min(expanded ? geometry.screen.width - 24 : pillAvailableWidth,
                        primaryWidth + (side > 0 ? (side + NotchPillActivityLayout.spacing) * 2 : 0))
        let height = visiblePillActivities.map { pillSize(for: $0).height }.max() ?? primarySize.height
        return CGSize(width: width.rounded(.up), height: height)
    }

    /// Measured from what the capsule's views show, with their own measures,
    /// on the island's display unless `geometry` is another display's.
    private func capsuleStripSize(for activity: NotchCompactActivity, companion: NotchCompactActivity?,
                                  geometry: NotchGeometry? = nil) -> CGSize {
        let geometry = geometry ?? self.geometry
        let layout = NotchCapsuleLayout.self
        let language = L10n.shared.language
        let download = NotchDownloadService.shared.items.first { $0.active && !$0.completed }
        let working = AgentUsageService.shared.snapshot.activityProviders.count
        switch activity {
        case .shortcuts:
            return layout.surface(content: layout.width("Shortcuts", font: layout.titleFont)
                + 2 * max(18, layout.width(NotchShortcutsService.shared.primary?.elapsed(at: Date()) ?? "0:00", font: layout.readingFont)) + 16,
                maximum: layout.Maximum.activity, geometry: geometry)
        case .call:
            let call = NotchCallService.shared.primary
            var callGeometry = geometry
            if hiddenInFullscreen || callGeometry.compactSideRoom == nil { callGeometry.compactSideRoom = 140 }
            return layout.surface(content: 20 + layout.width(call?.appName ?? "Call", font: layout.titleFont)
                                  + layout.width(call?.elapsed(at: Date()) ?? "0:00", font: layout.readingFont) + 16,
                                  maximum: layout.Maximum.activity, geometry: callGeometry)
        case .music:
            if companion == .agents { return layout.musicAgentSurface(working: working, geometry: geometry) }
            let playback = heldMusic?.playback ?? NotchMusicService.shared.playback
            return layout.musicSurface(title: playback?.track.title ?? FeatureStrings.radialMenu(language).mediaNowPlaying,
                                       geometry: geometry)
        case .timer:
            let timer = NotchTimerService.shared
            return layout.timerSurface(reading: NotchTimerSupport.compactText(for: timer.session, at: timer.now,
                                                                              locale: Locale(identifier: language.rawValue)),
                                       companion: companion, workingAgents: working,
                                       downloadPercent: download?.fraction != nil, geometry: geometry, language: language)
        case .recording:
            let label = NotchSystemRecordingService.shared.elapsedLabel
            return layout.surface(content: layout.symbolWidth + layout.spacing + layout.width(NotchAgentSupport.readingShape(label), font: layout.readingFont),
                                  maximum: layout.Maximum.activity, geometry: geometry)
        case .shelf:
            let shelf = ShelfService.shared
            let count = "\(shelf.itemCount)"
            let countdown = ShelfLiveActivitySupport.countdownText(shelf.liveActivityRemaining)
            return layout.surface(content: layout.symbolWidth + layout.spacing + layout.width(count, font: layout.titleFont)
                                  + layout.spacing + layout.width(countdown, font: layout.smallFont),
                                  maximum: layout.Maximum.activity, geometry: geometry)
        case .teleprompter:
            let pct = "\(Int((NotchTeleprompterService.shared.progress * 100).rounded()))%"
            return layout.surface(content: layout.symbolWidth + layout.spacing + layout.width(pct, font: layout.readingFont),
                                  maximum: layout.Maximum.activity, geometry: geometry)
        case .downloads:
            return layout.downloadSurface(name: download?.name ?? FeatureStrings.notchFiles(language).downloadsTitle,
                                          hasProgress: download?.fraction != nil, geometry: geometry, language: language)
        case .agents:
            let reading = NotchAgentSupport.stripReading(AgentUsageService.shared.snapshot, readout: NotchAgentSupport.readout(),
                                                         display: NotchAgentSupport.limitDisplay(),
                                                         focus: NotchAgentSupport.limitFocus(), now: Date())
            return layout.agentSurface(reading: reading, working: working, geometry: geometry)
        case .calendar:
            guard let countdown = NotchCalendarService.shared.countdown else { return geometry.restingSize(showsContent: false) }
            if let companion {
                return layout.calendarPairSurface(companion: companion, workingAgents: working,
                                                  downloadPercent: download?.fraction != nil, geometry: geometry,
                                                  language: language)
            }
            return layout.calendarSurface(title: layout.calendarTitle(countdown, language: language),
                                          time: NotchCalendarSupport.timeText(countdown, locale: language.formattingLocale()),
                                          geometry: geometry)
        case .watch:
            let watch = NotchWatchService.shared
            return layout.watchSurface(reading: watch.headline, thumbnail: watch.showsThumbnail, geometry: geometry)
        case .keepAwake:
            let reading = KeepAwakeManager.shared.endDate.map {
                NotchKeepAwakeSupport.compactText(until: $0, now: Date(), locale: Locale(identifier: language.rawValue))
            }
            return layout.keepAwakeSurface(reading: reading, geometry: geometry)
        }
    }

    var presentationWindow: NSPanel? { panel }
    /// User actions can open the island even when automatic full-screen feedback is hidden.
    var acceptsUserInteraction: Bool {
        running && !suspended && panel != nil
            && windowHost?.isConcealedForMissionControl != true
    }
    var acceptsSystemFeedback: Bool {
        !showsDictation && acceptsUserInteraction && (!hiddenInFullscreen || !geometry.isNotched)
    }
    private var hasVisibleFeedbackCopy: Bool {
        showsOnAllDisplays && eligibleScreens.contains {
            $0.notchDisplayID != displayID && (!NotchSupport.hidesUntilHover() || $0.safeAreaInsets.top <= 0)
        }
    }

    var showsSystemFeedback: Bool {
        let primaryCanShow = acceptsSystemFeedback && (!userHiddenUntilHover || expanded || peeking
            || captureControls != nil || dragPlaceholder)
        // A hidden hardware notch must not suppress a visible external copy.
        return !hasCallActivity && acceptsUserInteraction && (primaryCanShow || hasVisibleFeedbackCopy)
    }

    /// True while the lock screen or screen saver overlay is presented so
    /// Volume, Brightness, and Keyboard Backlight keys stay routed to
    /// Vorssaint's unified notch HUD instead of macOS's stock OSD.
    var acceptsLockScreenLevelFeedback: Bool {
        running && (session.showsLockScreen || session.showsScreenSaver) && NotchLockScreenService.shared.isShowing
    }

    var faceUnlockSurface: NotchFaceUnlockSurface? {
        running ? session.faceUnlockSurface : nil
    }

    var protectedWindowIDs: Set<CGWindowID> {
        NotchSupport.showsInCaptures() ? [] : islandWindowIDs
    }

    var captureVisibleWindowIDs: Set<CGWindowID> {
        NotchSupport.showsInCaptures() ? islandWindowIDs : []
    }

    /// The island's window and its copies on other displays, as shown.
    private var islandWindowIDs: Set<CGWindowID> {
        let panels: [NotchPanel?] = [panel] + mirrors.values.map { $0.host.panel }
        return Set(panels.compactMap { panel -> CGWindowID? in
            guard let panel, panel.isVisible, panel.windowNumber > 0 else { return nil }
            return CGWindowID(panel.windowNumber)
        })
    }

    /// While a capture is choosing an area on screen, the notch is part of the
    /// capture interface, so its window is kept out of the pixels no matter
    /// what the everyday "show in captures" preference says. This lets people
    /// grab whatever sits behind the notch cleanly.
    var captureChromeWindowIDs: Set<CGWindowID> {
        running ? islandWindowIDs : []
    }

    func syncWithPreferences() {
        preferenceSyncWork?.cancel(); preferenceSyncWork = nil
        guard NotchSupport.isEnabled() else { stop(); return }
        if !running {
            running = true
            installObservers()
        }
        if !NotchTimerSupport.isEnabled() { NotchTimerService.shared.stop() }
        // A watch keeps reading while the island is away, as on the lock
        // screen, and says so with a notification if it cannot show itself.
        NotchWatchService.shared.syncWithPreferences()
        // Requested file work can continue while locked, but disabling its
        // feature must still cancel it before presentation resumes.
        NotchFileToolsService.shared.syncWithPreferences()
        if !NotchFileToolsService.shared.offersMediaDrop { endFileDrop() }
        // Paused while the island is away, the section still stops at once
        // when it is turned off.
        if !AgentUsageService.isNeeded() { AgentUsageService.shared.stop() }
        guard !suspended else {
            if session.canRunTimer { NotchTimerService.shared.syncWithPreferences() }
            else { NotchTimerService.shared.suspend() }
            NotchLockScreenService.shared.sync(session)
            return
        }
        // Checked before any service starts, so each preference change while
        // the lid is closed does not start and stop them all again.
        guard screenIndex(in: eligibleScreens) != nil else { withdrawFromMissingScreen(); return }
        refreshModules()
        NotchDownloadService.shared.syncWithPreferences()
        NotchCalendarService.shared.syncWithPreferences()
        NotchShortcutsService.shared.syncWithPreferences()
        NotchFocusService.shared.syncWithPreferences()
        NotchCallService.shared.syncWithPreferences()
        NotchNotificationService.shared.syncWithPreferences()
        NotchAudioLevelService.shared.syncWithPreferences()
        AgentUsageService.shared.syncWithPreferences()
        followsPointer = displayPreference.followsPointer
        showsOnAllDisplays = displayPreference.showsOnAllDisplays
        updateFullscreenDisplays()
        updateScreen()
        syncPointerFollowing()
        syncGestures()
        NotchTimerService.shared.syncWithPreferences()
        NotchAccessoryService.shared.syncWithPreferences()
        let signature = NotchEvent.allCases.map { String(NotchSupport.routes($0)) }.joined()
            + NotchSupport.idleContent().rawValue + String(NotchSupport.watchesMusicActivity())
            + String(NotchKeepAwakeSupport.showsActivity())
            + modules.map(\.rawValue).joined()
            + String(AppFeature.fanControl.isAvailable)
            + String(NotchSupport.routesShelf()) + String(NotchSupport.revealsShelfDrag())
            + String(NotchSupport.routesCaptureControls())
            + String(NotchSupport.routesRecordingLiveActivity())
            + String(NotchFocusSupport.isEnabled())
        if signature != settingsSignature {
            settingsSignature = signature
            bindEvents()
            if AppFeature.shelf.isAvailable { ShelfService.shared.syncWithPreferences() }
        }
        if !NotchSupport.routes(.capture), captureContent != nil {
            let fallback = captureFallback
            clearCapture()
            fallback?()
        }
        if captureControls != nil, !NotchSupport.routesCaptureControls() { cancelCaptureControls() }
        syncNoticeWithPreferences()
        syncVisibleConsumers()
        refreshPresentation(animated: geometry.floats)
        NotchLockScreenService.shared.prepare()
        // Pages read their preferences as they draw, and a change that keeps
        // the island's size publishes nothing else: hiding a control left the
        // open island, and the preview in Settings, as they were.
        objectWillChange.send()
        if AppFeature.mixer.isAvailable { PreciseVolumeRollerService.shared.syncWithPreferences() }
        if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
    }

    private func refreshModules() {
        let updated = NotchSupport.modules()
        if modules != updated { modules = updated }
        let selection = modules.contains(selected) ? selected : modules.first ?? .controls
        if selected != selection { selected = selection }
        if let selectedMetric, !metricIsAvailable(selectedMetric) { self.selectedMetric = nil }
    }

    private func metricIsAvailable(_ metric: MetricDetailKind) -> Bool {
        MenuBarMetric.allCases.contains { $0.detailKind == metric && $0.feature.isAvailable }
    }

    func stop(restoreCapture: Bool = true) {
        preferenceSyncWork?.cancel(); preferenceSyncWork = nil
        NotchLyricsService.shared.stop()
        NotchFileToolsService.shared.stop()
        if AgentUsageService.needsAutomation() { AgentUsageService.shared.syncWithPreferences() }
        else { AgentUsageService.shared.stop() }
        guard running else { return }
        running = false
        NotchTimerService.shared.stop()
        NotchAccessoryService.shared.stop()
        NotchWatchService.shared.stop()
        NotchTeleprompterService.shared.stop()
        let cancelCapture = captureControlsCancel
        endCaptureControls()
        cancelCapture?()
        let fallback = restoreCapture ? captureFallback : captureClose
        clearCapture()
        tearDownPresentation()
        NotchLockScreenService.shared.close()
        observers.forEach { $0.0.removeObserver($0.1) }
        observers.removeAll()
        session = NotchSessionState()
        if AppFeature.mixer.isAvailable { PreciseVolumeRollerService.shared.syncWithPreferences() }
        if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
        if AppFeature.shelf.isAvailable { ShelfService.shared.syncWithPreferences() }
        fallback?()
    }

    private func tearDownPresentation() {
        hidingExpandedForHover = false
        musicPauseHoldWork?.cancel(); musicPauseHoldWork = nil
        isMusicPausedHolding = false
        wasMusicPlaying = false
        lastPlayingPID = nil
        lastPlayingBundle = nil
        screenRefreshWork?.cancel(); screenRefreshWork = nil
        captureControlsWork?.cancel(); captureControlsWork = nil
        musicDetailVisible = false
        pageLayers.removeAll()
        panel?.handleScroll = nil
        gesture = NotchGestureSupport()
        sectionScroll = NotchSectionScroll()
        stopMenuSpaceMonitoring()
        geometry.compactSideRoom = nil
        hoverWork?.cancel(); hoverWork = nil
        pillHoverWork?.cancel(); pillHoverWork = nil
        hoveredPillActivity = nil
        noticeWork?.cancel(); noticeWork = nil
        endDeparture()
        finishMusicDeparture()
        presentedMusic = nil
        trackWork?.cancel(); trackWork = nil
        heldMusic = nil
        awaitsTrackNotice = false
        subscriptions.removeAll()
        stopPower()
        if !(session.showsLockScreen || session.showsScreenSaver)
            || !NotchLockScreenSupport.isEnabled() || !NotchLockScreenSupport.showsMusic() {
            NotchMusicService.shared.stop()
        }
        NotchAudioLevelService.shared.stop()
        CameraPreviewService.shared.hideEmbedded()
        NotchAccessoryService.shared.suspend()
        NotchDownloadService.shared.stop()
        NotchCalendarService.shared.stop()
        NotchShortcutsService.shared.stop()
        NotchFocusService.shared.stop()
        NotchCallService.shared.stop()
        NotchNotificationService.shared.stop()
        AgentUsageService.shared.pause()
        settingsSignature = ""
        expanded = false
        expandedPillActivity = nil
        showingCall = false
        peeking = false
        dragPlaceholder = false
        endFileDrop()
        fileInteractionActive = false
        heldDrag = false
        selectedMetric = nil
        pinned = false
        notice = nil
        noticeExpanded = false
        showingAppPanel = false
        showingSections = false
        sectionQuery = ""
        highlightedSection = nil
        sectionRow = 0
        inside = false
        hoverEmphasized = false
        activitySelection = NotchActivitySelection()
        activityPickerMenuOpen = false
        hoverState = NotchHoverState()
        openedByHover = false
        removeEventMonitors()
        removeScreenEdgeClickMonitors()
        removeCaptureControlsClickThrough()
        removeHiddenHoverMonitors()
        removeHoverExitMonitors()
        removePointerMonitors()
        releaseMonitor()
        musicTitleWork?.cancel(); musicTitleWork = nil
        capsuleMusicTitleShown = false
        closeMirrors()
        windowHost?.close()
        windowHost = nil
        // Shown again, an island that follows the pointer starts on its display.
        displayID = nil
        syncPanelKey()
        hiddenInFullscreen = false
    }

    /// Opening without a page shows what the closed island is already
    /// presenting: a mirrored banner, or an activity unless the user turned
    /// that off. Otherwise the reopening preference decides.
    var reopeningDestination: (module: NotchModule, appPanel: Bool, sections: Bool) {
        if !expanded {
            let opensActivity = UserDefaults.standard.object(forKey: DefaultsKey.notchOpensActivity) as? Bool ?? true
            let activity = notice?.notificationID != nil ? NotchModule.notifications
                : opensActivity ? compactActivity?.module : nil
            if let activity, modules.contains(activity) { return (activity, false, false) }
            if UserDefaults.standard.bool(forKey: DefaultsKey.notchReturnHome) {
                let saved = UserDefaults.standard.string(forKey: DefaultsKey.notchHomeModule) ?? ""
                switch NotchReopeningDestination(rawValue: saved) {
                case .appPanel: return (modules.contains(.controls) ? .controls : modules.first ?? .controls, true, false)
                case .explore: return (selected, false, true)
                case nil:
                    let home = NotchModule(rawValue: saved) ?? .controls
                    return (modules.contains(home) ? home : modules.first ?? .controls, false, false)
                }
            }
        }
        return (selected, false, false)
    }

    var reopeningModule: NotchModule {
        reopeningDestination.module
    }

    /// A compact strip opens its activity's page, as opening the island does:
    /// unless the user turned off opening the visible activity, in which case
    /// the reopening choice decides here too.
    func openActivity(_ module: NotchModule) {
        if let activity = compactActivity, [.shortcuts, .call].contains(activity), module == .controls {
            open(module, activity: activity)
            return
        }
        if compactActivity == .recording, module == .captures {
            open(module, activity: .recording)
            return
        }
        let opensActivity = UserDefaults.standard.object(forKey: DefaultsKey.notchOpensActivity) as? Bool ?? true
        if opensActivity { open(module) } else { open() }
    }

    func open(_ module: NotchModule? = nil, pinned: Bool = false, takeFocus: Bool = true,
              appPanel: Bool = false, metric: MetricDetailKind? = nil, feedback: Bool = true, sections: Bool = false,
              activity: NotchCompactActivity? = nil, automatic: Bool = false) {
#if VORSSAINT_DEVELOPMENT
        NotchHoverTrace.mark("open entered")
#endif
        if showsDictation {
            guard !dictationPhase.isBusy else { return }
            dictationPhase = .idle
        }
        guard NotchSupport.isEnabled(), !suspended else { return }
        hidingExpandedForHover = false
        if !running || self.panel == nil { syncWithPreferences() }
        else { refreshModules() }
        guard let panel else { return }
        finishMusicDeparture()
        presentedMusic = nil
        endDeparture()
        let reopening = reopeningDestination
        let useReopeningSurface = module == nil && !expanded && !appPanel && !sections && metric == nil
        let destination = module.flatMap { modules.contains($0) ? $0 : nil } ?? reopening.module
        let appPanel = appPanel || (useReopeningSurface && reopening.appPanel)
        let sections = sections || (useReopeningSurface && reopening.sections)
        if useReopeningSurface && reopening.appPanel { MenuPanelFocus.shared.showNormalPanel() }
        if useReopeningSurface && reopening.sections {
            sectionQuery = ""
            sectionRow = 0
            highlightedSection = destination
        }
        let metric = metric.flatMap { metricIsAvailable($0) ? $0 : nil }
        let changesPresentation = !expanded || selected != destination
            || showingAppPanel != appPanel || selectedMetric != metric || showingSections != sections
            || (activity != nil && expandedPillActivity != activity)
        if changesPresentation, destination == .tools, !appPanel, !sections, metric == nil {
            QuickLauncherService.shared.prepareForPresentation()
        }
        (NSApp.delegate as? AppDelegate)?.closePopover(preservingNotch: true)
        if !expanded, modules.contains(.clipboard) { ClipboardHistoryService.shared.rememberPasteTarget() }
        panel.acceptsKeyFocus = true
        hoverState.open()
        hoverWork?.cancel()
        // Entering a detail decides what lies behind it; switching details or
        // passing through the gallery keeps that answer.
        if !expanded { detailHasPage = false }
        else if appPanel || metric != nil, !showingAppPanel, selectedMetric == nil { detailHasPage = true }
        // Ordinary pages stop closed-island tracking as they open. Activity
        // decks keep tracking moves so adjacent pills can take over directly.
        if !expanded && activity == nil { removeHoverExitMonitors() }
#if VORSSAINT_DEVELOPMENT
        NotchHoverTrace.mark("open state ready")
#endif
        // Retain the deck's current center while an activity is open. Track
        // announcements temporarily remove music from compact priority; they
        // must not move an already expanded card to a side pill.
        if !expanded || expandedPillActivity == nil {
            expandedDeckPrimaryActivity = compactActivity ?? activity
        }
        let existingActivity = !automatic && (module == nil || expandedPillActivity != .shortcuts)
            && expanded && usesPillActivityDeck && !appPanel && !sections && metric == nil
            ? expandedPillActivity : nil
        if takeFocus, panel.isVisible {
            panel.acceptsKeyFocus = true
            panel.makeKey()
        }
        mutatePresentation(transitionContent: changesPresentation ? (expanded ? .replace : .reveal) : .none,
                           animatesPills: activity != nil || expandedPillActivity != nil) {
            expandedPillActivity = activity ?? existingActivity
                ?? ((module == nil || compactActivity != .shortcuts) && compactActivity?.module == destination && !appPanel && !sections && metric == nil ? compactActivity : nil)
            showingCall = activity == .call || (module == nil && compactActivity == .call && destination == .controls)
            showingAppPanel = appPanel
            showingSections = sections
            if selected != destination { selected = destination }
            if pinned { self.pinned = true }
            selectedMetric = metric
            peeking = false
            openedByHover = !takeFocus && !automatic
            expanded = true
            // The open island covers a mirrored banner, and the inbox keeps
            // the message; a held one must not reappear after collapsing.
            if notice?.notificationID != nil { noticeWork?.cancel(); noticeWork = nil; notice = nil; noticeExpanded = false }
        }
#if VORSSAINT_DEVELOPMENT
        NotchHoverTrace.mark("open presentation returned")
#endif
        inside = windowHost?.containsHover(NSEvent.mouseLocation) == true
        installEventMonitors()
        syncVisibleConsumers()
        if takeFocus, !panel.isKeyWindow { panel.makeKey() }
        if feedback, changesPresentation { provideHapticFeedback() }
    }

    func collapse() {
        guard captureControls == nil, !heldDrag else { return }
        if userHiddenUntilHover, expanded, !showsDictation, !completesHiddenHoverCollapse, let windowHost {
            guard !hidingExpandedForHover else { return }
            // Keep the expanded page alive while its native contour closes.
            // Independent card viewports get compact targets, retaining their
            // current spring velocity instead of destroying the view tree.
            hoverState.close(pointerInside: windowHost.containsHover(NSEvent.mouseLocation))
            hidingExpandedForHover = true
            syncHiddenHoverMonitoring()
            hoverWork?.cancel(); hoverWork = nil
            panel?.acceptsKeyFocus = false
            panel?.resignKey()
            windowHost.hide(animated: true, transitionContent: .depart)
            windowHost.whenSettled { [weak self] in
                guard let self, self.hidingExpandedForHover else { return }
                self.hidingExpandedForHover = false
                self.completesHiddenHoverCollapse = true
                self.collapse()
                self.completesHiddenHoverCollapse = false
            }
            return
        }
        let closeCapture = detachCaptureIfClosingOnCollapse()
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
        pinned = false
        hoverWork?.cancel(); hoverWork = nil
        if noticeExpanded { noticeWork?.cancel(); noticeWork = nil }
        // AppKit cancels active Core Animation layer animations when an NSPanel
        // resigns key mid-flight. Always release key focus BEFORE installing
        // the closing spring so shrinking never snaps or jitters on any Mac.
        panel?.acceptsKeyFocus = false
        panel?.resignKey()
        mutatePresentation(transitionContent: showsDictation ? .replace : expanded || peeking || noticeExpanded ? .dismiss : .none,
                           animatesPills: usesPillActivityDeck || fullscreenCompact) {
            if noticeExpanded { notice = nil; noticeExpanded = false }
            expanded = false
            showingCall = false
            openedByHover = false
            peeking = false
            selectedMetric = nil
            showingAppPanel = false
            showingSections = false
            sectionQuery = ""
            highlightedSection = nil
            sectionRow = 0
        }
        removeEventMonitors()
        syncVisibleConsumers()
        closeCapture?()
    }

    func toggle() { expanded ? collapse() : open() }

    func setMusicDetailsVisible(_ visible: Bool) {
        guard visible != musicDetailVisible else { return }
        mutatePresentation { musicDetailVisible = visible }
    }

    @discardableResult
    func showClipboard(toggle: Bool = false) -> Bool {
        guard acceptsUserInteraction, NotchSupport.routesClipboardWindow() else { return false }
        if toggle, expanded, selected == .clipboard, !showingAppPanel, !showingSections { collapse() }
        else { open(.clipboard) }
        return true
    }

    func hover(_ entered: Bool) {
        guard running, !suspended, !showsDictation else { removeHoverExitMonitors(); return }
        let point = NSEvent.mouseLocation
        if hidingExpandedForHover, !hoverState.suppressed, geometry.contains(point, in: geometry.collapsed),
           windowHost?.isConcealedForMissionControl == false {
            // The pointer returned before withdrawal finished: reverse the
            // current motion rather than waiting for the window to disappear.
            open(takeFocus: false)
            return
        }
        let wasInside = inside
        let showedPicker = showsCompactActivityPicker
        inside = hiddenUntilHover ? geometry.contains(point, in: geometry.collapsed)
            && windowHost?.isConcealedForMissionControl == false
            : windowHost?.containsHover(point) == true || pointerOverChildWindow(point)
#if VORSSAINT_DEVELOPMENT
        if inside && !wasInside { NotchHoverTrace.mark("native pointer entered") }
#endif
        hoverState.update(pointerInside: inside)
        let emphasize = inside && !hiddenInFullscreen && !hiddenUntilHover && !expanded && !peeking && !dragPlaceholder
            && notice == nil && captureControls == nil
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if hoverEmphasized != emphasize || showedPicker != showsCompactActivityPicker {
            hoverEmphasized = emphasize
            refreshPresentation()
        }
        syncHoverExitMonitoring(entered: entered, point: point)
        captureHover?(entered)
        if captureControls != nil {
            updateCaptureControlsHover(wasInside: wasInside)
            return
        }
        guard !pinned, !heldDrag, !keepsWorkingSurface else {
            hoverWork?.cancel(); hoverWork = nil
            // A dialog or menu keeps the island, not a banner the pointer left.
            if !inside { releaseNotification() }
            return
        }
        // Reading a notification is independent of the general island-hover
        // preference, and takes priority over the activity pill underneath it.
        if inside, holdsNotification, let id = notice?.notificationID {
            if let hoverWork, !hoverWork.isCancelled { return }
            holdNotification(id)
            return
        }
        // Start activity hover from the same native entry/move events as the
        // resting island. SwiftUI tracking can arrive later after layout or
        // context-menu updates; it remains a fallback, not the start clock.
        if usesPillActivityDeck, compactActivity != nil, !hiddenUntilHover, (!expanded || inside) {
            hoverWork?.cancel(); hoverWork = nil
            if inside, let activity = pillActivityUnderPointer() {
                hoverPillActivity(activity, entered: true)
            } else if let activity = hoveredPillActivity {
                hoverPillActivity(activity, entered: false)
            }
            if !inside { releaseNotification() }
            return
        }
        // Overlapping tracking areas can report the same presence repeatedly.
        // Keep the first deadline until the pointer actually crosses the boundary.
        if inside == wasInside, let hoverWork, !hoverWork.isCancelled { return }
        hoverWork?.cancel(); hoverWork = nil
        // The legacy picker needs an explicit choice. A hidden deck still
        // uses the global top-centre activation area to reveal itself.
        if showsCompactActivityPicker {
            if !inside { releaseNotification() }
            return
        }
        if inside {
            if holdsNotification, let id = notice?.notificationID { holdNotification(id); return }
            guard !hoverState.suppressed, (notice == nil || hiddenUntilHover), !expanded, !peeking, !dragPlaceholder,
                  opensOnHover else { return }
            if !hiddenInFullscreen, compactActivity != nil, compactActivityGeometry.compactActivityWingWidth > 0,
               !UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands) { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hoverWork = nil
                guard self.running, !self.suspended, self.inside, !self.hoverState.suppressed,
                      !self.expanded, !self.peeking, !self.pinned, !self.heldDrag, !self.keepsWorkingSurface,
                      !self.showsCompactActivityPicker,
                      self.captureControls == nil, (self.notice == nil || self.hiddenUntilHover), !self.dragPlaceholder,
                      self.opensOnHover,
                      self.windowHost?.blocksHoverReveal() == false,
                      self.geometry.contains(NSEvent.mouseLocation, in: self.hiddenUntilHover ? self.geometry.collapsed : self.surfaceSize) else { return }
                // Following the closed island ends as it opens or peeks.
                self.removeHoverExitMonitors()
                if UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands) {
                    self.open(takeFocus: false)
                } else {
                    self.mutatePresentation(transitionContent: .reveal) { self.peeking = true }
                    self.provideHapticFeedback()
                }
            }
            hoverWork = work
            let delay = geometry.floats ? NotchPillActivityLayout.hoverDelay
                : NotchSupport.sanitizedHoverDelay(UserDefaults.standard.double(forKey: DefaultsKey.notchHoverDelay))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else if holdsNotification
                    || NotchSupport.closesOnPointerExit(expanded: expanded, peeking: peeking, openedByHover: openedByHover) {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hoverWork = nil
                guard self.running, !self.suspended, !self.inside,
                      self.windowHost?.containsHover(NSEvent.mouseLocation) != true,
                      !self.pointerOverChildWindow(NSEvent.mouseLocation) else { return }
                self.releaseNotification()
                guard !self.pinned, !self.heldDrag, !self.keepsWorkingSurface, self.captureControls == nil,
                      !AssistiveKeyboard.ownsCocoaPoint(NSEvent.mouseLocation),
                      NotchSupport.closesOnPointerExit(expanded: self.expanded, peeking: self.peeking, openedByHover: self.openedByHover) else { return }
                self.collapse()
            }
            hoverWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (expanded || noticeExpanded ? NotchQuickAccessLayout.hoverExitDelay : 0.12), execute: work)
        }
    }

    /// AppKit reports hover from the mouse moves it receives, and those can
    /// stop while the pointer crosses the transparent margin around the
    /// floating controls. One can even carry another window's coordinates.
    /// An exit can then arrive with the pointer still in that margin and be
    /// the last report. From such an exit until AppKit reports the pointer
    /// again, every move is checked here, so leaving still closes the island.
    /// The closed island's hover emphasis has the same gap, and worse: a fast
    /// pass up through the top edge to a display above can report its exit
    /// while the pointer still touches the island, or no exit at all. So while
    /// the emphasis shows, moves are followed from the entry on. A pointer at
    /// rest costs nothing.
    private func syncHoverExitMonitoring(entered: Bool, point: CGPoint) {
        // A timed capture stays attached to the closed island until its timer
        // ends, and each followed move would tell it the pointer left, which
        // restarts its dismissal under a pointer that came back to reopen it.
        let watching = (hoverEmphasized && captureHover == nil
                || usesPillActivityDeck && compactActivity != nil && inside
                || !entered && NotchSupport.closesOnPointerExit(expanded: expanded, peeking: peeking, openedByHover: openedByHover))
            && captureControls == nil && !pinned && !heldDrag && !hiddenUntilHover && !keepsWorkingSurface
            // Once watching, a pointer that leaves and slips back unreported is still seen.
            && (!hoverExitMonitors.isEmpty || windowHost?.containsHover(point) == true)
        guard watching else { removeHoverExitMonitors(); return }
        guard hoverExitMonitors.isEmpty else { return }
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
            self?.hover(false)
        }) { hoverExitMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            self?.hover(false)
            return event
        }) { hoverExitMonitors.append(token) }
    }

    private func removeHoverExitMonitors() {
        hoverExitMonitors.forEach(NSEvent.removeMonitor)
        hoverExitMonitors.removeAll()
    }

    /// A mirrored banner the pointer can hold: on screen and not covered.
    /// Hidden mode keeps its notices out of reach, as the surface is not shown.
    private var holdsNotification: Bool {
        notice?.notificationID != nil && noticeCanPresent && !hiddenUntilHover
    }

    /// A mirrored banner waits under the pointer, as the native one does, and
    /// a deliberate hover opens its whole message in place.
    private func holdNotification(_ id: UUID) {
        noticeWork?.cancel(); noticeWork = nil
        guard !noticeExpanded, !hoverState.suppressed else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hoverWork = nil
            guard self.running, !self.suspended, self.inside, !self.hoverState.suppressed, !self.pinned, !self.heldDrag,
                  !self.keepsWorkingSurface, self.holdsNotification, self.notice?.notificationID == id, !self.noticeExpanded,
                  self.geometry.contains(NSEvent.mouseLocation, in: self.surfaceSize) else { return }
            self.mutatePresentation(transitionContent: .reveal, animatesPills: self.usesPillActivityDeck) {
                self.peeking = false; self.noticeExpanded = true
            }
            self.provideHapticFeedback()
        }
        hoverWork = work
        let delay = NotchSupport.sanitizedHoverDelay(UserDefaults.standard.double(forKey: DefaultsKey.notchHoverDelay))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Leaving closes an opened preview; a banner that was only held gets its
    /// full time again, so a quick pass over it never cuts it short.
    private func releaseNotification() {
        guard !mirrorHoldsNotification else { return }
        guard let notice, notice.notificationID != nil else { return }
        if noticeExpanded { dismissNotice() }
        else if noticeWork == nil { scheduleNoticeDismissal(after: notice.event.duration) }
    }

    private func syncNoticeWithPreferences() {
        guard let notice else { return }
        if !NotchSupport.routes(notice.event) || (notice.notificationID != nil && userHiddenUntilHover) {
            dismissNotice()
        }
    }

    private func scheduleNoticeDismissal(after duration: TimeInterval) {
        noticeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.dismissNotice() }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    var filteredSections: [NotchModule] {
        NotchSupport.filteredModules(modules, query: sectionQuery) { module in
            let language = L10n.shared.language
            let music = module == .music ? FeatureStrings.notch(language).music : ""
            return [module.title(language), module.rawValue, music].joined(separator: " ")
        }
    }

    func searchSections(_ query: String) {
        guard sectionQuery != query else { return }
        mutatePresentation {
            sectionQuery = query
            highlightedSection = filteredSections.first
        }
    }

    func toggleSections() {
        guard captureControls == nil, !heldDrag else { return }
        if showingSections {
            open(appPanel: showingAppPanel, metric: selectedMetric)
        } else {
            sectionQuery = ""
            // The gallery opens from its top, stepping only as far as the
            // current section's row.
            sectionRow = 0
            highlightedSection = selected
            open(appPanel: showingAppPanel, metric: selectedMetric, sections: true)
        }
    }

    private var sectionRowLimits: (rows: Int, visible: Int) {
        let count = filteredSections.count
        return (NotchSectionPaging.rows(count: count, columns: geometry.sectionColumns), geometry.sectionRows(count: count))
    }

    /// Keyboard moves and search results keep the highlighted tile's row in
    /// view, moving the gallery no further than that row needs.
    private func revealHighlightedSection() {
        guard let target = highlightedSection, let index = filteredSections.firstIndex(of: target) else { return }
        let limits = sectionRowLimits
        let row = NotchSectionPaging.revealing(row: index / max(1, geometry.sectionColumns), first: sectionRow,
                                               rows: limits.rows, visible: limits.visible)
        if row != sectionRow { sectionRow = row }
    }

    /// Rest the gallery on `row`, within the rows it has.
    func showSectionRow(_ row: Int) {
        let limits = sectionRowLimits
        let next = NotchSectionPaging.clamped(row, rows: limits.rows, visible: limits.visible)
        guard next != sectionRow else { return }
        sectionRow = next
        provideHapticFeedback()
    }

    func scrollSections(by rows: Int) { showSectionRow(sectionRow + rows) }

    private func handleSectionKey(_ event: NSEvent) -> Bool {
        guard showingSections,
              (panel?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 48, modifiers.isEmpty || modifiers == .shift {
            highlightedSection = NotchSupport.adjacentModule(to: highlightedSection, modules: filteredSections,
                                                             backwards: modifiers == .shift)
            return true
        }
        guard modifiers.isEmpty else { return false }
        if event.keyCode == 36 || event.keyCode == 76 {
            if let target = highlightedSection, filteredSections.contains(target) { select(target) }
            return true
        }
        let direction: QuickToolsSupport.GridDirection
        switch event.keyCode {
        case 123 where sectionQuery.isEmpty: direction = .left
        case 124 where sectionQuery.isEmpty: direction = .right
        case 125: direction = .down
        case 126: direction = .up
        default: return false
        }
        let sections = filteredSections
        guard !sections.isEmpty else { return true }
        // While typing, the side arrows keep editing the query and the
        // vertical pair steps through the matches in order.
        guard sectionQuery.isEmpty else {
            highlightedSection = NotchSupport.adjacentModule(to: highlightedSection, modules: sections,
                                                             backwards: direction == .up)
            return true
        }
        let index = highlightedSection.flatMap { sections.firstIndex(of: $0) } ?? 0
        highlightedSection = sections[QuickToolsSupport.gridIndex(after: index, count: sections.count,
                                                                   flow: .rows(columns: geometry.sectionColumns),
                                                                   direction: direction)]
        return true
    }

    /// The floating pad's tab shortcuts work on its page too. With one pad
    /// left, Command-W closes the island the way it hides the pad.
    private func handleScratchpadKey(_ event: NSEvent) -> Bool {
        guard selected == .scratchpad, !showingAppPanel, !showingSections, selectedMetric == nil else { return false }
        let pad = ScratchpadService.shared
        let commandOnly = event.modifierFlags.intersection([.command, .control, .option]) == .command
        let shift = event.modifierFlags.contains(.shift)
        guard let action = ScratchpadFocusedShortcut.action(charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                                                               commandOnly: commandOnly,
                                                               shift: shift,
                                                               canCreatePad: pad.canCreatePad,
                                                               canClosePad: pad.canClosePad) else {
            // At the tab limit Command-T still belongs to the pad, not the text.
            return commandOnly && !shift && event.charactersIgnoringModifiers?.lowercased() == "t"
        }
        switch action {
        case .createPad: pad.createPad(defaultName: FeatureStrings.scratchpad(L10n.shared.language).pageTitle)
        case .closeSelectedPad: scratchpadCloseSerial += 1
        case .hidePad: collapse()
        case .find: requestScratchpadFind(.showFindInterface)
        case .findNext: requestScratchpadFind(.nextMatch)
        case .findPrevious: requestScratchpadFind(.previousMatch)
        }
        return true
    }

    /// The editor lives in the view, so the request goes out as a serial and
    /// the view reads which of the finder's actions it was for.
    private func requestScratchpadFind(_ action: NSTextFinder.Action) {
        scratchpadFindAction = action
        scratchpadFindSerial += 1
    }

    private func handleClipboardPasteKey(_ event: NSEvent) -> Bool {
        guard selected == .clipboard, !showingAppPanel, !showingSections, selectedMetric == nil else { return false }
        let commandOnly = event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
        guard let index = NotchClipboardPastePress.index(keyCode: event.keyCode, commandOnly: commandOnly)
        else { return false }
        clipboardPastePress = NotchClipboardPastePress(serial: (clipboardPastePress?.serial ?? 0) &+ 1, index: index)
        return true
    }

    func activateQuickAction(_ action: NotchQuickAction) {
        guard NotchSupport.isEnabled(), action.isAvailable() else { return }
        switch action {
        case .explore: toggleSections()
        case .settings: openSettings()
        case .pin: pinned.toggle()
        case .module(let module): select(module)
        case .control(let item):
            switch item {
            case .keepAwake: KeepAwakeManager.shared.toggle()
            case .microphone: MicMuteService.shared.toggle()
            case .screenshot: perform { ScreenshotService.shared.capture() }
            case .recording: perform { ScreenRecorderService.shared.toggle() }
            case .speedTest: showMetric(.network)
            case .panel: openAppPanel()
            case .mixer: select(.mixer)
            case .music: select(.music)
            case .timer: select(.timer)
            case .calendar: select(.calendar)
            case .agents: select(.agents)
            case .commandBar: perform { CommandBarService.shared.show() }
            case .scratchpad: openScratchpad()
            case .volume, .brightness: select(.controls)
            case .dictate: DictationService.shared.toggle()
            case .clipboardHistory: perform { ClipboardHistoryService.shared.showHistoryWindow() }
            case .cameraPreview: perform { CameraPreviewService.shared.show() }
            default:
                if let module = item.destinationModule { select(module) }
                else if item.usesUtilityHost { openLauncherUtility(item) }
            }
        }
    }

    private func openLauncherUtility(_ control: NotchControlItem) {
        guard let utility = QuickLauncherItem(rawValue: control.rawValue) else { return }
        // Both extension buttons and Control Center use this same execution path.
        // Hosted utilities keep their normal quick-panel routing and lifecycle.
        QuickLauncherService.shared.show()
        QuickLauncherService.shared.run(utility)
    }

    func select(_ module: NotchModule) {
        guard modules.contains(module) else { return }
        open(module)
    }

    /// The pad lives in the island when its page is on; otherwise the
    /// shortcut opens the floating pad as it always did.
    func openScratchpad() {
        if !showScratchpad() { perform { ScratchpadService.shared.show() } }
    }

    @discardableResult
    func showScratchpad(toggle: Bool = false) -> Bool {
        guard NotchSupport.routesScratchpad(), acceptsUserInteraction else { return false }
        if toggle, expanded, selected == .scratchpad, !showingAppPanel, !showingSections,
           selectedMetric == nil, panel?.isKeyWindow == true { collapse() }
        else { open(.scratchpad) }
        return true
    }

    func openAppPanel(toggle: Bool = false) {
        if toggle, expanded, showingAppPanel, !showingSections { collapse(); return }
        MenuPanelFocus.shared.showNormalPanel()
        open(.controls, appPanel: true)
        // The toggling route is the menu bar's. Opened from there, the panel
        // has nothing behind it and closes on Escape, like the menu panel.
        if toggle { detailHasPage = false }
    }

    func openQuickPanel(toggle: Bool = false) -> Bool {
        guard NotchSupport.routesQuickPanel(), acceptsUserInteraction else { return false }
        if toggle, expanded, selected == .tools, !showingSections { collapse() }
        else { open(.tools) }
        return true
    }

    func openShelf(toggle: Bool = false) -> Bool {
        guard NotchSupport.routesShelf(), acceptsUserInteraction else { return false }
        if toggle, expanded, selected == .files, !showingSections { collapse() }
        else { open(.files) }
        return true
    }

    func showMetric(_ metric: MetricDetailKind, toggle: Bool = false) {
        guard metricIsAvailable(metric) else { return }
        if toggle, expanded, selectedMetric == metric, !showingSections { collapse(); return }
        open(.system, metric: metric)
        // A metric opened from its menu bar item closes on Escape, like the popover.
        if toggle { detailHasPage = false }
    }

    /// Fan Control is a single card, so its detail fits the card instead of
    /// opening a tall, mostly empty page. A taller card still scrolls in it.
    func updateFanDetailHeight(_ height: CGFloat) {
        guard expanded, selectedMetric == .fan, !showingAppPanel, !showingSections,
              height.isFinite, height > 0 else { return }
        let measured = ceil(height)
        guard fanDetailHeight != measured else { return }
        fanDetailHeight = measured
        refreshPresentation()
    }

    func goBack() {
        let changesPresentation = selectedMetric != nil || showingAppPanel
        mutatePresentation(transitionContent: changesPresentation ? .replace : .none) { selectedMetric = nil; showingAppPanel = false }
        syncVisibleConsumers()
        if changesPresentation { provideHapticFeedback() }
    }

    /// Escape steps back one level: a detail returns to its page as the Back
    /// button does, a page closes the layer it shows, and the island closes
    /// once nothing lies behind.
    private func stepBack() {
        guard captureControls == nil, !heldDrag else { return }
        if showingAppPanel || selectedMetric != nil {
            if detailHasPage { goBack() } else { collapse() }
        } else if let close = pageLayers[selected] {
            close()
        } else {
            collapse()
        }
    }

    /// A page reports the layer it shows over its content with how to close
    /// it, and nil once the layer or the page is gone.
    func setPageLayer(_ module: NotchModule, close: (() -> Void)?) {
        pageLayers[module] = close
    }

    func provideHapticFeedback() {
        guard acceptsUserInteraction, panel?.isVisible == true, NotchSupport.usesHapticFeedback() else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
    }

    func fileDragChanged(_ active: Bool, internalDrag: Bool = false) {
        guard running, !suspended, !showsDictation, internalDrag || NotchSupport.routesShelf() else { return }
        heldDrag = active && internalDrag
        if active, !internalDrag, NotchSupport.revealsShelfDrag(), !expanded {
            mutatePresentation { dragPlaceholder = true; peeking = false }
        } else if !active {
            mutatePresentation { dragPlaceholder = false }
            inside = windowHost?.containsHover(NSEvent.mouseLocation) == true
            if !inside, !pinned { hover(false) }
        }
    }

    func presentCaptureControls(_ options: ScreenCaptureSelectionOptions, cancel: @escaping () -> Void) {
        guard acceptsSystemFeedback else { cancel(); return }
        let closeCapture = detachCaptureIfClosingOnCollapse()
        pinned = false
        captureControlsCancel = cancel
        captureControls = options
        // The controls wait compact around the camera, clear of what is being
        // captured, and open while the pointer rests on them.
        captureControlsCollapsed = true
        captureSelectionInProgress = false
        options.onSelectionProgressChange = { [weak self, weak options] active in
            guard let self, let options, self.captureControls === options else { return }
            self.setCaptureSelectionInProgress(active)
        }
        captureControlsSubscription = options.$selectedTool.dropFirst()
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.refreshPresentation()
                self?.updateCaptureControlsClickThrough()
                self?.scheduleCaptureControlsCollapse()
            }
        expanded = false
        showingSections = false
        peeking = false
        notice = nil
        noticeExpanded = false
        hoverWork?.cancel()
        removeEventMonitors()
        panel?.acceptsKeyFocus = true
        panel?.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        refreshPresentation()
        // A pointer already resting there has not hovered them; it leaves and
        // comes back before they open.
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
        panel?.orderFrontRegardless()
        panel?.makeKey()
        installCaptureControlsClickThrough()
        syncVisibleConsumers()
        closeCapture?()
    }

    func collapseCaptureControls() {
        guard captureControls != nil else { return }
        captureControlsWork?.cancel(); captureControlsWork = nil
        hoverWork?.cancel(); hoverWork = nil
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
        captureControls?.hasFocusedControl = false
        captureControlsCollapsed = true
        refreshPresentation(animated: !captureSelectionInProgress)
        updateCaptureControlsClickThrough()
    }

    func expandCaptureControls() {
        guard captureControls != nil, !captureSelectionInProgress else { return }
        hoverWork?.cancel(); hoverWork = nil
        hoverState.open()
        captureControlsCollapsed = false
        refreshPresentation()
        panel?.makeKey()
        updateCaptureControlsClickThrough()
    }

    private func setCaptureSelectionInProgress(_ active: Bool) {
        guard captureControls != nil else { return }
        captureSelectionInProgress = active
        if active { collapseCaptureControls() }
        else {
            refreshPresentation()
            updateCaptureControlsClickThrough()
        }
    }

    /// Open controls close soon after the pointer leaves them. Opened with the
    /// pointer elsewhere, from the keyboard, they wait long enough for a
    /// control to take focus, which then keeps them open.
    func scheduleCaptureControlsCollapse(after delay: TimeInterval = 3) {
        captureControlsWork?.cancel(); captureControlsWork = nil
        guard let options = captureControls, !captureControlsCollapsed, !captureSelectionInProgress,
              !options.hasFocusedControl, !inside else { return }
        let work = DispatchWorkItem { [weak self, weak options] in
            guard let self, let options, self.captureControls === options else { return }
            self.captureControlsWork = nil
            guard !self.captureControlsCollapsed, !self.captureSelectionInProgress,
                  !options.hasFocusedControl, !self.trackingMenu,
                  self.panel?.attachedSheet == nil,
                  self.windowHost?.containsHover(NSEvent.mouseLocation) != true else { return }
            self.collapseCaptureControls()
        }
        captureControlsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func updateCaptureControlsHover(wasInside: Bool) {
        guard let options = captureControls, !captureSelectionInProgress else { return }
        if !captureControlsCollapsed {
            if inside {
                captureControlsWork?.cancel(); captureControlsWork = nil
            } else if wasInside {
                // Leaving closes them, as it closes an island opened by hover.
                scheduleCaptureControlsCollapse(after: NotchQuickAccessLayout.hoverExitDelay)
            } else if captureControlsWork == nil {
                scheduleCaptureControlsCollapse()
            }
            return
        }
        if inside == wasInside, let hoverWork, !hoverWork.isCancelled { return }
        hoverWork?.cancel(); hoverWork = nil
        guard inside, !hoverState.suppressed else { return }
        let work = DispatchWorkItem { [weak self, weak options] in
            guard let self, let options, self.captureControls === options else { return }
            self.hoverWork = nil
            guard self.captureControlsCollapsed, !self.captureSelectionInProgress,
                  !self.hoverState.suppressed,
                  self.windowHost?.containsHover(NSEvent.mouseLocation) == true else { return }
            self.expandCaptureControls()
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// The capture-controls window covers the top center of the screen, over
    /// the selection surface. Only its visible controls should catch the
    /// mouse; everywhere else the click falls through to the selection beneath,
    /// so a region under the notch can still be dragged or a window clicked.
    private func updateCaptureControlsClickThrough() {
        guard let panel, captureControls != nil else { return }
        let point = NSEvent.mouseLocation
        // A collapsing animation still reserves the old window frame. Only
        // the compact target should own clicks while that space is released.
        let overControls = !captureSelectionInProgress && windowHost?.contains(point) == true
            && (!captureControlsCollapsed || windowHost?.containsHover(point) == true)
        windowHost?.setMouseEventsIgnored(!overControls)
        // While the panel catches the mouse it is the window under the pointer
        // across its whole frame, transparent parts included, so it must be the
        // one reporting the move that leaves the controls; otherwise the next
        // click there would be swallowed. Away from the controls the selection
        // surface reports every move itself, and the panel stays quiet.
        if panel.acceptsMouseMovedEvents != overControls { panel.acceptsMouseMovedEvents = overControls }
        hover(overControls)
    }

    private func installCaptureControlsClickThrough() {
        guard captureControlsMonitors.isEmpty else { return }
        // The selection surface below is this app's own window and already
        // tracks the pointer, so a local monitor sees every move that could
        // reach a control. A global monitor would add a second, system-wide
        // stream of every move at the mouse's full rate, and asking the key
        // panel for moved events on top of that starved the selector: with
        // both installed it received fewer events and trailed the pointer.
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged,
                                            .rightMouseDragged, .otherMouseDragged]
        if let token = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            self?.updateCaptureControlsClickThrough(); return event
        }) { captureControlsMonitors.append(token) }
        updateCaptureControlsClickThrough()
    }

    private func removeCaptureControlsClickThrough() {
        captureControlsMonitors.forEach(NSEvent.removeMonitor)
        captureControlsMonitors.removeAll()
        windowHost?.setMouseEventsIgnored(false)
        panel?.acceptsMouseMovedEvents = false
    }

    private func missionControlDidRestore() {
        if captureControls != nil { updateCaptureControlsClickThrough() }
        else { hover(windowHost?.containsHover(NSEvent.mouseLocation) == true) }
        // A pointer that crossed displays during Mission Control is followed now.
        schedulePointerFollow()
    }

    func endCaptureControls() {
        guard captureControls != nil else { return }
        captureControlsWork?.cancel(); captureControlsWork = nil
        hoverWork?.cancel(); hoverWork = nil
        captureControls?.onSelectionProgressChange = nil
        geometry.compactSideRoom = nil
        captureControls = nil
        captureControlsCollapsed = false
        captureSelectionInProgress = false
        captureControlsSubscription = nil
        captureControlsCancel = nil
        removeCaptureControlsClickThrough()
        panel?.level = NotchPanel.normalLevel
        panel?.acceptsKeyFocus = false
        panel?.resignKey()
        refreshPresentation()
        syncVisibleConsumers()
    }

    func cancelCaptureControls() { captureControlsCancel?() }

    func openSettings() {
        collapse()
        SettingsRouter.shared.request(FeatureSettingsDestination(.notch))
        (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
    }

    /// Opens the Dynamic Island settings on one section's options.
    func openSettings(showing module: NotchModule) {
        if module == .agents {
            collapse()
            SettingsRouter.shared.request(FeatureSettingsDestination(.agents))
            (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
            return
        }
        if module == .teleprompter {
            collapse()
            SettingsRouter.shared.request(FeatureSettingsDestination(.teleprompter))
            (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
            return
        }
        SettingsRouter.shared.notchModule = module
        openSettings()
    }

    func perform(_ action: @escaping () -> Void) {
        collapse()
        if let windowHost { windowHost.whenSettled(action) }
        else { DispatchQueue.main.async(execute: action) }
    }

    var canAcceptFileDrop: Bool {
        acceptsUserInteraction && captureControls == nil && modules.contains(.files)
            && AppFeature.shelf.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.shelfEnabled)
    }

    func beginFileDrop(_ pasteboard: NSPasteboard) {
        guard canAcceptFileDrop else { return }
        choosingFileDropDestination = NotchFileToolsService.shared.mediaDropContent(for: pasteboard) != nil
        targetsMediaDrop = false
        open(.files, takeFocus: false)
    }

    @discardableResult
    func updateFileDrop(at point: CGPoint) -> Bool {
        let targeted = choosingFileDropDestination
            && NotchFileToolsSupport.mediaDropArea(in: expandedGeometry, size: surfaceSize).contains(point)
        if targetsMediaDrop != targeted { targetsMediaDrop = targeted }
        return !targeted || NotchFileToolsService.shared.canAcceptMediaDrop
    }

    func endFileDrop() {
        let changed = choosingFileDropDestination
        if changed { choosingFileDropDestination = false }
        if targetsMediaDrop { targetsMediaDrop = false }
        if changed, acceptsUserInteraction { refreshPresentation() }
    }

    func keepFileInteractionOpen(_ active: Bool) {
        fileInteractionActive = active
        hover(false)
    }

    func accept(_ pasteboard: NSPasteboard) -> Bool {
        defer { endFileDrop() }
        guard canAcceptFileDrop else { return false }
        let optimize = choosingFileDropDestination && targetsMediaDrop
        let accepted = optimize
            ? NotchFileToolsService.shared.openMediaDrop(pasteboard)
            : ShelfService.shared.acceptDrop(pasteboard: pasteboard)
        if accepted {
            heldDrag = false
            dragPlaceholder = false
            if !optimize { NotchFileToolsService.shared.hideMedia() }
            open(.files)
        }
        return accepted
    }

    func presentTimerCompletion(_ completion: NotchNotice) {
        guard acceptsSystemFeedback, modules.contains(.timer), !hasCallActivity,
              captureControls == nil, !heldDrag, !keepsWorkingSurface else {
            show(completion)
            return
        }
        open(.timer, takeFocus: false, feedback: false, automatic: true)
    }

    @discardableResult
    func show(_ incoming: NotchNotice) -> Bool {
        guard !showsDictation, showsSystemFeedback, NotchSupport.routes(incoming.event),
              NotchSupport.shouldReplace(notice?.event, with: incoming.event, held: noticeExpanded) else { return false }
        noticeWork?.cancel(); noticeWork = nil
        var incoming = incoming
        if incoming.notification != nil, let shown = notice, shown.notification != nil, noticeCanPresent, !noticeExpanded {
            incoming.minimumWingWidth = shown.preferredWingWidth
        }
        let keepsPreview = noticeExpanded && incoming.notificationID != nil
            && windowHost?.containsHover(NSEvent.mouseLocation) == true
        // Slider and key bursts only replace the displayed value. They never
        // restart a window resize or enqueue another layout animation.
        let transition: NotchContentTransition = !noticeCanPresent ? .none
            : notice == nil ? .reveal : notice?.event != incoming.event || noticeExpanded ? .replace : .none
        mutatePresentation(transitionContent: transition, animatesPills: usesPillActivityDeck) {
            notice = incoming
            noticeExpanded = keepsPreview
        }
        // A banner arriving under the pointer is held at once, whether the
        // pointer was already inside or an opening was pending.
        if let id = incoming.notificationID, holdsNotification, windowHost?.containsHover(NSEvent.mouseLocation) == true {
            hoverWork?.cancel(); hoverWork = nil
            inside = true
            holdNotification(id)
        } else {
            scheduleNoticeDismissal(after: incoming.event.duration)
        }
        return true
    }

    func activateNotice(_ selectedNotice: NotchNotice) {
        guard notice == selectedNotice else { return }
        if let id = selectedNotice.notificationID {
            guard NotchNotificationService.shared.openingID == nil else { return }
            // The pointer stays where the banner was; like a click on the
            // island itself, this must not turn into a hover opening.
            settleNotificationHover()
            NotchNotificationService.shared.open(id) { [weak self] result in
                guard let self else { return }
                if self.notice?.notificationID == id { self.dismissNotice() }
                if result == .unavailable || result == .uncertain { self.open(.notifications) }
            }
            return
        }
        open(selectedNotice.event == .download ? .downloads : selectedNotice.event == .timer ? .timer
             : selectedNotice.event == .accessory ? .system : selectedNotice.event == .systemNotification ? .notifications
             : selectedNotice.event == .clipboard ? .clipboard : selectedNotice.event == .agents ? .agents
             : selectedNotice.event == .track ? .music : selectedNotice.event == .microphone ? .mixer
             : selectedNotice.event == .watch ? .watch : .controls)
    }

    /// Skipping through songs, or a title that lands before its artist, shows
    /// one notice for where playback settles. Until then the compact strip
    /// keeps the song it showed.
    private func scheduleTrackNotice() {
        trackWork?.cancel()
        if heldMusic == nil, let presentedMusic { heldMusic = presentedMusic }
        // With no song on the strip, as after a long gap between songs, the
        // new one waits too, so the notice is still where it first appears.
        if heldMusic == nil { awaitsTrackNotice = true }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.trackWork = nil
            // Released once the notice covers the strip, or when none can.
            defer { self.releaseTrackHold() }
            // The open island already shows the song, or holds something else
            // the person is doing.
            guard !self.expanded, !self.peeking, !self.dragPlaceholder, self.captureControls == nil,
                  !(self.isPlayerActive && NotchSupport.hidesMusicWhenPlayerActive()),
                  let playback = NotchMusicService.shared.playback, playback.isPlaying,
                  let title = playback.track.title, !title.isEmpty else { return }
            self.show(NotchNotice(event: .track, title: title, detail: playback.track.artist ?? "",
                                  symbol: "music.note"))
        }
        trackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// The reading that ends the song names nothing, another player's song or
    /// the next one paused. Held, the strip leaves as the song it showed, and
    /// its hiding ends the hold.
    private func holdEndingTrack() {
        if heldMusic == nil, let presentedMusic { heldMusic = presentedMusic }
    }

    /// The closed island turns to the live song. A song that waited for its
    /// notice appears now, unless a notice covers it, and the menu room is
    /// read again for the strip it brings.
    private func releaseTrackHold() {
        if heldMusic != nil { heldMusic = nil }
        guard awaitsTrackNotice else { return }
        awaitsTrackNotice = false
        syncMenuSpaceMonitoring()
        if notice == nil { refreshPresentation() }
    }

    @discardableResult
    func showFocus(_ state: NotchFocusState) -> Bool {
        guard NotchSupport.routes(.focus) else { return false }
        return show(NotchNotice(event: .focus,
                                title: state.name,
                                detail: state.isActive ? "On" : "Off",
                                symbol: state.symbol,
                                focusState: state))
    }

    private func showLevelNotice(_ incoming: NotchNotice) -> Bool {
        if acceptsLockScreenLevelFeedback, NotchSupport.routes(incoming.event) {
            return NotchLockScreenService.shared.showLevelFeedback(incoming)
        }
        return show(incoming)
    }

    func showBrightness(_ level: Double) -> Bool {
        let text = FeatureStrings.notch(L10n.shared.language)
        return showLevelNotice(NotchNotice(event: .brightness, title: text.brightness,
                                           detail: "\(BrightnessSupport.wholePercent(level))%",
                                           symbol: "sun.max.fill", level: level))
    }

    @discardableResult
    func showKeyboardLight(_ level: Double) -> Bool {
        guard level.isFinite, (0...1).contains(level) else { return false }
        return showLevelNotice(NotchNotice(event: .keyboardLight,
                                           title: FeatureStrings.brightness(L10n.shared.language).keyboardLight,
                                           detail: "\(BrightnessSupport.wholePercent(level))%",
                                           symbol: "keyboard", level: level))
    }

    /// The microphone switch reports here the way the volume does: its mark
    /// on one side of the camera, what happened on the other. False leaves
    /// the confirmation to its own panel.
    @discardableResult
    func showMicrophone(muted: Bool) -> Bool {
        // Only the closed island draws this notice. While it is open or busy
        // the floating confirmation keeps the job.
        guard noticeCanPresent else { return false }
        let text = L10n.shared.s
        return show(NotchNotice(event: .microphone, title: "",
                                detail: muted ? text.micMutedHUD : text.micUnmutedHUD,
                                symbol: muted ? "mic.slash.fill" : "mic.fill"))
    }

    /// A partial result is confirmed by the floating panel alone, so the
    /// notice left by the press before it must not contradict the warning.
    func retractMicrophoneNotice() {
        guard notice?.event == .microphone else { return }
        dismissNotice()
    }

    /// The close button of a held preview also takes the message out of the
    /// inbox, like the close button of the inbox row.
    func dismissNotification(_ selectedNotice: NotchNotice) {
        guard notice == selectedNotice, let id = selectedNotice.notificationID else { return }
        settleNotificationHover()
        NotchNotificationService.shared.dismiss(id)
        dismissNotice()
    }

    private func settleNotificationHover() {
        hoverWork?.cancel(); hoverWork = nil
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
    }

    private func dismissNotice() {
        mirrorNotificationHoverWork.values.forEach { $0.cancel() }
        mirrorNotificationHoverWork.removeAll()
        noticeWork?.cancel(); noticeWork = nil
        endDeparture()
        let transition: NotchContentTransition = notice == nil || !noticeCanPresent ? .none
            : noticeExpanded ? .dismiss : .depart
        let departing = transition == .depart ? notice : nil
        mutatePresentation(transitionContent: transition, animatesPills: usesPillActivityDeck) {
            departingNotice = departing
            notice = nil
            noticeExpanded = false
        }
        guard departingNotice != nil else { return }
        // Without motion the host hides the content at once; so does the view.
        guard windowHost?.departsContent == true else { endDeparture(); return }
        let work = DispatchWorkItem { [weak self] in self?.endDeparture() }
        departureWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMotion.departureHidden, execute: work)
    }

    private func endDeparture() {
        departureWork?.cancel(); departureWork = nil
        guard departingNotice != nil else { return }
        departingNotice = nil
        windowHost?.finishDeparture()
    }

    private var noticeCanPresent: Bool {
        !showsDictation && !expanded && !dragPlaceholder && captureControls == nil
    }

    func presentCapture(id: UUID, content: AnyView, actions: AnyView? = nil, height: CGFloat,
                        takeFocus: Bool, closeOnCollapse: Bool, fallback: @escaping () -> Void,
                        close: @escaping () -> Void, hover: @escaping (Bool) -> Void) -> Bool {
        guard acceptsSystemFeedback, NotchSupport.routes(.capture) else { return false }
        let keepOpen = expanded && pinned
        captureID = id
        captureContentHeight = height
        captureContent = content
        captureActions = actions
        captureFallback = fallback
        captureClose = close
        captureHover = hover
        captureClosesOnCollapse = closeOnCollapse
        open(.captures, pinned: keepOpen,
             takeFocus: takeFocus, feedback: false)
        captureHover?(inside)
        return true
    }

    func updateCaptureHeight(id: UUID, height: CGFloat) {
        guard captureID == id, captureContent != nil, height.isFinite, height > 0,
              captureContentHeight != height else { return }
        captureContentHeight = height
        refreshPresentation()
    }

    func isCaptureVisible(id: UUID) -> Bool {
        acceptsSystemFeedback && expanded && selected == .captures
            && !showingAppPanel && !showingSections && selectedMetric == nil
            && captureControls == nil && captureID == id && captureContent != nil
    }

    func removeCapture(id: UUID) {
        guard captureID == id else { return }
        clearCapture()
        if expanded, selected == .captures, !showingSections {
            if pinned { refreshPresentation() }
            else { collapse() }
        }
    }

    private func clearCapture() {
        captureID = nil
        captureContent = nil
        captureActions = nil
        captureContentHeight = nil
        captureFallback = nil
        captureClose = nil
        captureHover = nil
        captureClosesOnCollapse = false
    }

    /// Persistent captures must detach before their close callback runs so a
    /// replaced island surface cannot be collapsed again by that callback.
    /// Timed captures remain attached to their existing dismissal timer.
    private func detachCaptureIfClosingOnCollapse() -> (() -> Void)? {
        guard captureClosesOnCollapse else { return nil }
        let close = captureClose
        clearCapture()
        return close
    }

    private func mutatePresentation(transitionContent: NotchContentTransition = .none,
                                    animatesPills: Bool = false, _ change: () -> Void) {
        let motion = animatesPills && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = !motion
        withTransaction(transaction, change)
        refreshPresentation(transitionContent: transitionContent)
    }

    private func finishMusicDeparture() {
        musicDepartureWork?.cancel(); musicDepartureWork = nil
        guard departingMusic != nil else { return }
        departingMusic = nil
        if windowHost?.departsContent == true { windowHost?.finishDeparture() }
    }

    private func compactMusicTransition(_ requested: NotchContentTransition, animated: Bool) -> NotchContentTransition {
        if showsDictation {
            let wasDeparting = departingMusic != nil
            finishMusicDeparture()
            presentedMusic = nil
            return wasDeparting && requested == .none ? .reveal : requested
        }
        let musicVisible = compactMusicIsVisible
        let canKeepDeparting = !musicVisible && compactActivity == nil && !expanded && !peeking
            && notice == nil && !dragPlaceholder && captureControls == nil && !showsDictation
        if departingMusic != nil {
            if canKeepDeparting && requested == .none && animated
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .none }
            musicDepartureWork?.cancel(); musicDepartureWork = nil
            departingMusic = nil
            // A new presentation must replace the departure's forward-filled mask.
            return requested == .none ? (animated ? .reveal : .replace) : requested
        }
        guard requested == .none, animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              panel?.isVisible == true, let presentedMusic, !musicVisible else { return requested }
        if canKeepDeparting {
            // A held track is the one on screen.
            departingMusic = heldMusic ?? presentedMusic
            return .depart
        }
        // Another compact activity took the same place as the disappearing track.
        return !expanded && !peeking && compactActivity != nil && notice == nil ? .replace : requested
    }

    private func rememberPresentedMusic(playback: NotchPlayback?, artwork: NSImage?, tint: NotchArtworkTint?) {
        guard compactMusicIsVisible, panel?.isVisible == true, let playback else {
            presentedMusic = nil
            // Whatever hid the strip ends the hold; it comes back with the live song.
            if heldMusic != nil { heldMusic = nil }
            return
        }
        presentedMusic = NotchCompactMusicSnapshot(playback: playback, artwork: artwork,
                                                  tint: tint, geometry: compactActivityGeometry)
    }

    private struct MusicPlaybackStateToken: Equatable {
        let hasPlayback: Bool
        let isPlaying: Bool
        let pid: Int32?
        let bundle: String?
    }

    private var wasMusicPlaying = false
    private var lastPlayingPID: Int32?
    private var lastPlayingBundle: String?

    private func isSamePlayer(pid: Int32?, bundle: String?) -> Bool {
        NotchMusicSupport.isSamePlayer(pid: pid, bundle: bundle, lastPID: lastPlayingPID, lastBundle: lastPlayingBundle)
    }

    private func handleMusicPlaybackState(hasPlayback: Bool, isPlaying: Bool, pid: Int32?, bundle: String?) {
        let isSame = isSamePlayer(pid: pid, bundle: bundle)
        let transitionedFromPlaying = NotchMusicSupport.shouldHoldPause(
            isPlaying: isPlaying, wasPlaying: wasMusicPlaying, isSamePlayer: isSame, hasPlayback: hasPlayback
        )

        if isPlaying {
            wasMusicPlaying = true
            lastPlayingPID = pid
            lastPlayingBundle = bundle
            musicPauseHoldWork?.cancel()
            musicPauseHoldWork = nil
            if isMusicPausedHolding {
                isMusicPausedHolding = false
                objectWillChange.send()
            }
        } else if hasPlayback && transitionedFromPlaying {
            wasMusicPlaying = false
            guard !session.locked, !session.sleeping, !session.displaysSleeping else {
                musicPauseHoldWork?.cancel()
                musicPauseHoldWork = nil
                isMusicPausedHolding = false
                lastPlayingPID = nil
                lastPlayingBundle = nil
                return
            }
            let timeout = NotchSupport.pauseTimeout()
            if timeout > 0 {
                isMusicPausedHolding = true
                musicPauseHoldWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.isMusicPausedHolding = false
                    self.musicPauseHoldWork = nil
                    self.lastPlayingPID = nil
                    self.lastPlayingBundle = nil
                    self.syncMenuSpaceMonitoring()
                    self.objectWillChange.send()
                    self.refreshPresentation()
                }
                musicPauseHoldWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
            } else {
                musicPauseHoldWork?.cancel()
                musicPauseHoldWork = nil
                isMusicPausedHolding = false
                lastPlayingPID = nil
                lastPlayingBundle = nil
            }
        } else if !isPlaying && !transitionedFromPlaying {
            if !isMusicPausedHolding {
                musicPauseHoldWork?.cancel()
                musicPauseHoldWork = nil
                lastPlayingPID = nil
                lastPlayingBundle = nil
            } else if !isSame {
                // When PID changes away from the player that was paused/playing,
                // dismiss the pause-holding state immediately so an already-paused
                // player does not appear as an expanded notch.
                musicPauseHoldWork?.cancel()
                musicPauseHoldWork = nil
                isMusicPausedHolding = false
                lastPlayingPID = nil
                lastPlayingBundle = nil
                objectWillChange.send()
            }
            wasMusicPlaying = false
        } else {
            wasMusicPlaying = false
            lastPlayingPID = nil
            lastPlayingBundle = nil
            musicPauseHoldWork?.cancel()
            musicPauseHoldWork = nil
            if isMusicPausedHolding {
                isMusicPausedHolding = false
                objectWillChange.send()
            }
        }
    }

    func refreshPresentation(animated: Bool = true, transitionContent: NotchContentTransition = .none) {
        if hidingExpandedForHover {
            windowHost?.hide(animated: animated, transitionContent: .depart)
            return
        }
        let configuration = NotchQuickAccessConfiguration.current()
        if configuredQuickAccess != configuration {
            objectWillChange.send()
            configuredQuickAccess = configuration
        }
        activitySelection.reconcile(available: compactActivities)
        if fullscreenCompact {
            finishMusicDeparture()
            presentedMusic = nil
        }
        syncHiddenHoverMonitoring()
        // Closing, or a notice ending, can leave the island at rest away from
        // a pointer that has not moved since; it follows it then. The copies
        // on other displays follow what it shows closed.
        defer {
            schedulePointerFollow()
            syncMirrors()
            if !weeklyReminderNotices.isEmpty, weeklyReminderWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    self?.weeklyReminderWork = nil
                    self?.presentNextWeeklyReminder()
                }
                weeklyReminderWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + NotchMotion.departureHidden, execute: work)
            }
        }
        if !showsDictation && (hiddenUntilHover || (captureControls != nil && captureSelectionInProgress)) {
            finishMusicDeparture()
            presentedMusic = nil
            // Hiding the strip ends a hold, as rememberPresentedMusic does, so
            // a song held as it ended never comes back over the next one.
            if heldMusic != nil { heldMusic = nil }
            if hiddenUntilHover { windowHost?.hide(animated: animated, transitionContent: transitionContent) }
            else { panel?.orderOut(nil) }
            removeScreenEdgeClickMonitors()
            return
        }
        let open = expanded || peeking || notice != nil || dragPlaceholder || captureControls != nil || showsDictation || hasCallActivity
        guard open || (!hiddenAtRestInFullscreen && (geometry.isNotched || geometry.floats || geometry.compactSideRoom != nil)) else {
            finishMusicDeparture()
            presentedMusic = nil
            if heldMusic != nil { heldMusic = nil }
            windowHost?.hide(animated: animated, transitionContent: transitionContent)
            removeScreenEdgeClickMonitors()
            return
        }
        expandedViewLayout = expanded ? NotchExpandedViewLayout(geometry: expandedGeometry, size: expandedSize) : nil
        let access = expandedQuickAccess
        let size = surfaceSize
        let contentTransition = usesPillActivityDeck || fullscreenCompact ? NotchContentTransition.none
            : compactMusicTransition(transitionContent, animated: animated)
        windowHost?.animatesContentArrival = !noticeCanPresent || !geometry.isNotched || notice?.isLevelFeedback != true
        if captureControls == nil {
            // A simulated cutout yields to the menu bar when it reappears in full screen.
            panel?.level = hiddenInFullscreen && !geometry.isNotched && !NotchSupport.coversMenus()
                ? NotchPanel.fullscreenLevel : NotchPanel.normalLevel
        }
        // Preferences can change computed dimensions without publishing a
        // service property. Update SwiftUI's layout along with the native host.
        if let windowHost, windowHost.targetSize != size { objectWillChange.send() }
        windowHost?.setSeparatesPills(usesPillActivityDeck || fullscreenCompact)
        let outlineTint: NSColor = compactActivityIsVisible
            ? (compactActivity == .recording ? .systemRed
               : compactActivity == .timer ? .systemOrange
               : compactActivity == .shelf ? .systemCyan
               : .white)
            : .white
        windowHost?.setOutline(enabled: !usesPillActivityDeck && !fullscreenCompact
                               && UserDefaults.standard.bool(forKey: DefaultsKey.notchOutlineEnabled),
                               color: outlineTint)
        windowHost?.present(size: size, geometry: expanded ? expandedGeometry : geometry, animated: animated,
                            transitionContent: contentTransition,
                            quickAccess: expanded && captureControls == nil && !access.buttons.isEmpty ? access : nil,
                            quickAccessFrame: expandedActivityFrame,
                            revealFromHidden: captureControls == nil
                                && (geometry.floats || userHiddenUntilHover || automaticallyHiddenWithoutNotch
                                    || (hiddenInFullscreen && !geometry.isNotched)),
                            usesGlass: !fullscreenCompact && usesGlassSurface)
        // The selector lives in a separate full-screen panel. A floating
        // capsule may sit below the display edge, so publish the island's
        // actual bottom inset as the controls collapse or reopen.
        captureControls?.onCaptureControlsSurfaceChange?(
            geometry.screen, geometry.floatingDrop + size.height)
        // Closing can shrink the island away from a pointer that has not moved,
        // with no boundary crossing to report it. Only a pointer still over the
        // island may keep its next approach from opening it.
        if windowHost?.containsHover(NSEvent.mouseLocation) != true { hoverState.update(pointerInside: false) }
        let activationRect: CGRect
        if captureControls != nil {
            activationRect = captureControlsCollapsed ? CGRect(origin: .zero, size: size) : .zero
        } else if notice != nil || dragPlaceholder {
            activationRect = .zero
        } else if usesPillActivityDeck {
            // Each capsule provides its own click, context menu and hover
            // target; a native button across the whole transparent envelope
            // would swallow those interactions.
            activationRect = .zero
        } else if showsCompactActivityPicker {
            let strip = compactActivityGeometry.compactActivitySize
            activationRect = compactActivityGeometry.activationArea(
                in: strip, hasHeader: false, compactActivity: true)
                .offsetBy(dx: (size.width - strip.width) / 2, dy: 0)
        } else {
            activationRect = (expanded ? expandedGeometry : compactActivityIsVisible ? compactActivityGeometry : geometry)
                .activationArea(in: size, hasHeader: expanded || peeking, compactActivity: compactActivityIsVisible, expandedHeader: expanded)
        }
        let text = FeatureStrings.notch(L10n.shared.language)
        windowHost?.setActivationArea(activationRect, title: expanded ? text.collapse : text.open,
            willPress: { [weak self] in
                self?.hoverWork?.cancel()
                self?.hoverState.close(pointerInside: true)
            }, activate: { [weak self] in
                guard let self else { return }
                if self.captureControls != nil { self.expandCaptureControls() }
                else { self.toggle() }
            })
        if panel?.isVisible != true { panel?.orderFrontRegardless() }
        let music = NotchMusicService.shared
        rememberPresentedMusic(playback: music.playback, artwork: music.artwork, tint: music.artworkTint)
        if contentTransition == .depart {
            if windowHost?.departsContent == true {
                let work = DispatchWorkItem { [weak self] in self?.finishMusicDeparture() }
                musicDepartureWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + NotchMotion.departureHidden, execute: work)
            } else { finishMusicDeparture() }
        }
        syncScreenEdgeClicks()
    }

    private func syncHiddenHoverMonitoring() {
        guard running, !suspended, hiddenUntilHover || hidingExpandedForHover, windowHost != nil else {
            removeHiddenHoverMonitors()
            return
        }
        guard hiddenHoverMonitors.isEmpty else { return }
        // The window is ordered out, so native tracking areas cannot see entry.
        // Observe movement without intercepting the menu bar or polling at rest.
        if let token = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
            self?.hover(true)
        }) { hiddenHoverMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            self?.hover(true)
            return event
        }) { hiddenHoverMonitors.append(token) }
    }

    private func removeHiddenHoverMonitors() {
        hiddenHoverMonitors.forEach(NSEvent.removeMonitor)
        hiddenHoverMonitors.removeAll()
    }

    /// Movement is watched only while the island can follow the pointer to
    /// another display, and each event only checks whether it left the
    /// island's display; nothing polls at rest.
    private func syncPointerFollowing() {
        guard running, !suspended, followsPointer, windowHost != nil, NSScreen.screens.count > 1 else {
            removePointerMonitors()
            return
        }
        guard pointerMonitors.isEmpty else { return }
        // A drag moves the pointer without mouse-moved events.
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
            self?.schedulePointerFollow()
        }) { pointerMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            self?.schedulePointerFollow()
            return event
        }) { pointerMonitors.append(token) }
    }

    private func removePointerMonitors() {
        pointerMonitors.forEach(NSEvent.removeMonitor)
        pointerMonitors.removeAll()
        pointerFollowWork?.cancel(); pointerFollowWork = nil
    }

    /// Only a closed island moves. A file dragged toward it brings the drop
    /// area along, so the file can land on either display; an open page, a
    /// notice or a drag out of the island stays where it is.
    private var canFollowPointer: Bool {
        // A song held for its New track notice keeps its old display's geometry.
        !showsDictation && !expanded && !peeking && notice == nil && captureControls == nil && !heldDrag
            && !choosingFileDropDestination && !keepsWorkingSurface && heldMusic == nil
    }

    private func schedulePointerFollow() {
        guard followsPointer, windowHost != nil else { return }
        guard !NSMouseInRect(NSEvent.mouseLocation, geometry.screen, false) else {
            pointerFollowWork?.cancel(); pointerFollowWork = nil
            return
        }
        guard pointerFollowWork == nil, canFollowPointer else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pointerFollowWork = nil
            // A closing island finishes on the display it closed on.
            self.windowHost?.whenSettled { [weak self] in self?.followPointer() }
        }
        pointerFollowWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pointerFollowDelay, execute: work)
    }

    private func followPointer() {
        // Mission Control spans the displays; the island moves once it is back.
        guard running, !suspended, followsPointer, canFollowPointer,
              windowHost?.isConcealedForMissionControl == false,
              let screen = NSScreen.withMouse, screen.notchDisplayID != displayID,
              NotchDisplayPreference.current(for: screen.notchPersistentID).enabled else { return }
        move(to: screen)
    }

    private func move(to screen: NSScreen) {
        displayID = screen.notchDisplayID
        updateScreen()
        // The menu space measured so far belongs to the display it left.
        invalidateMenuSpace()
        syncVisibleConsumers()
        refreshPresentation(animated: false)
    }

    /// A new song's title shows in the capsule for a few seconds, then the
    /// capsule keeps only the cover and the bars.
    private func nameCapsuleSong() {
        // The song held for the next one's notice is the one that ended; the
        // next song is named once the notice lets it go.
        guard heldMusic == nil else { return }
        musicTitleWork?.cancel()
        capsuleMusicTitleShown = true
        refreshCapsuleMusic()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.musicTitleWork = nil
            self.capsuleMusicTitleShown = false
            self.refreshCapsuleMusic()
        }
        musicTitleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.musicTitleDuration, execute: work)
    }

    /// A capsule is as wide as what it shows of the song, here or on another display.
    private func refreshCapsuleMusic() {
        guard compactActivity == .music,
              geometry.floats || mirrors.values.contains(where: { $0.model.geometry.floats }) else { return }
        refreshPresentation()
    }

    // MARK: Every display

    /// The closed island as another display draws it, in a window of its own.
    private struct NotchMirror {
        let host: NotchWindowHost
        let model: NotchMirrorModel
    }

    /// Every display keeps a stable island. Only explicit interaction moves
    /// the interactive host; merely crossing displays never swaps windows.
    /// Copies are drawn for their own displays, a
    /// capsule or a notch. Notices are shared, while expansion stays local.
    private func syncMirrors() {
        guard showsOnAllDisplays, running, !suspended, windowHost != nil else { closeMirrors(); return }
        let screens = eligibleScreens
        syncMirrorMenuMonitoring(needed: screens.count > 1 && !NotchSupport.coversMenus())
        for (id, mirror) in mirrors where !screens.contains(where: { $0.notchDisplayID == id }) {
            mirror.host.close()
            mirrors[id] = nil
        }
        // An island hidden until the pointer reaches it hides its copies as well.
        let hidesAtRest = NotchSupport.hidesUntilHover()
        let outline = UserDefaults.standard.bool(forKey: DefaultsKey.notchOutlineEnabled)
        for screen in screens {
            let preference = NotchDisplayPreference.current(for: screen.notchPersistentID)
            let activity = preference.liveActivities ? sharedCompactActivity : nil
            let mirroredNotice = notice
            let id = screen.notchDisplayID
            var base: NotchGeometry?
            if id != displayID, mirroredNotice != nil || !fullscreenDisplays.contains(id) {
                var geometry = baseGeometry(for: screen)
                geometry.compactSideRoom = mirrorSideRoom(on: screen, geometry: geometry)
                // A simulated island needs the menus' room at rest, as the island does.
                if !(hidesAtRest && geometry.isNotched),
                   mirroredNotice != nil || geometry.isNotched || geometry.floats || geometry.compactSideRoom != nil { base = geometry }
            }
            guard let base else {
                if let mirror = mirrors[id], mirror.model.shown {
                    mirror.model.shown = false
                    mirror.host.hide(animated: false)
                }
                continue
            }
            let (strip, stripSize) = mirrorSurface(on: base, activity: activity)
            let deck = mirroredNotice == nil ? activity.map { mirrorDeck(on: base, primary: $0, primarySize: stripSize) } : nil
            let previewExpanded = mirrors[id]?.model.noticeExpanded == true
                && mirrors[id]?.model.notice?.notificationID == mirroredNotice?.notificationID
            let size = mirroredNotice.map { mirrorNoticeSize($0, on: base, expanded: previewExpanded) } ?? deck?.size ?? stripSize
            let mirror = mirrors[id] ?? makeMirror(geometry: base, size: size)
            mirrors[id] = mirror
            if mirror.model.outline != outline || mirror.model.timerOutline != (activity == .timer) {
                mirror.model.outline = outline
                mirror.model.timerOutline = activity == .timer
            }
            mirror.host.setOutline(enabled: outline && deck == nil, color: activity == .timer ? .systemOrange : .white)
            let sharing: NSWindow.SharingType = NotchSupport.showsInCaptures() ? .readOnly : .none
            if mirror.host.panel.sharingType != sharing { mirror.host.panel.sharingType = sharing }
            let revealing = !mirror.model.shown
            let previous = mirror.model.activity
            let previousNotice = mirror.model.notice
            let changesPreview = mirror.model.presentedNoticeExpanded != previewExpanded
            if previousNotice != mirroredNotice { mirrorNotificationHoverWork.removeValue(forKey: id)?.cancel() }
            guard mirror.model.update(geometry: base, strip: strip, size: size, activity: activity, deck: deck, notice: mirroredNotice) || revealing else { continue }
            mirror.model.shown = true
            mirror.model.presentedNoticeExpanded = previewExpanded
            mirror.host.setSeparatesPills(deck != nil)
            // Shown at once where the island just left, so the two trade places.
            mirror.host.present(size: size, geometry: base, animated: !revealing,
                                transitionContent: !revealing && (changesPreview || previous != activity || previousNotice?.event != mirroredNotice?.event) ? .replace : .none)
            mirror.host.setHoverHandler { [weak self] entered in
                guard let self else { return }
                if let mirroredNotice, mirroredNotice.notification != nil {
                    self.hoverMirrorNotification(entered, on: id)
                } else if entered {
                    self.hoverMirrorIsland(on: id)
                }
            }
            mirror.host.setActivationArea(mirror.model.noticeExpanded ? .zero : CGRect(origin: .zero, size: size),
                                          title: FeatureStrings.notch(L10n.shared.language).open,
                                          willPress: {}, activate: { [weak self] in
                                              if let mirroredNotice { self?.activateNotice(mirroredNotice) }
                                              else { self?.bringIsland(to: id) }
                                          })
            if !mirror.host.panel.isVisible { mirror.host.panel.orderFrontRegardless() }
            if mirroredNotice?.notification != nil, mirror.host.containsHover(NSEvent.mouseLocation) {
                hoverMirrorNotification(true, on: id)
            }
        }
    }

    /// A copy's closed surface: the strip of what the island shows, drawn
    /// for that display, or the island at rest there.
    private func mirrorSurface(on base: NotchGeometry, activity: NotchCompactActivity?) -> (strip: NotchGeometry, size: CGSize) {
        guard let activity else { return (base, base.restingSize(showsContent: !base.floats && idleContent != .none)) }
        let companion: NotchCompactActivity? = nil
        if base.floats {
            var size = capsuleStripSize(for: activity, companion: companion, geometry: base)
            let sides = pillActivityOrder.prefix(NotchPillActivityLayout.maximumVisible).filter { $0 != activity }
            var left: CGFloat = 0, right: CGFloat = 0
            for (index, side) in sides.enumerated() {
                let width = pillSecondaryWidth(for: side, in: base)
                if pillSide(for: side, defaultIndex: index) == .left {
                    left += (left > 0 ? NotchPillActivityLayout.spacing : 0) + width
                } else { right += (right > 0 ? NotchPillActivityLayout.spacing : 0) + width }
            }
            let reserve = sides.isEmpty ? 0 : (max(left, right) + NotchPillActivityLayout.spacing) * 2
            size.width = min(size.width, max(80, min(300, NotchCapsuleLayout.availableWidth(base) - reserve)))
            return (base, size)
        }
        let strip = compactGeometry(for: activity, companion: companion, base: base)
        return (strip, strip.compactActivitySize)
    }

    /// Fit the same activity set independently on each display. The primary
    /// stays centered on the camera; satellites always use camera-free pills.
    private func mirrorDeck(on base: NotchGeometry, primary: NotchCompactActivity,
                            primarySize: CGSize) -> NotchActivityDeckPresentation {
        let satellite = base.floats ? base : NotchAttachedActivityLayout.satelliteGeometry(base)
        var left: [(NotchCompactActivity, CGSize)] = []
        var right: [(NotchCompactActivity, CGSize)] = []
        let available = base.floats ? base.screen.width - 24 : NotchCapsuleLayout.availableWidth(base)
        for activity in pillActivityOrder.prefix(NotchPillActivityLayout.maximumVisible) where activity != primary {
            let index = left.count + right.count
            let size = CGSize(width: pillSecondaryWidth(for: activity, in: base), height: satellite.stripHeight)
            var nextLeft = left
            var nextRight = right
            if pillSide(for: activity, defaultIndex: index) == .left { nextLeft.insert((activity, size), at: 0) }
            else { nextRight.append((activity, size)) }
            let candidate = NotchActivityDeckPresentation(primary: primary, primarySize: primarySize,
                                                          left: nextLeft, right: nextRight)
            if candidate.size.width <= available { left = nextLeft; right = nextRight }
        }
        return NotchActivityDeckPresentation(primary: primary, primarySize: primarySize, left: left, right: right)
    }

    private func mirrorNoticeSize(_ notice: NotchNotice, on geometry: NotchGeometry, expanded: Bool = false) -> CGSize {
        if expanded, notice.notification != nil {
            return geometry.notificationPreviewSize(contentHeight: notice.previewContentHeight(width: geometry.notificationPreviewContentWidth))
        }
        if geometry.floats { return capsuleNoticeSurface(notice, in: geometry) }
        return geometry.isNotched && notice.isLevelFeedback ? geometry.underNotchLevelSize
            : geometry.noticeSize(wingWidth: notice.preferredWingWidth)
    }

    /// Expand the copy in place; hovering a banner never swaps display hosts.
    private func hoverMirrorNotification(_ entered: Bool, on id: CGDirectDisplayID) {
        guard running, !suspended, let mirror = mirrors[id], mirror.model.shown,
              let notice = mirror.model.notice, notice.notification != nil else { return }
        let inside = mirror.host.containsHover(NSEvent.mouseLocation)
            && !mirror.host.isConcealedForMissionControl
        let wasInside = mirror.model.pointerInside
        mirror.model.pointerInside = inside
        if inside {
            if !wasInside { mirrorNotificationHoverWork.removeValue(forKey: id)?.cancel() }
            noticeWork?.cancel(); noticeWork = nil
            guard !mirror.model.noticeExpanded, mirrorNotificationHoverWork[id] == nil else { return }
        } else {
            mirrorNotificationHoverWork.removeValue(forKey: id)?.cancel()
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.mirrorNotificationHoverWork[id] = nil
            guard self.running, !self.suspended, self.mirrors[id]?.model === mirror.model,
                  mirror.model.notice == notice,
                  mirror.host.containsHover(NSEvent.mouseLocation) == inside,
                  !mirror.host.isConcealedForMissionControl else { return }
            mirror.model.noticeExpanded = inside
            self.syncMirrors()
            if !inside, !self.inside, !self.mirrorHoldsNotification {
                self.scheduleNoticeDismissal(after: notice.event.duration)
            }
        }
        mirrorNotificationHoverWork[id] = work
        let delay = inside ? NotchSupport.sanitizedHoverDelay(UserDefaults.standard.double(forKey: DefaultsKey.notchHoverDelay))
            : NotchQuickAccessLayout.hoverExitDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// A pointer entering a mirror brings the interactive island there at once,
    /// so the island responds to hover expansion and clicks on whichever display
    /// the user visits.
    private func hoverMirrorIsland(on id: CGDirectDisplayID) {
        guard running, !suspended, showsOnAllDisplays, id != displayID,
              let screen = eligibleScreens.first(where: { $0.notchDisplayID == id }) else { return }
        pointerFollowWork?.cancel(); pointerFollowWork = nil
        move(to: screen)
        hover(true)
    }

    /// Floating pills keep their own surface. Attached cutouts respect the
    /// menu coverage policy and measure the target display independently.
    private func mirrorSideRoom(on screen: NSScreen, geometry: NotchGeometry) -> CGFloat? {
        let hasMenuBar = NSScreen.screensHaveSeparateSpaces || NSScreen.withMenuBar == screen
        guard NotchSupport.coversMenus() || !hasMenuBar || geometry.floats else {
            return measureMirrorSideRoom(on: screen, geometry: geometry)
        }
        return NotchMenuBarLayout.sideRoom(screen: geometry.screen, cameraWidth: geometry.cameraWidth,
                                           barHeight: geometry.menuBarHeight, occupied: [])
    }

    private func syncMirrorMenuMonitoring(needed: Bool) {
        guard needed else {
            mirrorMenuTimer?.invalidate()
            mirrorMenuTimer = nil
            return
        }
        guard mirrorMenuTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.syncMirrors() }
        timer.tolerance = 0.2
        mirrorMenuTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func measureMirrorSideRoom(on screen: NSScreen, geometry: NotchGeometry) -> CGFloat? {
        guard AXIsProcessTrusted(), let pid = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
                ?? (NSApp.isActive ? getpid() : nil) else { return nil }
        let id = screen.notchDisplayID
        let previous = mirrorMenuReadings[id]
        let matches = previous.map { $0.pid == pid && $0.geometry.hasSameMenuBar(as: geometry) } ?? false
        if matches, let previous, Date().timeIntervalSince(previous.date) < 1 { return previous.room }
        if pendingMirrorMenuReads.insert(id).inserted {
            let primaryTop = NSScreen.screens.first?.frame.maxY ?? geometry.screen.maxY
            let ownWindow = mirrors[id]?.host.panel.windowNumber ?? -1
            menuSpaceQueue.async { [weak self] in
                let room = NotchMenuBarSpace.measure(pid: pid, geometry: geometry,
                                                    primaryTop: primaryTop, ownWindow: ownWindow)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingMirrorMenuReads.remove(id)
                    guard self.running, !self.suspended, self.showsOnAllDisplays else { return }
                    self.mirrorMenuReadings[id] = MirrorMenuReading(geometry: geometry, pid: pid, room: room, date: Date())
                    self.syncMirrors()
                }
            }
        }
        return matches ? previous?.room : nil
    }

    private func makeMirror(geometry: NotchGeometry, size: CGSize) -> NotchMirror {
        let model = NotchMirrorModel(geometry: geometry, size: size)
        let host = NotchWindowHost(content: AnyView(NotchMirrorView(service: self, mirror: model)),
                                   geometry: geometry, size: size,
                                   background: { AnyView(NotchWindowBackground(presentation: $0)) })
        host.panel.title = FeatureStrings.notch(L10n.shared.language).title
#if VORSSAINT_DEVELOPMENT
        if probingConnectedDisplays { host.panel.alphaValue = 0 }
#endif
        return NotchMirror(host: host, model: model)
    }

    private func closeMirrors() {
        mirrorNotificationHoverWork.values.forEach { $0.cancel() }
        mirrorNotificationHoverWork.removeAll()
        syncMirrorMenuMonitoring(needed: false)
        mirrorMenuReadings.removeAll()
        guard !mirrors.isEmpty else { return }
        mirrors.values.forEach { $0.host.close() }
        mirrors.removeAll()
    }

    /// Whether another display shows a copy of the closed island now.
    private var showsCopies: Bool { mirrors.values.contains { $0.model.shown } }

    /// Only the copies ask which displays are in full screen, and only when
    /// the island hides there; the island asks for its own display.
    private func updateFullscreenDisplays() {
        guard showsOnAllDisplays,
              UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen) || NotchSupport.autoHidesWithoutNotch(),
              let topology = SpaceWindowBridge.topology() else { fullscreenDisplays = []; return }
        let separate = NSScreen.screensHaveSeparateSpaces
        fullscreenDisplays = Set(NSScreen.screens.filter { screen in
            topology.isFullscreen(on: screen.notchDisplayID, separateSpaces: separate)
                && (UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen)
                    || (NotchSupport.autoHidesWithoutNotch() && !baseGeometry(for: screen).isNotched))
        }.map(\.notchDisplayID))
    }

    /// A click on a copy brings the island to its display, open, closing it
    /// on the display it was open on.
    private func bringIsland(to id: CGDirectDisplayID) {
        guard running, !suspended, showsOnAllDisplays, id != displayID else { return }
        if expanded || peeking { collapse() }
        windowHost?.whenSettled { [weak self] in
            guard let self, self.running, !self.suspended, self.canFollowPointer,
                  let screen = self.eligibleScreens.first(where: { $0.notchDisplayID == id }) else { return }
            self.move(to: screen)
            self.open()
        }
    }

    private var screenEdgeClickArea: CGRect? {
        guard running, !suspended, !expanded, captureControls == nil, notice == nil,
              !dragPlaceholder, !heldDrag, let panel, panel.isVisible, !panel.ignoresMouseEvents else { return nil }
        let geometry = compactActivityIsVisible ? compactActivityGeometry : self.geometry
        let area = geometry.activationArea(in: surfaceSize, hasHeader: peeking, compactActivity: compactActivityIsVisible)
        guard !area.isEmpty else { return nil }
        let frame = geometry.frame(for: surfaceSize)
        return CGRect(x: frame.minX + area.minX, y: frame.maxY - area.maxY, width: area.width, height: area.height)
    }

    private func syncScreenEdgeClicks() {
        guard screenEdgeClickArea != nil else { removeScreenEdgeClickMonitors(); return }
        guard screenEdgeClickMonitors.isEmpty else { return }
        // The menu bar owns the first screen row even above its window level.
        // Observe only mouse clicks, with no event tap or Accessibility requirement.
        let events: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .leftMouseDragged]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handleScreenEdgeEvent(event)
        }) { screenEdgeClickMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handleScreenEdgeEvent(event)
            return event
        }) { screenEdgeClickMonitors.append(token) }
    }

    private func handleScreenEdgeEvent(_ event: NSEvent) {
        guard event.type == .leftMouseDown || screenEdgePressArea != nil else { return }
        guard let location = event.cgEvent?.location, let primary = NSScreen.withMenuBar else {
            screenEdgePressArea = nil
            return
        }
        handleScreenEdgeClick(event.type, at: CGPoint(x: location.x, y: primary.frame.maxY - location.y),
                              isNotchWindow: event.window === panel)
    }

    private func handleScreenEdgeClick(_ type: NSEvent.EventType, at point: CGPoint, isNotchWindow: Bool) {
        guard let area = screenEdgeClickArea else { screenEdgePressArea = nil; return }
        let local = CGPoint(x: point.x - area.minX, y: area.maxY - point.y)
        switch type {
        case .leftMouseDown:
            screenEdgePressArea = nil
            // The menu bar a capsule leaves above itself takes its clicks too.
            guard !isNotchWindow, !keepsWorkingSurface,
                  CGRect(x: 0, y: 0, width: area.width, height: 1 + (geometry.floatingGap ?? 0)).contains(local),
                  windowHost?.containsDestination(point) == true else { return }
            screenEdgePressArea = area
            hoverWork?.cancel(); hoverWork = nil
            hoverState.close(pointerInside: true)
        case .leftMouseUp:
            let pressedArea = screenEdgePressArea
            screenEdgePressArea = nil
            // The hover pulse can settle between press and release; the click
            // stays on the island in either size.
            guard let pressed = pressedArea,
                  NotchSupport.screenEdgeArea(pressed, contains: point) || NotchSupport.screenEdgeArea(area, contains: point),
                  windowHost?.containsDestination(point) == true else { return }
            open()
        case .leftMouseDragged:
            // A press at the screen's edge reports a drag at once, often without
            // moving. Only a drag that leaves the island cancels the click.
            guard !NotchSupport.screenEdgeArea(area, contains: point),
                  !(screenEdgePressArea.map { NotchSupport.screenEdgeArea($0, contains: point) } ?? false) else { return }
            screenEdgePressArea = nil
        default:
            break
        }
    }

    private func removeScreenEdgeClickMonitors() {
        screenEdgeClickMonitors.forEach(NSEvent.removeMonitor)
        screenEdgeClickMonitors.removeAll()
        screenEdgePressArea = nil
    }

    private func stopMenuSpaceMonitoring() {
        menuSpaceTimer?.invalidate()
        menuSpaceTimer = nil
        menuSpaceGeneration += 1
    }

    /// Displays that share Spaces show the menu bar on the main one only.
    private var displayHasMenuBar: Bool {
        NSScreen.screensHaveSeparateSpaces || NSScreen.withMenuBar?.frame == geometry.screen
    }

    private func syncMenuSpaceMonitoring() {
        guard !hiddenInFullscreen else { stopMenuSpaceMonitoring(); return }
        // The explicit cover-menus choice also keeps a simulated island at
        // rest. Otherwise its visibility follows AX menu measurements, which
        // can change just because focus moves to another app or display.
        // A display without a menu bar, beside the main one when displays
        // share Spaces, has no menus to leave room for either.
        if running, !suspended, NotchSupport.coversMenus() || !displayHasMenuBar {
            // Nothing to measure: the island keeps the room an empty bar
            // would leave it, over whatever menus and status items are there.
            stopMenuSpaceMonitoring()
            applyMenuSpace(NotchMenuBarLayout.sideRoom(screen: geometry.screen, cameraWidth: geometry.cameraWidth,
                                                       barHeight: geometry.menuBarHeight, occupied: []))
            return
        }
        guard AXIsProcessTrusted() else {
            stopMenuSpaceMonitoring()
            if geometry.compactSideRoom != nil {
                geometry.compactSideRoom = nil
                refreshPresentation(animated: false)
            }
            return
        }
        let wanted = running && !suspended && !hiddenUntilHover && !expanded && captureControls == nil
            && (idleContent != .none || compactActivity != nil || !geometry.isNotched)
        guard wanted else { stopMenuSpaceMonitoring(); return }
        guard menuSpaceTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.readMenuSpace() }
        timer.tolerance = 0.2
        menuSpaceTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        readMenuSpace()
    }

    private func invalidateMenuSpace() {
        menuSpaceGeneration += 1
        // Keep the last measured layout until its replacement arrives, so a
        // switch does not blink; the read that follows withdraws the cutout
        // once the new menu bar reaches the camera.
        readMenuSpace()
    }

    private func screenParametersDidChange() {
        guard running, !suspended else { return }
        screenRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.screenRefreshWork = nil
            guard self.running, !self.suspended else { return }
            self.invalidateMenuSpace()
            self.syncWithPreferences()
        }
        screenRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func readMenuSpace() {
        // The displayed menus belong to the menu bar's owner, which is not the
        // frontmost application while an accessory app such as a launcher has
        // focus; that app's own menu geometry was never laid out. When our own
        // Settings has focus, the menu owner can briefly be nil.
        guard menuSpaceTimer != nil, !menuSpaceReading,
              let pid = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
                ?? (NSApp.isActive ? getpid() : nil) else { return }
        menuSpaceReading = true
        let generation = menuSpaceGeneration
        let geometry = geometry
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? geometry.screen.maxY
        let window = panel?.windowNumber ?? -1
        menuSpaceQueue.async { [weak self] in
            let room = NotchMenuBarSpace.measure(pid: pid, geometry: geometry,
                                                primaryTop: primaryTop, ownWindow: window)
            DispatchQueue.main.async {
                guard let self else { return }
                self.menuSpaceReading = false
                guard self.menuSpaceTimer != nil else { return }
                guard self.menuSpaceGeneration == generation,
                      (NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
                        ?? (NSApp.isActive ? getpid() : nil)) == pid else {
                    self.readMenuSpace(); return
                }
                self.applyMenuSpace(room)
            }
        }
    }

    private func applyMenuSpace(_ room: CGFloat?) {
        guard geometry.compactSideRoom != room else { return }
        let previousSize = surfaceSize
        let grows = (room ?? 0) > (geometry.compactSideRoom ?? 0)
        geometry.compactSideRoom = room
        // Losing a safe center must also hide an unchanged bare cutout.
        if previousSize != surfaceSize || panel?.isVisible != true || room == nil {
            // The asynchronous menu measurement can arrive mid app-switch.
            // On a physical camera, narrowing must not snap that morph shut.
            refreshPresentation(animated: geometry.isNotched || geometry.floats || grows)
        }
    }

    /// Only a laptop reports its lid, and only a laptop can lose its
    /// built-in screen while it keeps running.
    private static let hasLid = BrightnessService.lidClosed() != nil

    private var displayPreference: NotchDisplay {
        NotchDisplay(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.notchDisplay) ?? "") ?? .automatic
    }

    private var eligibleScreens: [NSScreen] {
        NSScreen.screens.filter { NotchDisplayPreference.current(for: $0.notchPersistentID).enabled }
    }

    private func screenIndex(in screens: [NSScreen]) -> Int? {
        if displayPreference == .main,
           let id = UserDefaults.standard.string(forKey: DefaultsKey.notchPreferredDisplay),
           let index = screens.firstIndex(where: { $0.notchPersistentID == id }) { return index }

        let preference = displayPreference
        var pointer: Int?
        if preference.followsPointer {
            let mouse = NSEvent.mouseLocation
            pointer = screens.firstIndex { $0.notchDisplayID == displayID }
                ?? screens.firstIndex { NSMouseInRect(mouse, $0.frame, false) }
        }
        return NotchSupport.screenIndex(
            preference: preference,
            builtIn: screens.map { CGDisplayIsBuiltin($0.notchDisplayID) != 0 },
            notched: screens.map { $0.safeAreaInsets.top > 0 },
            main: screens.firstIndex(where: { $0 === NSScreen.withMenuBar }) ?? 0,
            pointer: pointer,
            hasLid: Self.hasLid)
    }

    /// With the chosen display away, as the built-in one with the lid closed,
    /// nothing keeps working for an island that cannot show. The Mac is still
    /// in use elsewhere, so a capture preview moves to its own window, and a
    /// finished timer waits to ring until the island can be dismissed again.
    private func withdrawFromMissingScreen() {
        let cancelCapture = captureControlsCancel
        endCaptureControls()
        cancelCapture?()
        let fallback = captureFallback
        clearCapture()
        tearDownPresentation()
        NotchTimerService.shared.suspend()
        // The keys go back to the system while nothing can show them.
        if AppFeature.mixer.isAvailable { PreciseVolumeRollerService.shared.syncWithPreferences() }
        if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
        fallback?()
    }

    private func updateScreen() {
        let screens = eligibleScreens
        menuBarMeasurements.retainDisplays(screens.map(\.notchDisplayID))
        guard let index = screenIndex(in: screens) else { withdrawFromMissingScreen(); return }
        let screen = screens[index]
        displayID = screen.notchDisplayID
        var next = baseGeometry(for: screen)
        let sameMenuBar = next.hasSameMenuBar(as: geometry)
        if sameMenuBar { next.compactSideRoom = geometry.compactSideRoom }
        let access = NotchQuickAccessConfiguration.current()
        next.quickAccessBottomInset = access.hasBottom ? NotchQuickAccessLayout.gutter : 0
        if next != geometry { menuSpaceGeneration += 1; geometry = next }
        // A new camera or bar, such as a notch fit being adjusted, measures the
        // menus again at once rather than leaving the wings off until the timer.
        if !sameMenuBar { readMenuSpace() }
        if windowHost == nil {
            windowHost = NotchWindowHost(content: AnyView(NotchView(service: self)), geometry: geometry, size: surfaceSize,
                                        background: { AnyView(NotchWindowBackground(presentation: $0)) },
                                        quickAccess: { AnyView(NotchQuickAccessView(service: self, motion: $0, backdrop: $1)) })
            windowHost?.missionControlDidRestore = { [weak self] in self?.missionControlDidRestore() }
            windowHost?.setHoverHandler { [weak self] in self?.hover($0) }
            panel?.title = FeatureStrings.notch(L10n.shared.language).title
        }
        if modules.contains(.files), AppFeature.shelf.isAvailable {
            windowHost?.setFileDropActions(NotchFileDropActions(
                canAccept: { [weak self] pasteboard in
                    self?.canAcceptFileDrop == true && !ShelfService.shared.isInternalDragActive
                        && ShelfService.shared.canAcceptPasteboard(pasteboard)
                },
                enter: { [weak self] in self?.beginFileDrop($0) },
                accept: { [weak self] in self?.accept($0) == true },
                exit: { [weak self] in
                    guard let self else { return }
                    self.endFileDrop()
                    self.hover(self.windowHost?.contains(NSEvent.mouseLocation) == true)
                },
                update: { [weak self] in self?.updateFileDrop(at: $0) == true }))
        } else { windowHost?.setFileDropActions(nil) }
        panel?.sharingType = NotchSupport.showsInCaptures() ? .readOnly : .none
        updateFullscreenVisibility(displayID: screen.notchDisplayID)
    }

    /// The island's geometry on a display, before its menus are measured.
    private func baseGeometry(for screen: NSScreen) -> NotchGeometry {
        let cameraWidth: CGFloat
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            cameraWidth = max(0, right.minX - left.maxX)
        } else { cameraWidth = 0 }
        return NotchGeometry(screen: screen.frame, safeAreaTop: screen.safeAreaInsets.top,
                             cameraWidth: cameraWidth,
                             layout: NotchSize(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.notchSize) ?? "") ?? .spacious,
                             menuBarHeight: menuBarMeasurements.height(
                                displayID: screen.notchDisplayID, frame: screen.frame,
                                visibleTop: screen.visibleFrame.maxY, scale: screen.backingScaleFactor,
                                statusBarThickness: NSStatusBar.system.thickness),
                             customWidth: UserDefaults.standard.double(forKey: DefaultsKey.notchCustomWidth),
                             customHeight: UserDefaults.standard.double(forKey: DefaultsKey.notchCustomHeight),
                             cameraFit: NotchCameraFit.current(),
                             silhouette: NotchDisplayPreference.current(for: screen.notchPersistentID).silhouette
                                .flatMap(NotchSilhouette.init(rawValue:)) ?? NotchSilhouette.current(),
                             capsuleFit: NotchCapsuleFit.current(),
                             outline: UserDefaults.standard.bool(forKey: DefaultsKey.notchOutlineEnabled),
                             expandedScale: UserDefaults.standard.object(forKey: DefaultsKey.notchExpandedScale) as? Double
                                ?? NotchSize.defaultExpandedScale)
    }

    private func updateFullscreenVisibility(displayID: CGDirectDisplayID) {
        let hidden = (UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen)
                      || (!geometry.isNotched && NotchSupport.autoHidesWithoutNotch()))
            && SpaceWindowBridge.topology()?.isFullscreen(on: displayID, separateSpaces: NSScreen.screensHaveSeparateSpaces) == true
        guard hidden != hiddenInFullscreen else { return }
        hiddenInFullscreen = hidden
        if hidden {
            hoverWork?.cancel(); hoverWork = nil
            hoverEmphasized = false
            heldDrag = false
            dragPlaceholder = false
            cancelCaptureControls()
            noticeWork?.cancel(); noticeWork = nil
            endDeparture()
            notice = nil
            noticeExpanded = false
            collapse()
        }
        // Space changes do not run a full preference sync. Restore volume
        // and brightness key routing when the island becomes eligible for
        // feedback again, and hand the keys back while it is away.
        if AppFeature.mixer.isAvailable { PreciseVolumeRollerService.shared.syncWithPreferences() }
        if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
    }

    private func fullscreenEnvironmentDidChange() {
        // Only the opt-in option depends on Spaces and the active app.
        guard running, !suspended,
              hiddenInFullscreen || UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen)
                || NotchSupport.autoHidesWithoutNotch()
        else { return }
        let wasHidden = hiddenInFullscreen
        updateScreen()
        // Each copy follows full screen on its own display.
        updateFullscreenDisplays()
        syncMirrors()
        // An unchanged state must not cut short a transition on screen, such
        // as the island closing after a click in another app.
        guard hiddenInFullscreen != wasHidden else { return }
        syncVisibleConsumers()
        refreshPresentation(animated: true)
    }

    private func installObservers() {
        observe(.default, NSMenu.didBeginTrackingNotification) { [weak self] in
            guard let self else { return }
            self.activityPickerMenuOpen = self.showsCompactActivityPicker
            self.trackingMenu = true
            self.hoverWork?.cancel()
        }
        observe(.default, NSMenu.didEndTrackingNotification) { [weak self] in
            guard let self else { return }
            self.trackingMenu = false
            self.activityPickerMenuOpen = false
            self.hover(self.windowHost?.contains(NSEvent.mouseLocation) == true)
            self.refreshPresentation()
        }
        observe(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.screenParametersDidChange()
        }
        observe(.default, UserDefaults.didChangeNotification) { [weak self] in
            self?.schedulePreferenceSync()
        }
        observe(.default, .menuPanelWillShow) { [weak self] in self?.collapse() }
        observe(.default, NSWindow.didBecomeKeyNotification) { [weak self] in self?.syncPanelKey() }
        observe(.default, NSWindow.didResignKeyNotification) { [weak self] in self?.syncPanelKey() }
        session.onConsole = SessionActivity.shared.isActive
        session.locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) { [weak self] in
            self?.schedulePreferenceSync()
        }
        observe(workspace, NSWorkspace.activeSpaceDidChangeNotification) { [weak self] in
            self?.fullscreenEnvironmentDidChange()
        }
        observe(workspace, NSWorkspace.didActivateApplicationNotification) { [weak self] in self?.applicationDidActivate() }
        observe(workspace, NSWorkspace.willSleepNotification) { [weak self] in
            self?.updateSession { $0.sleeping = true }
        }
        observe(workspace, NSWorkspace.didWakeNotification) { [weak self] in
            // Sleep ends a screen saver even when its stop goes unannounced.
            self?.updateSession { $0.sleeping = false; $0.screenSaverRunning = false }
        }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { [weak self] in
            self?.updateSession { $0.displaysSleeping = true }
        }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { [weak self] in
            self?.updateSession { $0.displaysSleeping = false }
        }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { [weak self] in
            self?.updateSession { $0.onConsole = false }
        }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in
            self?.updateSession { $0.onConsole = true }
        }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { [weak self] in
            self?.updateSession { $0.locked = true }
        }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { [weak self] in
            // No screen saver outlasts an unlock, whether or not its stop was announced.
            self?.updateSession { $0.locked = false; $0.screenSaverRunning = false }
        }
        observe(distributed, Notification.Name("com.apple.screensaver.didstart")) { [weak self] in
            self?.collapse()
            self?.updateSession { $0.screenSaverRunning = true }
        }
        observe(distributed, Notification.Name("com.apple.screensaver.didstop")) { [weak self] in
            self?.updateSession { $0.screenSaverRunning = false }
        }
    }

    /// AppStorage can notify during drawing. A preference import or a group
    /// of edits only needs one deferred pass over the final saved settings.
    private func schedulePreferenceSync() {
        guard running, preferenceSyncWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.preferenceSyncWork = nil
            guard self.running else { return }
            self.syncWithPreferences()
        }
        preferenceSyncWork = work
        DispatchQueue.main.async(execute: work)
    }

    private func applicationDidActivate() {
        guard !suspended else { return }
        fullscreenEnvironmentDidChange()
        invalidateMenuSpace()
        let identifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard identifier != Bundle.main.bundleIdentifier, identifier != AssistiveKeyboard.bundleID else { return }
        panel?.resignKey()
        if expanded, modules.contains(.clipboard) { ClipboardHistoryService.shared.rememberPasteTarget() }
        if expanded, !pinned, !keepsWorkingSurface, captureControls == nil,
           NotchSupport.closesOnActivation(openedByHover: openedByHover, clicked: clickedSinceOpening,
                                           pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true) {
            collapse()
        }
        if !expanded, NotchSupport.hidesMusicWhenPlayerActive() {
            syncVisibleConsumers()
            refreshPresentation()
        }
    }

    private func syncPanelKey() {
        let isKey = panel?.isKeyWindow == true
        if panelIsKey != isKey { panelIsKey = isKey }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         action: @escaping () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in action() }
        observers.append((center, token))
    }

    private func updateSession(_ change: (inout NotchSessionState) -> Void) {
        guard running else { return }
        let couldPresent = session.canPresent
        let timerCouldRun = session.canRunTimer
        let wasLocked = session.locked
        let wasScreenSaver = session.showsScreenSaver
        change(&session)
        // An unlock is someone at the Mac, even when the display's wake is
        // announced after it.
        if session.locked != wasLocked, session.locked ? session.hearsLockChange : session.onConsole,
           NotchLockScreenSupport.playsSounds() {
            NotchLockScreenService.shared.playSound(locking: session.locked)
        }
        if couldPresent != session.canPresent {
            if session.canPresent {
                syncWithPreferences()
            } else {
                let cancel = captureControlsCancel
                endCaptureControls()
                cancel?()
                captureClose?()
                clearCapture()
                tearDownPresentation()
            }
        }
        // After the island's own teardown or return: what the lock screen
        // starts is not stopped under it, and what the island takes back is
        // not stopped as the lock screen leaves.
        NotchLockScreenService.shared.sync(session)
        // Sync key taps AFTER the lock screen overlay is shown or hidden so
        // volume and brightness keys stay routed to Vorssaint's lock screen HUD
        // while locked and return to the system when sleeping or off-console.
        if couldPresent != session.canPresent || session.locked != wasLocked || session.showsScreenSaver != wasScreenSaver {
            if AppFeature.mixer.isAvailable { PreciseVolumeRollerService.shared.syncWithPreferences() }
            if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
        }
        // A dark display does not stop an alarm while the same user and Mac
        // remain awake. Privacy changes still apply when presentation is
        // already suspended by the display.
        guard timerCouldRun != session.canRunTimer, !session.canPresent else { return }
        if session.canRunTimer { NotchTimerService.shared.syncWithPreferences() }
        else { NotchTimerService.shared.suspend() }
    }

    private func installEventMonitors() {
        guard eventMonitors.isEmpty else { return }
        clickedSinceOpening = false
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            guard let self, !self.keepsWorkingSurface,
                  self.windowHost?.contains(NSEvent.mouseLocation) != true,
                  (NSApp.delegate as? AppDelegate)?.isOverStatusItem(NSEvent.mouseLocation) != true,
                  !AssistiveKeyboard.ownsCocoaPoint(NSEvent.mouseLocation) else { return }
            self.collapse()
        }) { eventMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: { [weak self] event in
            guard let self else { return event }
            // While an input method is composing, Esc belongs to it and
            // drops the candidate; the island takes the next one.
            if event.type == .keyDown, event.window === self.panel, event.keyCode == 53,
               (self.panel?.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
            if event.type == .keyDown, event.window === self.panel, self.captureControls == nil {
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "k" {
                    self.toggleSections()
                    return nil
                }
                if modifiers == [.command, .option],
                   let module = NotchSupport.moduleShortcut(event.charactersIgnoringModifiers ?? "", modules: self.modules) {
                    self.select(module)
                    return nil
                }
                if event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift],
                   let module = NotchSupport.adjacentModule(to: self.selected, modules: self.modules,
                                                           backwards: modifiers.contains(.shift)) {
                    self.select(module)
                    return nil
                }
                if event.keyCode == 53, self.showingSections {
                    self.toggleSections()
                    return nil
                }
                if self.handleSectionKey(event) { return nil }
                if self.handleScratchpadKey(event) { return nil }
                if self.handleClipboardPasteKey(event) { return nil }
            }
            if event.type == .keyDown, event.window === self.panel, self.selected == .tools, !self.showingAppPanel, !self.showingSections {
                let launcher = QuickLauncherService.shared
                // The rail reads across its rows until it scrolls, in the
                // rows the open page leaves it below its header; the editing
                // grid keeps its own rows.
                let flow: QuickToolsSupport.GridFlow = launcher.isEditing
                    ? .rows(columns: NotchSupport.toolColumns)
                    : self.expandedGeometry.toolFlow(count: launcher.visibleItems.count)
                return launcher.handlePanelKey(event, flow: flow)
            }
            if event.type == .keyDown, event.window === self.panel, event.keyCode == 53 {
                // A level being typed in the mixer cancels on Escape by
                // itself, and the scratchpad's find bar closes on it; the
                // next one steps back.
                if let editor = self.panel?.firstResponder as? NSTextView, editor.isFieldEditor,
                   (editor.delegate as AnyObject?) is MixerPercentNativeTextField { return event }
                if PlainTextEditor.findBarHasKeyboard(in: self.panel) { return event }
                self.stepBack()
                return nil
            }
            let click = clicks.contains(NSEvent.EventTypeMask(rawValue: 1 << event.type.rawValue))
            let islandWindow = self.ownsWindow(event.window)
            if click, islandWindow { self.clickedSinceOpening = true }
            if click, !islandWindow, !self.keepsWorkingSurface,
               self.windowHost?.contains(NSEvent.mouseLocation) != true,
               (NSApp.delegate as? AppDelegate)?.isOverStatusItem(NSEvent.mouseLocation) != true,
               !AssistiveKeyboard.ownsCocoaPoint(NSEvent.mouseLocation) { self.collapse() }
            return event
        }) { eventMonitors.append(token) }
    }

    /// The panel and what hangs from it: a SwiftUI popover opened in the
    /// island is a child window, so a click in it is not a click away.
    private func ownsWindow(_ window: NSWindow?) -> Bool {
        guard let window, let panel else { return false }
        return sequence(first: window, next: { $0.parent }).contains { $0 === panel }
    }

    private func pointerOverChildWindow(_ point: CGPoint) -> Bool {
        panel?.childWindows?.contains { $0.isVisible && $0.frame.contains(point) } == true
    }

    private func syncGestures() {
        if !NotchGestureSupport.isEnabled() { gesture = NotchGestureSupport() }
        panel?.handleScroll = { [weak self] event in self?.handleScroll(event) ?? false }
    }

    /// The gallery steps its rows from the wheel; every other scroll over the
    /// island is a gesture candidate.
    private func handleScroll(_ event: NSEvent) -> Bool {
        handleSectionScroll(event) || handleGesture(event)
    }

    private func handleSectionScroll(_ event: NSEvent) -> Bool {
        guard running, !suspended, expanded, showingSections, let panel, !trackingMenu,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            sectionScroll = NotchSectionScroll()
            return false
        }
        let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
        // The header keeps its own gesture; the tiles and the rest of the body step rows.
        guard windowHost?.containsSurface(screenPoint) == true,
              panel.frame.maxY - screenPoint.y > expandedGeometry.headerTopInset + expandedGeometry.headerRowHeight else {
            sectionScroll = NotchSectionScroll()
            return false
        }
        let steps = sectionScroll.steps(deltaY: Double(event.scrollingDeltaY), timestamp: event.timestamp,
                                        precise: event.hasPreciseScrollingDeltas, hasPhase: !event.phase.isEmpty,
                                        began: event.phase.contains(.began),
                                        ended: !event.phase.intersection([.ended, .cancelled]).isEmpty,
                                        momentum: !event.momentumPhase.isEmpty)
        if steps != 0 { scrollSections(by: steps) }
        return true
    }

    private func handleGesture(_ event: NSEvent) -> Bool {
        guard running, !suspended, NotchGestureSupport.isEnabled(), let panel,
              !trackingMenu, captureControls == nil, !heldDrag,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            gesture = NotchGestureSupport()
            return false
        }
        let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
        guard windowHost?.contains(screenPoint) == true else { gesture = NotchGestureSupport(); return false }
        let fromTop = panel.frame.maxY - screenPoint.y
        let inHeader = NotchSupport.gestureIsOverHeader(expanded: expanded, peeking: peeking,
                                                       fromTop: fromTop, safeTop: expanded ? expandedGeometry.headerTopInset : geometry.safeContentTop,
                                                       height: expanded ? expandedGeometry.headerRowHeight : NotchLayout.headerHeight)
        let interaction = NotchGestureSupport.nativeInteraction(at: panel.contentView?.hitTest(event.locationInWindow))
        let musicSurface = modules.contains(.music)
            && (compactMusicIsVisible || (expanded && selected == .music && !showingAppPanel && !showingSections))
        let vertical = NotchGestureSupport.allowsVertical(expanded: expanded, inHeader: inHeader,
                                                          musicSurface: musicSurface,
                                                          control: interaction.control, scroll: interaction.scroll)
        let horizontal = !interaction.control && !interaction.scroll && !inHeader && musicSurface
        let x = NotchGestureSupport.movement(Double(event.scrollingDeltaX), precise: event.hasPreciseScrollingDeltas,
                                             inverted: event.isDirectionInvertedFromDevice)
        let y = NotchGestureSupport.movement(Double(event.scrollingDeltaY), precise: event.hasPreciseScrollingDeltas,
                                             inverted: event.isDirectionInvertedFromDevice)
        guard let action = gesture.handle(x: x, y: y, timestamp: event.timestamp,
                                          began: event.phase.contains(.began),
                                          ended: !event.phase.intersection([.ended, .cancelled]).isEmpty,
                                          momentum: !event.momentumPhase.isEmpty,
                                          precise: event.hasPreciseScrollingDeltas,
                                          hasPhase: !event.phase.isEmpty,
                                          allowVertical: vertical, allowHorizontal: horizontal, expanded: expanded) else { return false }
        switch action {
        case .open: open()
        case .close: collapse()
        case .nextTrack, .previousTrack:
            guard musicSurface else { gesture = NotchGestureSupport(); return false }
            NotchMusicService.shared.skipFromGesture(forward: action == .nextTrack)
        }
        return true
    }

    private func removeEventMonitors() {
        eventMonitors.forEach(NSEvent.removeMonitor)
        eventMonitors.removeAll()
    }

    func showUpdate() {
        guard running, !suspended, expanded, case .available = UpdateService.shared.state else { return }
        collapse()
        appDelegate()?.showUpdatePreview()
    }

    /// Accessibility may wait on another process. Resolve focus off the audio
    /// and UI queues; routing must never hold up a dictation shortcut.
    private static func focusedInputDisplay(pid: pid_t, displayBounds: [CGRect]) -> Int? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)


        // 1. Try focused UI element (e.g. text field, text view)
        var focusedElementValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedElementValue) == .success,
           let element = focusedElementValue, CFGetTypeID(element) == AXUIElementGetTypeID() {
            let axElement = element as! AXUIElement
            var posValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(axElement, kAXPositionAttribute as CFString, &posValue) == .success,
               let pos = posValue, CFGetTypeID(pos) == AXValueGetTypeID() {
                var point = CGPoint.zero
                if AXValueGetValue(pos as! AXValue, .cgPoint, &point) {
                    for (index, bounds) in displayBounds.enumerated() {
                        if bounds.contains(point) { return index }
                    }
                }
            }
        }

        // 2. Try focused window or main window
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var windowValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, attribute as CFString, &windowValue) == .success,
               let win = windowValue, CFGetTypeID(win) == AXUIElementGetTypeID() {
                let axWindow = win as! AXUIElement
                var posValue: CFTypeRef?
                var sizeValue: CFTypeRef?
                var point = CGPoint.zero
                var size = CGSize.zero
                let hasPos = AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posValue) == .success
                    && posValue != nil && AXValueGetValue(posValue as! AXValue, .cgPoint, &point)
                let hasSize = AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeValue) == .success
                    && sizeValue != nil && AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
                if hasPos {
                    if hasSize && size.width > 0 && size.height > 0 {
                        let winFrame = CGRect(origin: point, size: size)
                        if let index = SwitcherSupport.displayIndex(showingMostOf: winFrame, displayBounds: displayBounds) {
                            return index
                        }
                    } else {
                        for (index, bounds) in displayBounds.enumerated() {
                            if bounds.contains(point) { return index }
                        }
                    }
                }
            }
        }

        return nil
    }

    private func routeDictationDisplay() {
        dictationRouteGeneration = UUID()
        guard showsOnAllDisplays || followsPointer else { return }
        let generation = dictationRouteGeneration
        let screens = eligibleScreens
        let ids = screens.map(\.notchDisplayID)
        let bounds = ids.map { CGDisplayBounds($0) }
        let fallback = NSScreen.withMouse?.notchDisplayID
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let index = pid.flatMap { $0 == ProcessInfo.processInfo.processIdentifier ? nil : Self.focusedInputDisplay(pid: $0, displayBounds: bounds) }
            let id = index.map { ids[$0] } ?? fallback ?? ids.first
            DispatchQueue.main.async { [weak self] in
                guard let self, self.dictationRouteGeneration == generation, self.showsDictation,
                      let screen = self.eligibleScreens.first(where: { $0.notchDisplayID == id }), screen.notchDisplayID != self.displayID else { return }
                self.move(to: screen)
            }
        }
    }

    private func prepareDictationPresentation() {
        hidingExpandedForHover = false
        hoverWork?.cancel(); hoverWork = nil
        pillHoverWork?.cancel(); pillHoverWork = nil
        hoveredPillActivity = nil
        pointerFollowWork?.cancel(); pointerFollowWork = nil
        mirrorNotificationHoverWork.values.forEach { $0.cancel() }
        mirrorNotificationHoverWork.removeAll()
        noticeWork?.cancel(); noticeWork = nil
        trackWork?.cancel(); trackWork = nil
        musicPauseHoldWork?.cancel(); musicPauseHoldWork = nil
        isMusicPausedHolding = false
        heldMusic = nil; awaitsTrackNotice = false
        finishMusicDeparture(); presentedMusic = nil; endDeparture()
        notice = nil; noticeExpanded = false; departingNotice = nil
        weeklyReminderWork?.cancel(); weeklyReminderWork = nil
        weeklyReminderNotices.removeAll()
        peeking = false; expanded = false; expandedPillActivity = nil
        pinned = false; showingCall = false; showingSections = false; showingAppPanel = false
        selectedMetric = nil; dragPlaceholder = false; heldDrag = false; openedByHover = false
        panel?.acceptsKeyFocus = false
        panel?.resignKey()
        windowHost?.interruptForDictation()
    }

    private func receiveDictationPhase(_ phase: DictationPhase) {
        guard phase != dictationPhase else { return }
        let wasPresenting = dictationPhase.presentsIsland
        dictationPhase = phase
        if phase.presentsIsland && (!wasPresenting || phase == .requestingPermission) {
            prepareDictationPresentation()
            // Expand smoothly with the same native spring physics used on collapse.
            refreshPresentation(animated: true, transitionContent: .reveal)
            routeDictationDisplay()
            return
        }
        refreshPresentation(transitionContent: wasPresenting && !phase.presentsIsland ? .dismiss : .none)
    }

    private func bindEvents() {
        subscriptions.removeAll()
        NotchShortcutsService.shared.$sessions.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] sessions in
                guard let self else { return }
                if !sessions.isEmpty {
                    if self.expanded && self.expandedPillActivity != .shortcuts { self.collapse() }
                    if self.notice != nil { self.dismissNotice() }
                } else if self.expanded && self.expandedPillActivity == .shortcuts { self.collapse() }
                self.syncMenuSpaceMonitoring()
                self.objectWillChange.send()
                self.refreshPresentation()
            }.store(in: &subscriptions)
        NotchCallService.shared.$sessions.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] sessions in
                guard let self else { return }
                if sessions.isEmpty && self.showingCall && self.expanded { self.collapse() }
                if !sessions.isEmpty && self.notice != nil { self.dismissNotice() }
                self.syncMenuSpaceMonitoring()
                self.objectWillChange.send()
                self.refreshPresentation()
                if AppFeature.mixer.isAvailable { PreciseVolumeRollerService.shared.syncWithPreferences() }
                if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
            }.store(in: &subscriptions)
        if AppFeature.dictation.isAvailable {
            DictationService.shared.$phase.removeDuplicates().receive(on: DispatchQueue.main)
                .sink { [weak self] phase in
                    self?.receiveDictationPhase(phase)
                }.store(in: &subscriptions)
        } else { dictationPhase = .idle }
        if NotchSupport.routesRecordingLiveActivity() {
            let recorder = NotchSystemRecordingService.shared
            recorder.startMonitoring()
            Publishers.CombineLatest3(recorder.$isActive.removeDuplicates(),
                                      recorder.$isPaused.removeDuplicates(),
                                      recorder.$elapsedSeconds.removeDuplicates())
                .receive(on: DispatchQueue.main)
                .sink { [weak self] isRecording, _, _ in
                    guard let self else { return }
                    if !isRecording && self.expanded && self.expandedPillActivity == .recording {
                        self.collapse()
                    }
                    self.syncMenuSpaceMonitoring()
                    self.objectWillChange.send()
                    self.refreshPresentation()
                }.store(in: &subscriptions)
        } else {
            NotchSystemRecordingService.shared.stopMonitoring()
        }
        if AppFeature.shelf.isAvailable && NotchSupport.routesShelf() {
            let shelf = ShelfService.shared
            shelf.$liveActivityRemaining.removeDuplicates()
                .combineLatest(shelf.$items.map(\.count).removeDuplicates())
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _, _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if modules.contains(.teleprompter) {
            let prompter = NotchTeleprompterService.shared
            prompter.$isPlaying.removeDuplicates()
                .combineLatest(prompter.$isPaused.removeDuplicates())
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _, _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if NotchSupport.routes(.focus) {
            NotchFocusService.shared.stateChanged
                .receive(on: DispatchQueue.main)
                .sink { [weak self] state in
                    self?.showFocus(state)
                }.store(in: &subscriptions)
        }
        if modules.contains(.timer) {
            let timer = NotchTimerService.shared
            timer.$session.removeDuplicates().combineLatest(timer.$showsSeconds.removeDuplicates())
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if modules.contains(.watch) {
            // The strip resizes with its reading, and when the area turns
            // out to hold only a picture.
            let watch = NotchWatchService.shared
            Publishers.CombineLatest3(watch.$state.removeDuplicates(), watch.$headline.removeDuplicates(),
                                      watch.$preview.map { $0 != nil }.removeDuplicates())
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if modules.contains(.music) {
            let music = NotchMusicService.shared
            music.$playback.combineLatest(music.$artwork, music.$artworkTint)
                .sink { [weak self] playback, artwork, tint in
                    // @Published sends before storing the new value. Keep the last
                    // visible track and cover before playback disappears.
                    guard playback != nil else { return }
                    self?.rememberPresentedMusic(playback: playback, artwork: artwork, tint: tint)
                }.store(in: &subscriptions)
            // Received at once, before the reading that ends the song is
            // published, so the strip leaves as its own song, cover included.
            music.trackEnds
                .sink { [weak self] in self?.holdEndingTrack() }
                .store(in: &subscriptions)
            music.$playback.map {
                MusicPlaybackStateToken(
                    hasPlayback: $0 != nil,
                    isPlaying: $0?.isPlaying == true,
                    pid: $0?.track.appPID,
                    bundle: $0?.track.appBundleIdentifier
                )
            }
            .removeDuplicates()
            // Guard the pause-hold flag synchronously on the @Published emission
            // (always on the main thread) before receive(on:) queues async work.
            // Without this, the view evaluates showsMusicActivity with
            // isPlaying=false AND isMusicPausedHolding=false for one frame,
            // causing the island to collapse and then snap back to the faded state.
            .handleEvents(receiveOutput: { [weak self] token in
                guard let self else { return }
                let timeout = NotchSupport.pauseTimeout()
                let isSame = self.isSamePlayer(pid: token.pid, bundle: token.bundle)
                let shouldHold = NotchMusicSupport.shouldHoldPause(
                    isPlaying: token.isPlaying, wasPlaying: self.wasMusicPlaying, isSamePlayer: isSame, hasPlayback: token.hasPlayback
                )
                if shouldHold && timeout > 0
                    && !self.session.locked && !self.session.sleeping && !self.session.displaysSleeping {
                    self.isMusicPausedHolding = true
                } else if !token.isPlaying && (!isSame || !token.hasPlayback) {
                    if self.isMusicPausedHolding {
                        self.isMusicPausedHolding = false
                        self.musicPauseHoldWork?.cancel()
                        self.musicPauseHoldWork = nil
                        self.lastPlayingPID = nil
                        self.lastPlayingBundle = nil
                    }
                } else if token.isPlaying && self.isMusicPausedHolding {
                    self.isMusicPausedHolding = false
                    self.musicPauseHoldWork?.cancel()
                    self.musicPauseHoldWork = nil
                }
            })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] token in
                self?.handleMusicPlaybackState(hasPlayback: token.hasPlayback, isPlaying: token.isPlaying,
                                               pid: token.pid, bundle: token.bundle)
                self?.syncMenuSpaceMonitoring()
                self?.objectWillChange.send()
                self?.refreshPresentation()
            }.store(in: &subscriptions)
            // A capsule names each new song for a moment: the song playing,
            // or the next one once the notice releases the song it held.
            music.$sources.map { $0.count > 1 }
                .combineLatest(music.$playback.map { ($0?.duration ?? 0) > 0 })
                .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
            music.$playback.map { $0?.track.title }.removeDuplicates().map { _ in () }
                .merge(with: $heldMusic.map { $0?.playback.track.title }.removeDuplicates().map { _ in () })
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.nameCapsuleSong() }
                .store(in: &subscriptions)
        }
        if NotchSupport.routes(.track) {
            // Received at once, on the main thread, while the strip still
            // shows the previous song.
            NotchMusicService.shared.trackChanges
                .sink { [weak self] in self?.scheduleTrackNotice() }
                .store(in: &subscriptions)
        }
        if modules.contains(.tools) {
            // The tools page is a rail sized by its tiles; editing or a
            // hosted utility turns it into a page.
            let launcher = QuickLauncherService.shared
            launcher.$isEditing.map { _ in () }
                .merge(with: launcher.$activeUtility.map { _ in () }, launcher.$hiddenItemsRaw.map { _ in () })
                .dropFirst(3).receive(on: DispatchQueue.main)
                .sink { [weak self] in
                    guard let self, self.expanded, self.selected == .tools, !self.showingAppPanel, !self.showingSections else { return }
                    self.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if modules.contains(.system), AppFeature.fanControl.isAvailable {
            // The fan card only exists once the page's first sample lands; the
            // strip that was sized without it reserves its row again.
            SystemMonitor.shared.$snapshot.map { $0.fanSpeeds.isEmpty }.removeDuplicates().dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, self.expanded, self.selected == .system, self.selectedMetric == nil,
                          !self.showingAppPanel, !self.showingSections else { return }
                    self.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if NotchSupport.routes(.download) {
            NotchDownloadService.shared.$items.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.syncMenuSpaceMonitoring()
                self?.objectWillChange.send()
                self?.refreshPresentation()
            }.store(in: &subscriptions)
            NotchDownloadService.shared.onArrival = { [weak self] item in
                self?.show(NotchNotice(event: .download,
                    title: FeatureStrings.notchFiles(L10n.shared.language).completed,
                    detail: item.name, symbol: "arrow.down.circle.fill"))
            }
        }
        if modules.contains(.agents) {
            // Only what changes the island's size or strip: a turn starting or
            // ending, the first read landing, which agents have cards, and
            // which are working, since each one's mark widens the strip.
            AgentUsageService.shared.$snapshot
                .map { ($0.loaded, $0.live.isEmpty && $0.weeklyReminders.isEmpty,
                        $0.seen, Set($0.activityProviders), $0.weeklyReminders) }
                .removeDuplicates(by: ==)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if modules.contains(.calendar) {
            NotchCalendarService.shared.$countdown.removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if NotchKeepAwakeSupport.showsActivity() {
            // A session starting or ending, or its end moving, which can
            // change the reading and the wings it needs.
            let awake = KeepAwakeManager.shared
            awake.$isActive.combineLatest(awake.$endDate).removeDuplicates { $0 == $1 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if NotchSupport.routes(.agents) {
            AgentUsageService.shared.events.receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.showAgentEvent($0) }
                .store(in: &subscriptions)
        }
        stopPower()
        if NotchSupport.routes(.volume) {
            bindVolumeEvents()
        }
        if NotchSupport.routes(.systemNotification) {
            NotchNotificationService.shared.received.sink { [weak self] item in
                guard let self else { return }
                let shown = self.show(NotchNotice(event: .systemNotification, title: item.content.title,
                                                 detail: item.content.body, symbol: "bell.fill", notification: item.content, notificationID: item.id))
                if shown, !self.expanded, self.captureControls == nil, !self.dragPlaceholder {
                    NotchNotificationService.shared.hideNative(item.id)
                }
            }.store(in: &subscriptions)
        }
        if NotchSupport.routes(.clipboard) {
            let history = ClipboardHistoryService.shared
            history.capturedEntry.receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                let text = FeatureStrings.clipboard(L10n.shared.language)
                self.show(NotchNotice(event: .clipboard, title: text.copied,
                                      detail: text.title, symbol: "doc.on.clipboard"))
            }.store(in: &subscriptions)
        }
        if NotchSupport.routes(.battery) || idleContent == .battery { startPower() }
    }

    private func showAgentEvent(_ event: AgentUsageEvent) {
        let text = FeatureStrings.notchAgents(L10n.shared.language)
        let locale = L10n.shared.language.formattingLocale()
        let remaining = NotchAgentSupport.limitDisplay() == .remaining
        func window(_ window: AgentLimitWindow) -> String {
            switch window.kind {
            case .session: return text.session
            case .weekly: return window.scope.map { "\(text.weekly) · \($0)" } ?? text.weekly
            case .other: return window.minutes.map { AgentFormat.duration(TimeInterval($0) * 60, locale: locale, units: 1) }
                ?? text.readoutLimit
            }
        }
        switch event {
        case .finished(let provider, let duration, let cost, _, _):
            show(NotchNotice(event: .agents, title: text.finished(provider.displayName),
                             detail: [AgentFormat.duration(duration, locale: locale), cost > 0 ? AgentFormat.cost(cost) : ""]
                                .filter { !$0.isEmpty }.joined(separator: " · "),
                             symbol: provider.symbol, agent: provider))
        case .limitWarning(let provider, let limit):
            let share = AgentFormat.percent(remaining ? limit.remainingFraction : limit.usedFraction)
            show(NotchNotice(event: .agents, title: "\(provider.displayName) · \(window(limit))",
                             detail: remaining ? text.left(share) : text.usedShare(share),
                             symbol: "exclamationmark.triangle.fill", agent: provider))
        case .limitReset(let provider, let limit):
            show(NotchNotice(event: .agents, title: "\(provider.displayName) · \(window(limit))",
                             detail: text.limitRenewed, symbol: "arrow.clockwise", agent: provider))
        case .weeklyReminder(let reminder):
            if !weeklyReminderNotices.contains(where: { $0.id == reminder.id }) { weeklyReminderNotices.append(reminder) }
            presentNextWeeklyReminder()
        case .budgetReached(let spent, _):
            show(NotchNotice(event: .agents, title: text.budgetTitle, detail: AgentFormat.cost(spent),
                             symbol: "dollarsign.circle.fill"))
        }
    }

    /// A burst of providers must not replace every reminder with the last one.
    private func presentNextWeeklyReminder() {
        let settings = AgentWeeklyReminderSettings.current()
        guard settings.enabled, settings.general, NotchAgentSupport.isEnabled() else {
            weeklyReminderNotices.removeAll()
            return
        }
        let accounts = Set(AgentAccountRegistry.enabledAccounts().map(\.id))
        weeklyReminderNotices.removeAll { reminder in
            if let id = reminder.accountID, !accounts.contains(id) { return true }
            return (reminder.window.resetsAt ?? .distantPast) <= Date()
                || !NotchAgentSupport.providers().contains(reminder.provider)
        }
        guard notice == nil, noticeCanPresent, let reminder = weeklyReminderNotices.first else { return }
        weeklyReminderNotices.removeFirst()
        let remaining = AgentFormat.percent(reminder.window.remainingFraction)
        let time = AgentFormat.duration(max(0, (reminder.window.resetsAt ?? Date()).timeIntervalSinceNow),
                                        locale: L10n.shared.language.formattingLocale(), units: 1)
        if !show(NotchNotice(event: .agents, title: "\(reminder.provider.displayName) · Use before reset",
                             detail: "\(remaining) unused · \(time) left", symbol: "clock.badge.exclamationmark",
                             agent: reminder.provider)) {
            weeklyReminderNotices.insert(reminder, at: 0)
        }
    }

    func showCurrentVolume() {
        let mixer = AppVolumeMixer.shared
        guard let volume = mixer.systemOutputVolume else { return }
        showVolume(volume, muted: mixer.systemOutputMuted)
    }

    /// The island's own output controls already show the level they set.
    /// Their changes, and the device's reading that follows, leave the open
    /// header's title in place instead of covering it with the same level.
    func noteOwnVolumeAdjustment() {
        ownVolumeAdjustmentUntil = ProcessInfo.processInfo.systemUptime + 1
    }

    private func bindVolumeEvents() {
        let mixer = AppVolumeMixer.shared
        volumeDeviceUID = mixer.currentOutputDeviceUID
        volumeBaseline = mixer.systemOutputVolume
        muteBaseline = mixer.systemOutputMuted
        mixer.$systemOutputVolume.combineLatest(mixer.$systemOutputMuted, mixer.$currentOutputDeviceUID)
            .handleEvents(receiveOutput: { [weak self] _, _, deviceUID in
                guard let self, deviceUID != self.volumeDeviceUID else { return }
                self.volumeDeviceUID = deviceUID
                self.volumeBaseline = nil
                self.muteBaseline = nil
            })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak mixer] _ in
                guard let mixer else { return }
                // Published fields arrive separately and before assignment. Read
                // the settled device and controls together on the main queue.
                self?.volumeChanged(mixer.systemOutputVolume, muted: mixer.systemOutputMuted)
            }
            .store(in: &subscriptions)
    }

    private func volumeChanged(_ volume: Double?, muted: Bool?) {
        defer { volumeBaseline = volume; muteBaseline = muted }
        guard volumeDeviceUID != nil, let volume, volumeBaseline != nil,
              volume != volumeBaseline || (muteBaseline != nil && muted != muteBaseline) else { return }
        // Volume keys still announce themselves through showCurrentVolume.
        guard !expanded || ProcessInfo.processInfo.systemUptime >= ownVolumeAdjustmentUntil else { return }
        showVolume(volume, muted: muted)
    }

    /// Levels set outside the island, like Command Bar's, report here
    /// too. The observer skips a level that matches the current one and a new
    /// output's first reading. False leaves the confirmation to the caller.
    @discardableResult
    func showVolume(_ volume: Double, muted: Bool? = nil) -> Bool {
        guard volume.isFinite else { return false }
        let value = muted == true ? 0 : min(1, max(0, volume))
        let mixer = AppVolumeMixer.shared
        let symbol = mixer.systemOutputSymbol(muted: value == 0)
        return showLevelNotice(NotchNotice(event: .volume, title: FeatureStrings.notch(L10n.shared.language).volume,
                                           detail: "\(Int((value * 100).rounded()))%",
                                           symbol: symbol, level: value))
    }

    private func startPower() {
        guard PowerSampler.hasInternalBattery else { return }
        powerSampler = PowerSampler(smc: nil)
        power = powerSampler?.sample() ?? PowerReading()
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            let owner = Unmanaged<NotchService>.fromOpaque(context).takeUnretainedValue()
            owner.powerChanged()
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() {
            powerSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    private func stopPower() {
        if let source = powerSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        powerSource = nil
        powerSampler = nil
    }

    private func powerChanged() {
        guard running, !suspended, let sampler = powerSampler else { return }
        let before = power
        let next = sampler.sample()
        power = next
        let low = (next.chargePercent ?? 100) <= 20 && (before.chargePercent ?? 0) > 20
        guard before.externalConnected != next.externalConnected || low
                || (before.isCharging && !next.isCharging && next.chargePercent == 100) else { return }
        let text = FeatureStrings.notch(L10n.shared.language)
        let title = low ? text.lowBattery : next.externalConnected
            ? (next.isCharging ? text.charging : next.chargePercent == 100
                ? text.charged : L10n.shared.s.powerPluggedIn) : text.onBattery
        show(NotchNotice(event: .battery, title: title,
                         detail: next.chargePercent.map { "\($0)%" } ?? "",
                         symbol: next.externalConnected ? "battery.100percent.bolt" : "battery.25percent"))
    }

    private func syncVisibleConsumers() {
        syncMenuSpaceMonitoring()
        guard running, !suspended else { releaseMonitor(); return }
        if fullscreenCompact || hiddenAtRestInFullscreen {
            CameraPreviewService.shared.hideEmbedded()
            // A copy on another display still shows the song playing.
            let copiesShowMusic = showsCopies && NotchSupport.watchesMusicActivity()
            if copiesShowMusic { NotchMusicService.shared.start() } else { NotchMusicService.shared.stop() }
            releaseMonitor()
            return
        }
        if !NotchCameraSupport.canPresent(expanded: expanded && !showingSections, selected: selected,
            appPanel: showingAppPanel, captureControls: captureControls != nil) {
            CameraPreviewService.shared.hideEmbedded()
        }
        if AppFeature.shelf.isAvailable {
            ShelfService.shared.setLiveActivityPaused(expanded && selected == .files && !showingSections && !showingAppPanel)
        }
        let musicWanted = modules.contains(.music) && ((expanded && (selected == .music || (selected == .controls && NotchSupport.controls().contains(.music)))
            && !showingAppPanel && !showingSections)
            || (!hiddenUntilHover && (NotchSupport.watchesMusicActivity() || NotchSupport.routes(.track))))
        if musicWanted || copiesNeedMusic { NotchMusicService.shared.start() } else { NotchMusicService.shared.stop() }
        let needs = expanded && selected == .system && selectedMetric == nil && modules.contains(.system) && !showingAppPanel && !showingSections
        var detailNeeds = expanded && !showingSections ? selectedMetric?.monitorNeeds ?? .none : .none
        if needs, AppFeature.monitorDisk.isAvailable { detailNeeds.disk = true }
        if needs, AppFeature.fanControl.isAvailable { detailNeeds.fanSpeed = true }
        SystemMonitor.shared.setNotchDetailNeeds(detailNeeds)
        if needs != notchNeedsMonitor {
            notchNeedsMonitor = needs
            SystemMonitor.shared.setNotchVisible(needs)
        }
    }

    private func releaseMonitor() {
        SystemMonitor.shared.setNotchDetailNeeds(.none)
        guard notchNeedsMonitor else { return }
        notchNeedsMonitor = false
        SystemMonitor.shared.setNotchVisible(false)
    }
}

#if VORSSAINT_DEVELOPMENT
extension NotchService {
    /// Exercises actual display geometry, native windows, and the shipped
    /// notice-copy path without input, microphone capture, or preference writes.
    static func checkConnectedDisplayNotices() -> [String] {
        let service = NotchService()
        service.probingConnectedDisplays = true
        service.running = true
        service.showsOnAllDisplays = true
        service.modules = [.controls]
        defer {
            service.closeMirrors()
            service.windowHost?.close()
            service.running = false
        }
        let screens = service.eligibleScreens
        guard screens.count >= 2 else { return ["connect at least two enabled displays"] }
        guard service.displayPreference.showsOnAllDisplays else { return ["choose Automatic or All displays"] }
        var failures: [String] = []
        for screen in screens {
            service.displayID = screen.notchDisplayID
            service.updateScreen()
            service.windowHost?.panel.alphaValue = 0
            service.refreshPresentation(animated: false)
            if service.geometry.screen != screen.frame { failures.append("interaction snapped away from \(screen.localizedName)") }
            let notice = NotchNotice(event: .systemNotification, title: "Test notification", detail: "Display handoff", symbol: "bell.fill",
                                     notification: NotchNotificationContent(app: "Test", title: "Test notification", subtitle: "", body: "Display handoff"))
            service.notice = notice
            service.refreshPresentation(animated: false)
            for other in screens where other.notchDisplayID != screen.notchDisplayID {
                if NotchSupport.hidesUntilHover(), other.safeAreaInsets.top > 0 { continue }
                guard let mirror = service.mirrors[other.notchDisplayID], mirror.model.shown,
                      mirror.model.notice == notice, mirror.model.deck == nil,
                      mirror.host.panel.isVisible,
                      mirror.host.panel.screen?.notchDisplayID == other.notchDisplayID,
                      mirror.model.size == service.mirrorNoticeSize(notice, on: mirror.model.geometry) else {
                    failures.append("notification missing or mis-sized on \(other.localizedName)")
                    continue
                }
                print("NOTICE COPY OK: \(screen.localizedName) → \(other.localizedName), physical=\(mirror.model.geometry.isNotched), size=\(mirror.model.size)")
                mirror.model.noticeExpanded = true
                service.syncMirrors()
                let preview = mirror.model.size
                let expected = service.mirrorNoticeSize(notice, on: mirror.model.geometry, expanded: true)
                if preview != expected || preview.height <= mirror.model.geometry.stripHeight
                    || mirror.host.panel.screen?.notchDisplayID != other.notchDisplayID {
                    failures.append("expanded notification missing or mis-sized on \(other.localizedName)")
                }
                let long = NotchNotice(event: .systemNotification, title: notice.title, detail: "Long message", symbol: notice.symbol,
                    notification: NotchNotificationContent(app: "Test", title: "Long message", subtitle: "", body: String(repeating: "The expanded card fits this message. ", count: 100)))
                let tall = service.mirrorNoticeSize(long, on: mirror.model.geometry, expanded: true)
                if tall.height <= preview.height || tall.height > other.frame.height - 48 {
                    failures.append("notification does not adapt to content on \(other.localizedName)")
                }
                print("NOTICE PREVIEW OK: \(other.localizedName), short=\(preview.height), long=\(tall.height)")
                mirror.model.noticeExpanded = false
                service.syncMirrors()

            }
            service.notice = nil
            service.refreshPresentation(animated: false)
            if service.mirrors.values.contains(where: { $0.model.notice != nil }) { failures.append("dismissed notification stayed on another display") }
        }
        return failures
    }
}
#endif

extension NSScreen {
    var notchPersistentID: String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(notchDisplayID)?.takeRetainedValue() else {
            return "display-\(notchDisplayID)"
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    var notchDisplayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
