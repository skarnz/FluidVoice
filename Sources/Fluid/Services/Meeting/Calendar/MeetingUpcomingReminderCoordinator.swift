import AppKit
import Combine
import Foundation

/// Proactively surfaces a Granola-style floating "Join & Record" banner shortly before scheduled
/// calendar meetings start, with 1-click Join & Record, Join only, Snooze, and per-event dismiss.
@MainActor
final class MeetingUpcomingReminderCoordinator {
    static let postStartGraceSeconds: TimeInterval = 90
    static let defaultSnoozeSeconds: TimeInterval = 120

    private let calendarStore: MeetingCalendarStore
    private let settings: SettingsStore
    private let promptController: MeetingUpcomingPromptController
    private let isIdle: @MainActor () -> Bool
    private let onJoinAndRecord: (MeetingCalendarEvent, Bool) -> Void

    private var cancellables = Set<AnyCancellable>()
    private var wakeTask: Task<Void, Never>?
    private var dismissedEventIDs: Set<String> = []
    private var startedEventIDs: Set<String> = []
    private var snoozedUntilByEventID: [String: Date] = [:]
    private var isRunning = false

    init(
        calendarStore: MeetingCalendarStore,
        settings: SettingsStore = .shared,
        promptController: MeetingUpcomingPromptController = .shared,
        isIdle: (@MainActor () -> Bool)? = nil,
        onJoinAndRecord: @escaping (MeetingCalendarEvent, Bool) -> Void
    ) {
        self.calendarStore = calendarStore
        self.settings = settings
        self.promptController = promptController
        if let isIdle {
            self.isIdle = isIdle
        } else {
            let gate = LiveDetectionActivityGate()
            self.isIdle = { gate.isIdle }
        }
        self.onJoinAndRecord = onJoinAndRecord
    }

    func start() {
        guard !self.isRunning else { return }
        self.isRunning = true

        self.promptController.onJoinAndRecord = { [weak self] event in
            self?.handleJoinAndRecord(event, openJoinLink: true)
        }
        self.promptController.onRecordOnly = { [weak self] event in
            self?.handleJoinAndRecord(event, openJoinLink: false)
        }
        self.promptController.onJoinOnly = { [weak self] event in
            self?.handleJoinOnly(event)
        }
        self.promptController.onSnooze = { [weak self] event in
            self?.handleSnooze(event)
        }
        self.promptController.onDismiss = { [weak self] event in
            self?.handleDismiss(event)
        }
        self.promptController.onDisableReminders = { [weak self] in
            self?.settings.meetingUpcomingPromptEnabled = false
            self?.promptController.hide()
        }

        self.calendarStore.$events
            .sink { [weak self] _ in
                self?.evaluate(at: Date())
            }
            .store(in: &self.cancellables)

        self.settings.objectWillChange
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.evaluate(at: Date())
            }
            .store(in: &self.cancellables)

        self.evaluate(at: Date())
    }

    func stop() {
        guard self.isRunning else { return }
        self.isRunning = false
        self.cancellables.removeAll()
        self.wakeTask?.cancel()
        self.wakeTask = nil
        self.promptController.hide()
    }

    func markStarted(eventID: String) {
        self.startedEventIDs.insert(eventID)
        if self.promptController.event?.id == eventID {
            self.promptController.hide()
        }
    }

    func evaluate(at now: Date = Date()) {
        self.wakeTask?.cancel()
        self.wakeTask = nil

        guard self.isRunning,
              self.settings.fluidMeetEnabled,
              self.settings.meetingCalendarEnabled,
              self.settings.meetingUpcomingPromptEnabled
        else {
            self.promptController.hide()
            return
        }

        let events = self.calendarStore.events
        let leadSeconds = self.settings.meetingUpcomingLeadSeconds

        // Prune expired state for old events that are no longer in the active window.
        let activeIDs = Set(events.map(\.id))
        self.dismissedEventIDs = self.dismissedEventIDs.intersection(activeIDs)
        self.startedEventIDs = self.startedEventIDs.intersection(activeIDs)
        self.snoozedUntilByEventID = self.snoozedUntilByEventID.filter { activeIDs.contains($0.key) && $0.value > now }

        if let candidate = Self.nextReminderCandidate(
            in: events,
            at: now,
            leadSeconds: leadSeconds,
            dismissedIDs: self.dismissedEventIDs,
            startedIDs: self.startedEventIDs,
            snoozedUntil: self.snoozedUntilByEventID
        ) {
            if self.isIdle(), MeetingDetectionPromptController.shared.request == nil {
                if self.promptController.event?.id != candidate.id {
                    self.promptController.present(candidate)
                }
            } else {
                // Re-check shortly in case dictation or a brief busy state clears.
                self.scheduleWake(after: 5)
            }
            return
        }

        if let shown = self.promptController.event,
           now.timeIntervalSince(shown.start) > Self.postStartGraceSeconds || shown.end <= now
        {
            self.promptController.hide()
        }

        if let nextWake = Self.nextWakeDate(
            in: events,
            at: now,
            leadSeconds: leadSeconds,
            dismissedIDs: self.dismissedEventIDs,
            startedIDs: self.startedEventIDs,
            snoozedUntil: self.snoozedUntilByEventID
        ) {
            self.scheduleWake(after: max(1, nextWake.timeIntervalSince(now)))
        }
    }

    private func scheduleWake(after seconds: TimeInterval) {
        let clamped = min(max(1, seconds), 3_600)
        self.wakeTask?.cancel()
        self.wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(clamped))
            guard !Task.isCancelled else { return }
            self?.evaluate(at: Date())
        }
    }

    private func handleJoinAndRecord(_ event: MeetingCalendarEvent, openJoinLink: Bool) {
        self.startedEventIDs.insert(event.id)
        self.promptController.hide()
        self.onJoinAndRecord(event, openJoinLink)
    }

    private func handleJoinOnly(_ event: MeetingCalendarEvent) {
        self.dismissedEventIDs.insert(event.id)
        self.promptController.hide()
        if let url = event.primaryJoinLink?.joinURL {
            NSWorkspace.shared.open(url)
        }
    }

    private func handleSnooze(_ event: MeetingCalendarEvent) {
        self.snoozedUntilByEventID[event.id] = Date().addingTimeInterval(Self.defaultSnoozeSeconds)
        self.promptController.hide()
        self.evaluate(at: Date())
    }

    private func handleDismiss(_ event: MeetingCalendarEvent) {
        self.dismissedEventIDs.insert(event.id)
        self.promptController.hide()
        self.evaluate(at: Date())
    }

    // MARK: - Pure Selection Helpers (Unit-Testable)

    nonisolated static func nextReminderCandidate(
        in events: [MeetingCalendarEvent],
        at now: Date,
        leadSeconds: TimeInterval,
        dismissedIDs: Set<String>,
        startedIDs: Set<String>,
        snoozedUntil: [String: Date]
    ) -> MeetingCalendarEvent? {
        events
            .filter { event in
                guard event.isLikelyMeeting,
                      !event.isDeclinedByCurrentUser,
                      event.end > now,
                      !dismissedIDs.contains(event.id),
                      !startedIDs.contains(event.id)
                else { return false }
                if let until = snoozedUntil[event.id], until > now {
                    return false
                }
                let earliest = event.start.addingTimeInterval(-leadSeconds)
                let latest = event.start.addingTimeInterval(Self.postStartGraceSeconds)
                return now >= earliest && now <= latest
            }
            .min { ($0.start, $0.primaryJoinLink?.joinURL == nil ? 1 : 0, $0.title) < ($1.start, $1.primaryJoinLink?.joinURL == nil ? 1 : 0, $1.title) }
    }

    nonisolated static func nextWakeDate(
        in events: [MeetingCalendarEvent],
        at now: Date,
        leadSeconds: TimeInterval,
        dismissedIDs: Set<String>,
        startedIDs: Set<String>,
        snoozedUntil: [String: Date]
    ) -> Date? {
        var earliestWake: Date?
        for event in events {
            guard event.isLikelyMeeting,
                  !event.isDeclinedByCurrentUser,
                  event.end > now,
                  !dismissedIDs.contains(event.id),
                  !startedIDs.contains(event.id)
            else { continue }
            let triggerDate: Date
            if let until = snoozedUntil[event.id], until > now {
                triggerDate = until
            } else {
                triggerDate = event.start.addingTimeInterval(-leadSeconds)
            }
            guard triggerDate > now else { continue }
            if earliestWake.map({ triggerDate < $0 }) ?? true {
                earliestWake = triggerDate
            }
        }
        return earliestWake
    }
}
