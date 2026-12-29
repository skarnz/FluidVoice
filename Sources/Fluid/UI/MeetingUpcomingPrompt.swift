import AppKit
import Combine
import SwiftUI

/// Non-activating floating pre-meeting toast modeled after Granola's upcoming call banner:
/// pops up shortly before a scheduled meeting with 1-click "Join & Record", "Join only",
/// "Record without joining", "Snooze 2 min", and per-event dismiss.
@MainActor
final class MeetingUpcomingPromptController: ObservableObject {
    static let shared = MeetingUpcomingPromptController()
    static let panelSize = NSSize(width: 488, height: 84)
    private static let autoDismissSeconds: TimeInterval = 90

    @Published private(set) var event: MeetingCalendarEvent?
    @Published private(set) var isHovered = false

    var onJoinAndRecord: ((MeetingCalendarEvent) -> Void)?
    var onRecordOnly: ((MeetingCalendarEvent) -> Void)?
    var onJoinOnly: ((MeetingCalendarEvent) -> Void)?
    var onSnooze: ((MeetingCalendarEvent) -> Void)?
    var onDismiss: ((MeetingCalendarEvent) -> Void)?
    var onDisableReminders: (() -> Void)?

    private var panel: NSPanel?
    private var autoDismissTask: Task<Void, Never>?

    private init() {}

    func present(_ event: MeetingCalendarEvent) {
        self.event = event
        self.isHovered = false
        let panel = self.ensurePanel()
        self.placePanel(panel)
        panel.orderFrontRegardless()
        self.scheduleAutoDismiss(for: event.id)
    }

    func hide() {
        self.autoDismissTask?.cancel()
        self.autoDismissTask = nil
        self.panel?.orderOut(nil)
        self.event = nil
        self.isHovered = false
    }

    func setHovered(_ hovered: Bool) {
        self.isHovered = hovered
        if hovered {
            self.autoDismissTask?.cancel()
            self.autoDismissTask = nil
        } else if let event = self.event {
            self.scheduleAutoDismiss(for: event.id)
        }
    }

    func joinAndRecordTapped() {
        guard let event = self.event else { return }
        self.onJoinAndRecord?(event)
    }

    func recordOnlyTapped() {
        guard let event = self.event else { return }
        self.onRecordOnly?(event)
    }

    func joinOnlyTapped() {
        guard let event = self.event else { return }
        self.onJoinOnly?(event)
    }

    func snoozeTapped() {
        guard let event = self.event else { return }
        self.onSnooze?(event)
    }

    func dismissTapped() {
        guard let event = self.event else { return }
        self.onDismiss?(event)
    }

    func disableRemindersTapped() {
        self.onDisableReminders?()
    }

    private func scheduleAutoDismiss(for eventID: String) {
        self.autoDismissTask?.cancel()
        self.autoDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.autoDismissSeconds))
            guard !Task.isCancelled, let self, self.event?.id == eventID, !self.isHovered else { return }
            self.hide()
        }
    }

    private func ensurePanel() -> NSPanel {
        if let existing = self.panel {
            return existing
        }
        let content = AnyView(
            AdaptiveAppTheme(accent: SettingsStore.shared.accentColor) {
                MeetingUpcomingPromptContent(controller: self)
            }
        )
        let panel = MeetingFloatingPanelFactory.make(size: Self.panelSize, resizable: false, content: content)
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        self.panel = panel
        return panel
    }

    private func placePanel(_ panel: NSPanel) {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let margin: CGFloat = 18
        let origin = NSPoint(
            x: visible.maxX - panel.frame.width - margin,
            y: visible.maxY - panel.frame.height - margin
        )
        panel.setFrameOrigin(origin)
    }
}

private struct MeetingUpcomingPromptContent: View {
    @ObservedObject var controller: MeetingUpcomingPromptController
    @Environment(\.theme) private var theme

    var body: some View {
        Group {
            if let event = self.controller.event {
                TimelineView(.periodic(from: .now, by: 15)) { timeline in
                    self.content(for: event, now: timeline.date)
                }
            } else {
                Color.clear
            }
        }
        .onHover { hovering in
            self.controller.setHovered(hovering)
        }
    }

    private func content(for event: MeetingCalendarEvent, now: Date) -> some View {
        let hasJoinLink = event.primaryJoinLink?.joinURL != nil
        return HStack(spacing: 10) {
            FluidCloseButton(title: "Dismiss") {
                self.controller.dismissTapped()
            }

            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(self.theme.palette.accent.opacity(0.16))
                Image(systemName: event.primaryJoinLink?.service.symbolName ?? "calendar.badge.clock")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(self.theme.palette.accent)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(event.title)
                    .help(event.title)
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.theme.palette.primaryText)
                    .lineLimit(1)

                Text(Self.subtitle(for: event, now: now))
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if hasJoinLink {
                FluidSplitAction(title: "Join & Record") {
                    self.controller.joinAndRecordTapped()
                } options: {
                    Button("Join only") { self.controller.joinOnlyTapped() }
                    Button("Record without joining") { self.controller.recordOnlyTapped() }
                    Button("Snooze 2 min") { self.controller.snoozeTapped() }
                    Divider()
                    Button("Don’t remind before meetings") { self.controller.disableRemindersTapped() }
                }
            } else {
                FluidSplitAction(title: "Record") {
                    self.controller.recordOnlyTapped()
                } options: {
                    Button("Snooze 2 min") { self.controller.snoozeTapped() }
                    Divider()
                    Button("Don’t remind before meetings") { self.controller.disableRemindersTapped() }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: MeetingUpcomingPromptController.panelSize.width, height: MeetingUpcomingPromptController.panelSize.height)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(self.theme.look.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(self.theme.palette.primaryText.opacity(0.12), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.28), radius: 16, y: 6)
        )
    }

    static func subtitle(for event: MeetingCalendarEvent, now: Date) -> String {
        let deltaSeconds = event.start.timeIntervalSince(now)
        let timing: String
        if deltaSeconds > 90 {
            let mins = Int(ceil(deltaSeconds / 60))
            timing = "Starts in \(mins) min"
        } else if deltaSeconds > 15 {
            timing = "Starts in 1 min"
        } else {
            timing = "Starting now"
        }

        var parts = [timing]
        if let service = event.primaryJoinLink?.service.displayName {
            parts.append(service)
        }
        if let people = event.attendeeSummary {
            parts.append(people)
        }
        return parts.joined(separator: " · ")
    }
}
