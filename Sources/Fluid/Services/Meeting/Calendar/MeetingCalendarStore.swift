import AppKit
import Combine
import EventKit
import Foundation

/// Background EventKit holder kept alive so macOS delivers `.EKEventStoreChanged` updates promptly.
private actor MeetingCalendarStoreReader {
    private lazy var store = EKEventStore()
    private var lastSourceRefreshAt: Date?

    func fetchEvents(
        from start: Date,
        until end: Date,
        excluding ids: Set<String>,
        allowSourceRefresh: Bool
    ) -> [MeetingCalendarEvent] {
        guard !Task.isCancelled else { return [] }
        let now = Date()
        let shouldRefreshSources: Bool
        if allowSourceRefresh {
            shouldRefreshSources = self.lastSourceRefreshAt.map { now.timeIntervalSince($0) >= 300 } ?? true
        } else {
            shouldRefreshSources = false
        }
        if shouldRefreshSources {
            self.lastSourceRefreshAt = now
        }
        return EventKitMeetingCalendarProvider.upcomingEvents(
            in: self.store,
            from: start,
            until: end,
            excluding: ids,
            refreshSources: shouldRefreshSources
        )
    }
}

/// Shared, reactive calendar store backing the Home upcoming strip, Menu Bar upcoming items,
/// and proactive pre-meeting "Join & Record" banner.
@MainActor
final class MeetingCalendarStore: ObservableObject {
    @Published private(set) var events: [MeetingCalendarEvent] = []
    @Published private(set) var hasLoaded = false

    private let reader = MeetingCalendarStoreReader()
    private let settings: SettingsStore
    private var cancellables = Set<AnyCancellable>()
    private var refreshTask: Task<Void, Never>?
    private var boundaryTimerTask: Task<Void, Never>?
    private var isStarted = false

    init(settings: SettingsStore = .shared) {
        self.settings = settings
    }

    func start() {
        guard !self.isStarted else { return }
        self.isStarted = true

        NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.refresh(allowSourceRefresh: true)
            }
            .store(in: &self.cancellables)

        self.settings.objectWillChange
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.refresh(allowSourceRefresh: false)
            }
            .store(in: &self.cancellables)

        self.refresh(allowSourceRefresh: true)
    }

    func stop() {
        guard self.isStarted else { return }
        self.isStarted = false
        self.cancellables.removeAll()
        self.refreshTask?.cancel()
        self.refreshTask = nil
        self.boundaryTimerTask?.cancel()
        self.boundaryTimerTask = nil
        self.events = []
        self.hasLoaded = false
    }

    func refresh(allowSourceRefresh: Bool = false) {
        guard self.settings.fluidMeetEnabled,
              self.settings.meetingCalendarEnabled,
              EventKitMeetingCalendarProvider().access() == .granted
        else {
            self.refreshTask?.cancel()
            self.boundaryTimerTask?.cancel()
            self.events = []
            self.hasLoaded = true
            return
        }

        let excluded = self.settings.meetingCalendarDisabledIDs
        let order = self.settings.meetingCalendarOrder
        let leadSeconds = self.settings.meetingUpcomingLeadSeconds
        self.refreshTask?.cancel()
        self.refreshTask = Task { [weak self] in
            guard let self else { return }
            let now = Date()
            let windowStart = now.addingTimeInterval(-30 * 60)
            let dayStart = Calendar.current.startOfDay(for: now)
            let windowEnd = Calendar.current.date(byAdding: .day, value: 7, to: dayStart)
                ?? now.addingTimeInterval(7 * 86_400)
            let raw = await self.reader.fetchEvents(
                from: windowStart,
                until: windowEnd,
                excluding: excluded,
                allowSourceRefresh: allowSourceRefresh
            )
            guard !Task.isCancelled else { return }
            let deduped = Self.deduplicated(raw, calendarOrder: order)
            self.events = deduped
            self.hasLoaded = true
            self.scheduleNextBoundaryRefresh(for: deduped, now: Date(), leadSeconds: leadSeconds)
        }
    }

    /// Meetings currently in progress (started within the last 30 min and not yet ended) followed by upcoming meetings.
    func upcomingMeetings(at now: Date = Date(), limit: Int = 3, requireLikelyMeeting: Bool = false) -> [MeetingCalendarEvent] {
        let candidates = self.events.filter { event in
            guard event.end > now, !event.isDeclinedByCurrentUser else { return false }
            if requireLikelyMeeting, !event.isLikelyMeeting { return false }
            let isInProgress = event.start <= now && now.timeIntervalSince(event.start) <= 30 * 60
            return isInProgress || event.start > now
        }
        return Array(candidates.prefix(limit))
    }

    var nextMeeting: MeetingCalendarEvent? {
        self.upcomingMeetings(limit: 1, requireLikelyMeeting: true).first
            ?? self.upcomingMeetings(limit: 1, requireLikelyMeeting: false).first
    }

    private func scheduleNextBoundaryRefresh(for events: [MeetingCalendarEvent], now: Date, leadSeconds: TimeInterval) {
        self.boundaryTimerTask?.cancel()
        let calendar = Calendar.current
        let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
            ?? now.addingTimeInterval(3_600)
        var nextFire = min(midnight, now.addingTimeInterval(15 * 60))

        for event in events {
            let candidates = [
                event.start.addingTimeInterval(-leadSeconds),
                event.start,
                event.end,
            ]
            for date in candidates where date > now.addingTimeInterval(1) {
                if date < nextFire {
                    nextFire = date
                }
            }
        }

        let delay = max(2, nextFire.timeIntervalSince(now))
        self.boundaryTimerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.refresh(allowSourceRefresh: false)
        }
    }

    /// Removes duplicate copies of the same invite appearing across multiple calendars, respecting user calendar rank.
    nonisolated static func deduplicated(_ events: [MeetingCalendarEvent], calendarOrder: [String]) -> [MeetingCalendarEvent] {
        let positions = Dictionary(calendarOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let sorted = events.sorted { lhs, rhs in
            let leftRank = positions[lhs.calendarID] ?? positions.count
            let rightRank = positions[rhs.calendarID] ?? positions.count
            return (lhs.start, leftRank, lhs.end, lhs.title, lhs.id)
                < (rhs.start, rightRank, rhs.end, rhs.title, rhs.id)
        }
        var kept: [MeetingCalendarEvent] = []
        for event in sorted {
            let isDuplicate = kept.contains { existing in
                existing.start == event.start
                    && existing.end == event.end
                    && existing.title.caseInsensitiveCompare(event.title) == .orderedSame
            }
            if !isDuplicate {
                kept.append(event)
            }
        }
        return kept
    }
}
