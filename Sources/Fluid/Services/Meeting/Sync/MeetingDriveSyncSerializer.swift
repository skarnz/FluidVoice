import CryptoKit
import Foundation

/// Serialized canonical meeting bundle ready to write to `<PrimaryFolder>/<YYYY-MM-DD> - <SanitizedTitle>__<shortId>/`.
nonisolated struct CanonicalMeetingBundle: Equatable, Sendable {
    var meeting: CanonicalDriveMeeting
    var relativePath: String
    var primaryFolderDisk: String
    var meetingJSONData: Data
    var notesMarkdownData: Data
    var transcriptMarkdownData: Data
    var contentSha256: String
    var manifestEntry: CanonicalDriveManifestMeeting
}

/// Pure Foundation serializer and converter between FluidVoice local session directories and the
/// canonical Drive sync bundle format (`meeting.json`, `notes.md`, `transcript.md`, `manifest.json`).
nonisolated enum MeetingDriveSyncSerializer {
    private static let granolaNamespaceUUIDBytes: [UInt8] = [
        0xC4, 0xB9, 0xE2, 0xB4, 0x7B, 0x1A, 0x4B, 0x5E,
        0x9D, 0x8F, 0x2F, 0x8A, 0x1E, 0x6C, 0x90, 0x12,
    ]

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func shortID(from sourceId: String) -> String {
        let stripped: String
        if sourceId.hasPrefix("not_") {
            stripped = String(sourceId.dropFirst(4))
        } else {
            stripped = sourceId.replacingOccurrences(of: "-", with: "").lowercased()
        }
        let prefix = String(stripped.prefix(8))
        return prefix.isEmpty ? "00000000" : prefix
    }

    static func datePrefix(from isoString: String?) -> String {
        guard let isoString, isoString.count >= 10 else { return "0000-00-00" }
        let candidate = String(isoString.prefix(10))
        if candidate.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            return candidate
        }
        return "0000-00-00"
    }

    /// Canonical folder slug matching `build_drive_sync.py`:
    /// `<YYYY-MM-DD> - <SanitizedTitle>__<shortId>`
    static func meetingDirectorySlug(startedAt: String?, title: String, sourceId: String) -> String {
        let date = Self.datePrefix(from: startedAt)
        let sanitized = MeetingFolder.sanitizeDiskFolderName(title, maxLength: 72, fallback: "Untitled")
        let short = Self.shortID(from: sourceId)
        return "\(date) - \(sanitized)__\(short)"
    }

    static func relativePath(primaryFolderDisk: String, startedAt: String?, title: String, sourceId: String) -> String {
        let folder = MeetingFolder.sanitizeDiskFolderName(primaryFolderDisk, maxLength: 64, fallback: "Unfiled")
        let slug = Self.meetingDirectorySlug(startedAt: startedAt, title: title, sourceId: sourceId)
        return "\(folder)/\(slug)"
    }

    /// Deterministic UUIDv5 matching `import_to_fluidmeet.py` so importing/pulling the same remote
    /// meeting ID from Granola or Hex always maps to the exact same FluidVoice session UUID.
    static func deterministicSessionUUID(forSourceID sourceId: String) -> UUID {
        if let direct = UUID(uuidString: sourceId) {
            return direct
        }
        return Self.uuidv5(name: "granola:session:\(sourceId)")
    }

    static func uuidv5(name: String) -> UUID {
        var input = Data(Self.granolaNamespaceUUIDBytes)
        input.append(contentsOf: name.utf8)
        let digest = Array(Insecure.SHA1.hash(data: input))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    static func parseISO8601(_ value: String?) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        return whole.date(from: value)
    }

    static func formatISO8601WholeSeconds(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)))
    }

    // MARK: - Canonical Serialization

    static func serialize(_ meeting: CanonicalDriveMeeting) throws -> CanonicalMeetingBundle {
        let primaryFolderDisk = meeting.folders.first?.diskFolderName
            ?? (meeting.primaryFolder.isEmpty ? "Unfiled" : MeetingFolder.sanitizeDiskFolderName(meeting.primaryFolder))
        let relPath = Self.relativePath(
            primaryFolderDisk: primaryFolderDisk,
            startedAt: meeting.startedAt ?? meeting.createdAt,
            title: meeting.title,
            sourceId: meeting.sourceId
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var mjData = try encoder.encode(meeting)
        mjData.append(0x0A) // trailing newline matching Python json.dumps + "\n"

        let notesMD = Self.renderNotesMarkdown(for: meeting)
        let notesData = Data(notesMD.utf8)

        let transcriptMD = Self.renderTranscriptMarkdown(for: meeting)
        let transcriptData = Data(transcriptMD.utf8)

        let mjSha = Self.sha256Hex(mjData)
        let notesSha = Self.sha256Hex(notesData)
        let transcriptSha = Self.sha256Hex(transcriptData)

        let entry = CanonicalDriveManifestMeeting(
            sourceId: meeting.sourceId,
            source: meeting.source,
            relativePath: relPath,
            primaryFolder: meeting.primaryFolder,
            primaryFolderDisk: primaryFolderDisk,
            folderIds: meeting.folders.map(\.id),
            title: meeting.title,
            startedAt: meeting.startedAt,
            endedAt: meeting.endedAt,
            updatedAt: meeting.updatedAt,
            isDuplicateRecording: meeting.isDuplicateRecording,
            primaryRecordingId: meeting.primaryRecordingId,
            hasSummary: !(meeting.summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
            hasPrivateNotes: !(meeting.privateNotesMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
            hasTranscript: meeting.transcriptAvailable && !meeting.transcriptSegments.isEmpty,
            segmentCount: meeting.transcriptSegments.count,
            contentSha256: mjSha,
            files: [
                "meeting.json": CanonicalDriveFileDigest(sha256: mjSha, bytes: mjData.count),
                "notes.md": CanonicalDriveFileDigest(sha256: notesSha, bytes: notesData.count),
                "transcript.md": CanonicalDriveFileDigest(sha256: transcriptSha, bytes: transcriptData.count),
            ],
            driveFileIds: nil
        )

        return CanonicalMeetingBundle(
            meeting: meeting,
            relativePath: relPath,
            primaryFolderDisk: primaryFolderDisk,
            meetingJSONData: mjData,
            notesMarkdownData: notesData,
            transcriptMarkdownData: transcriptData,
            contentSha256: mjSha,
            manifestEntry: entry
        )
    }

    static func renderNotesMarkdown(for meeting: CanonicalDriveMeeting) -> String {
        let dateDisplay = meeting.startedAt ?? "Unknown date"
        let folderDisplay = meeting.folders.isEmpty
            ? "Unfiled"
            : meeting.folders.map(\.name).joined(separator: ", ")
        let attendeesDisplay: String
        if meeting.attendees.isEmpty {
            attendeesDisplay = "None recorded"
        } else {
            attendeesDisplay = meeting.attendees.map { person in
                if let email = person.email, !email.isEmpty {
                    return "\(person.name) (\(email))"
                }
                if let company = person.company, !company.isEmpty {
                    return "\(person.name) (\(company))"
                }
                return person.name
            }.joined(separator: ", ")
        }

        var lines: [String] = [
            "# \(meeting.title)",
            "",
            "- **Date:** \(dateDisplay)",
            "- **Folder:** \(folderDisplay)",
            "- **Attendees:** \(attendeesDisplay)",
        ]
        if let organizer = meeting.organizer {
            let orgStr = organizer.email.map { "\(organizer.name) (\($0))" } ?? organizer.name
            lines.append("- **Organizer:** \(orgStr)")
        }
        if let mins = meeting.recordingMinutes {
            lines.append("- **Duration:** \(mins) min")
        }
        let idLabel = meeting.source == "granola" ? "Granola ID" : "Source ID"
        lines.append("- **\(idLabel):** `\(meeting.sourceId)`")
        if meeting.isDuplicateRecording, let primary = meeting.primaryRecordingId {
            lines.append("- **Duplicate Recording Of:** `\(primary)`")
        }
        lines.append("")

        if let summary = meeting.summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            lines.append(contentsOf: ["## AI Summary", "", summary, ""])
        } else {
            lines.append(contentsOf: ["## AI Summary", "", "_No AI summary (\(meeting.summaryStatus))._", ""])
        }

        if let privateNotes = meeting.privateNotesMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines), !privateNotes.isEmpty {
            lines.append(contentsOf: ["## Private Notes", "", privateNotes, ""])
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
    }

    static func renderTranscriptMarkdown(for meeting: CanonicalDriveMeeting) -> String {
        let dateDisplay = meeting.startedAt ?? "Unknown date"
        let folderDisplay = meeting.folders.isEmpty
            ? "Unfiled"
            : meeting.folders.map(\.name).joined(separator: ", ")
        let idLabel = meeting.source == "granola" ? "Granola ID" : "Source ID"

        var lines: [String] = [
            "# \(meeting.title) — Transcript",
            "",
            "- **Date:** \(dateDisplay)",
            "- **Folder:** \(folderDisplay)",
            "- **\(idLabel):** `\(meeting.sourceId)`",
            "",
            "---",
            "",
        ]
        if !meeting.transcriptSegments.isEmpty {
            for seg in meeting.transcriptSegments {
                let prefix = seg.clockTime.map { "[\($0)] " } ?? ""
                lines.append("\(prefix)**\(seg.speakerName)**: \(seg.text)")
                lines.append("")
            }
        } else {
            let reason = meeting.transcriptUnavailableReason ?? "no_transcript"
            lines.append("_No verbatim transcript recorded (\(reason))._")
            lines.append("")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
    }

    // MARK: - Local FluidVoice Session Directory -> CanonicalDriveMeeting

    /// Reads a local FluidVoice session directory (`session.json` + optional `manual-summary-*.json`)
    /// into a `CanonicalDriveMeeting` without requiring AppKit/SwiftUI models.
    static func canonicalMeeting(
        fromSessionDirectory directory: URL,
        folderRegistry: MeetingFolderRegistry,
        timeZone: TimeZone = FluidServeMeetings.systemTimeZone(),
        fileManager: FileManager = .default
    ) throws -> CanonicalDriveMeeting? {
        let sessionURL = directory.appendingPathComponent("session.json", isDirectory: false)
        guard fileManager.fileExists(atPath: sessionURL.path) else { return nil }
        let data = try Data(contentsOf: sessionURL)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        let state = (json["state"] as? String) ?? ""
        guard ["completed", "interrupted", "failed"].contains(state) else { return nil }

        let idString = (json["id"] as? String) ?? directory.lastPathComponent
        let title = ((json["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = title.isEmpty ? "Untitled Meeting" : title
        let startedAtStr = json["startedAt"] as? String
        let endedAtStr = json["endedAt"] as? String
        let updatedAtStr = json["updatedAt"] as? String
        let startedDate = Self.parseISO8601(startedAtStr)
        let endedDate = Self.parseISO8601(endedAtStr)

        let cloudSync = json["cloudSync"] as? [String: Any]
        let source = (cloudSync?["source"] as? String) ?? "fluidvoice"
        let sourceId = (cloudSync?["sourceId"] as? String) ?? idString

        // Calendar metadata
        let calendarLink = json["calendarLink"] as? [String: Any]
        let calendarEvent = calendarLink?["event"] as? [String: Any]
        let calendarTitle = (json["calendarTitle"] as? String) ?? (calendarEvent?["title"] as? String)
        let calendarEventId = calendarEvent?["id"] as? String

        // Attendees & organizer
        var attendees: [CanonicalDrivePerson] = []
        var organizer: CanonicalDriveOrganizer?
        var seenAttendeeNames = Set<String>()
        if let rawAttendees = calendarEvent?["attendees"] as? [[String: Any]] {
            for att in rawAttendees {
                let name = ((att["displayName"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let isOrg = (att["isOrganizer"] as? Bool) ?? false
                let isCurrent = (att["isCurrentUser"] as? Bool) ?? false
                let domain = att["emailDomain"] as? String
                if isOrg {
                    organizer = CanonicalDriveOrganizer(name: name, email: nil)
                }
                if seenAttendeeNames.insert(name.lowercased()).inserted {
                    attendees.append(CanonicalDrivePerson(
                        name: name,
                        email: nil,
                        company: domain,
                        isNoteCreator: isCurrent,
                        isOrganizer: isOrg
                    ))
                }
            }
        }

        // Speakers & transcript segments
        let rawSpeakers = (json["speakers"] as? [[String: Any]]) ?? []
        var speakerNameByID: [String: String] = [:]
        var speakerTrackKindByID: [String: String] = [:]
        var speakerMergedTarget: [String: String] = [:]
        for spk in rawSpeakers {
            guard let sid = spk["id"] as? String else { continue }
            speakerNameByID[sid] = (spk["displayName"] as? String) ?? "Unknown speaker"
            speakerTrackKindByID[sid] = (spk["trackKind"] as? String) ?? "applicationAudio"
            if let merged = spk["mergedIntoSpeakerID"] as? String {
                speakerMergedTarget[sid] = merged
            }
        }

        func resolvedSpeakerID(_ sid: String) -> String {
            var current = sid
            var hops = 0
            while let next = speakerMergedTarget[current], hops < rawSpeakers.count {
                current = next
                hops += 1
            }
            return current
        }

        for spk in rawSpeakers where spk["mergedIntoSpeakerID"] == nil {
            let name = ((spk["displayName"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = name.lowercased()
            guard !name.isEmpty,
                  !lower.hasPrefix("speaker "),
                  lower != "unknown speaker",
                  lower != "system audio",
                  lower != "microphone",
                  seenAttendeeNames.insert(lower).inserted
            else { continue }
            attendees.append(CanonicalDrivePerson(
                name: name,
                email: nil,
                company: nil,
                isNoteCreator: (spk["isLocalUser"] as? Bool) ?? false,
                isOrganizer: false
            ))
        }

        let rawSegments = (json["transcriptSegments"] as? [[String: Any]]) ?? []
        let clockFormatter = DateFormatter()
        clockFormatter.locale = Locale(identifier: "en_US_POSIX")
        clockFormatter.timeZone = timeZone
        clockFormatter.dateFormat = "HH:mm:ss"

        struct RawSeg {
            var startSeconds: Double
            var speakerID: String?
            var attributionState: String?
            var text: String
        }

        var parsedSegs: [RawSeg] = []
        for seg in rawSegments {
            if (seg["isLikelyEcho"] as? Bool) == true { continue }
            let text = ((seg["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let startObj = seg["start"] as? [String: Any]
            let val = (startObj?["value"] as? NSNumber)?.doubleValue ?? 0
            let scale = (startObj?["timescale"] as? NSNumber)?.doubleValue ?? 1
            let startSec = scale > 0 ? val / scale : 0
            parsedSegs.append(RawSeg(
                startSeconds: max(0, startSec),
                speakerID: seg["speakerID"] as? String,
                attributionState: seg["attributionState"] as? String,
                text: text
            ))
        }
        parsedSegs.sort { $0.startSeconds < $1.startSeconds }

        var canonicalSegments: [CanonicalDriveTranscriptSegment] = []
        canonicalSegments.reserveCapacity(parsedSegs.count)
        for (idx, seg) in parsedSegs.enumerated() {
            let resolvedID = seg.speakerID.map(resolvedSpeakerID)
            let assigned = (seg.attributionState == nil || seg.attributionState == "assigned")
            let speakerName: String
            let audioSource: String
            if assigned, let rid = resolvedID, let name = speakerNameByID[rid] {
                speakerName = name
                let kind = speakerTrackKindByID[rid]
                audioSource = (kind == "microphone") ? "microphone" : "system_audio"
            } else {
                speakerName = "Unknown speaker"
                audioSource = "unknown"
            }
            let speakerRaw = audioSource == "microphone" ? "Microphone (\(speakerName))" : "System audio (\(speakerName))"
            let segDate = startedDate?.addingTimeInterval(seg.startSeconds)
            let clockTime = segDate.map { clockFormatter.string(from: $0) }
            let isoTimestamp = segDate.map { Self.formatISO8601WholeSeconds($0) }
            canonicalSegments.append(CanonicalDriveTranscriptSegment(
                index: idx,
                speaker: speakerRaw,
                audioSource: audioSource,
                speakerName: speakerName,
                clockTime: clockTime,
                timestamp: isoTimestamp,
                relativeSeconds: (seg.startSeconds * 1000).rounded() / 1000,
                text: seg.text
            ))
        }

        // Folders
        let rawFolderIDs = (json["folderIDs"] as? [String]) ?? []
        let rawFolderNames = (json["folderNames"] as? [String]) ?? []
        var folderRefs: [CanonicalDriveFolderRef] = []
        for (idx, fid) in rawFolderIDs.enumerated() {
            if let reg = folderRegistry.folder(matching: fid) {
                folderRefs.append(CanonicalDriveFolderRef(
                    id: reg.id,
                    name: reg.name,
                    diskFolderName: reg.diskFolderName,
                    visibility: reg.visibility,
                    url: reg.granolaURL
                ))
            } else {
                let fallbackName = idx < rawFolderNames.count ? rawFolderNames[idx] : fid
                folderRefs.append(CanonicalDriveFolderRef(
                    id: fid,
                    name: fallbackName,
                    diskFolderName: MeetingFolder.sanitizeDiskFolderName(fallbackName),
                    visibility: "workspace",
                    url: nil
                ))
            }
        }
        let primaryFolderName = folderRefs.first?.name ?? "Unfiled"

        // Summaries: prefer detailed, then executive, then first available manual summary
        var summaryMarkdown: String?
        let summaryCandidates = ["detailed", "executive", "topics", "actions", "decisions", "participants", "custom"]
        for style in summaryCandidates {
            let sumURL = directory.appendingPathComponent("manual-summary-\(style).json", isDirectory: false)
            guard let sumData = try? Data(contentsOf: sumURL),
                  let sumObj = try? JSONSerialization.jsonObject(with: sumData) as? [String: Any],
                  sumObj["providerID"] != nil,
                  let text = (sumObj["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty
            else { continue }
            summaryMarkdown = text
            break
        }

        let privateNotes = (json["notes"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let privateNotesClean = (privateNotes?.isEmpty == false) ? privateNotes : nil

        // Chapters
        var canonicalChapters: [CanonicalDriveChapter]?
        if let rawChapters = json["chapters"] as? [[String: Any]], !rawChapters.isEmpty {
            canonicalChapters = rawChapters.compactMap { ch in
                guard let chTitle = ch["title"] as? String,
                      let chSummary = ch["summary"] as? String
                else { return nil }
                return CanonicalDriveChapter(
                    id: (ch["id"] as? String) ?? UUID().uuidString,
                    title: chTitle,
                    summary: chSummary,
                    startSeconds: (ch["startSeconds"] as? NSNumber)?.doubleValue ?? 0,
                    endSeconds: (ch["endSeconds"] as? NSNumber)?.doubleValue ?? 0
                )
            }
        }

        let durationMins: Int?
        if let s = startedDate, let e = endedDate, e >= s {
            durationMins = Int((e.timeIntervalSince(s) / 60.0).rounded())
        } else if let last = canonicalSegments.last?.relativeSeconds {
            durationMins = Int((last / 60.0).rounded())
        } else {
            durationMins = nil
        }

        return CanonicalDriveMeeting(
            schemaVersion: CanonicalDriveMeeting.currentSchemaVersion,
            source: source,
            sourceId: sourceId,
            sourceUrl: nil,
            title: displayTitle,
            calendarTitle: calendarTitle,
            startedAt: startedAtStr,
            endedAt: endedAtStr,
            createdAt: startedAtStr,
            updatedAt: updatedAtStr ?? endedAtStr ?? startedAtStr,
            recordingMinutes: durationMins,
            primaryFolder: primaryFolderName,
            folders: folderRefs,
            organizer: organizer,
            attendees: attendees,
            calendarEventId: calendarEventId,
            recurringEventId: nil,
            isDuplicateRecording: false,
            primaryRecordingId: nil,
            duplicateRecordingIds: [],
            summaryStatus: summaryMarkdown != nil ? "present" : "empty",
            summaryMarkdown: summaryMarkdown,
            privateNotesStatus: privateNotesClean != nil ? "present" : "empty",
            privateNotesMarkdown: privateNotesClean,
            attachments: [],
            recordingContext: nil,
            transcriptAvailable: !canonicalSegments.isEmpty,
            transcriptUnavailableReason: canonicalSegments.isEmpty ? "no_transcript" : nil,
            transcriptVersion: nil,
            transcriptSegments: canonicalSegments,
            chapters: canonicalChapters
        )
    }

    // MARK: - CanonicalDriveMeeting -> Local FluidVoice Session Directory

    /// Materializes a `CanonicalDriveMeeting` into a valid FluidVoice `session.json` (plus optional
    /// `manual-summary-detailed.json`) compatible with `MeetingSessionStore.loadHistory()`.
    /// When `asEvictedStub` is true, writes a ~1 KB metadata-only stub without `transcriptSegments`.
    @discardableResult
    static func materializeLocalSession(
        from meeting: CanonicalDriveMeeting,
        manifestEntry: CanonicalDriveManifestMeeting?,
        into meetingsRoot: URL,
        asEvictedStub: Bool = false,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) throws -> UUID {
        let sessionID = Self.deterministicSessionUUID(forSourceID: meeting.sourceId)
        let sessionDir = meetingsRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        if !fileManager.fileExists(atPath: sessionDir.path) {
            try fileManager.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        }

        let startedDate = Self.parseISO8601(meeting.startedAt)
            ?? Self.parseISO8601(meeting.createdAt)
            ?? now
        let endedDate: Date
        if let parsedEnd = Self.parseISO8601(meeting.endedAt), parsedEnd >= startedDate {
            endedDate = parsedEnd
        } else if let mins = meeting.recordingMinutes, mins > 0 {
            endedDate = startedDate.addingTimeInterval(TimeInterval(mins * 60))
        } else {
            endedDate = startedDate
        }
        let updatedDate = max(startedDate, Self.parseISO8601(meeting.updatedAt) ?? endedDate)

        let appTrackID = Self.uuidv5(name: "granola:track:\(meeting.sourceId):applicationAudio")
        let micTrackID = Self.uuidv5(name: "granola:track:\(meeting.sourceId):microphone")
        let zeroTimebase: [String: Any] = [
            "machTimebaseDenominator": 1,
            "machTimebaseNumerator": 1,
            "startedHostTime": 0,
        ]
        let stoppedHealth: [String: Any] = [
            "droppedSampleCount": 0,
            "level": 0,
            "status": "stopped",
        ]
        let audioTracks: [[String: Any]] = [
            [
                "chunks": [] as [Any],
                "health": stoppedHealth,
                "id": appTrackID.uuidString,
                "kind": "applicationAudio",
                "sourceDisplayName": "System audio (\(meeting.source))",
                "sourceIdentifier": "\(meeting.source)-sync-system-audio",
                "timebase": zeroTimebase,
            ],
            [
                "chunks": [] as [Any],
                "health": stoppedHealth,
                "id": micTrackID.uuidString,
                "kind": "microphone",
                "sourceDisplayName": "Microphone (\(meeting.source))",
                "sourceIdentifier": "\(meeting.source)-sync-microphone",
                "timebase": zeroTimebase,
            ],
        ]

        // Build speakers & segments
        var speakersByKey: [String: [String: Any]] = [:]
        var speakersList: [[String: Any]] = []
        var segmentsList: [[String: Any]] = []

        func speakerID(trackKind: String, displayName: String, isLocal: Bool) -> String {
            let clean = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = clean.isEmpty ? (trackKind == "microphone" ? "Microphone" : "System audio") : clean
            let key = "\(trackKind)|\(name.lowercased())"
            if let existing = speakersByKey[key], let id = existing["id"] as? String {
                return id
            }
            let sid = Self.uuidv5(name: "granola:speaker:\(meeting.sourceId):\(trackKind):\(name.lowercased())").uuidString
            let spk: [String: Any] = [
                "displayName": name,
                "id": sid,
                "identityCandidates": [] as [Any],
                "isLocalUser": isLocal,
                "trackKind": trackKind,
            ]
            speakersByKey[key] = spk
            speakersList.append(spk)
            return sid
        }

        // Seed speakers from attendees so evicted stubs still show participant names
        for att in meeting.attendees {
            let isLocal = att.isNoteCreator == true
            _ = speakerID(trackKind: isLocal ? "microphone" : "applicationAudio", displayName: att.name, isLocal: isLocal)
        }

        if !asEvictedStub {
            var prevStartMs: Int64 = 0
            for (idx, seg) in meeting.transcriptSegments.enumerated() {
                let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let isMic = seg.audioSource == "microphone"
                let trackKind = isMic ? "microphone" : "applicationAudio"
                let trackID = isMic ? micTrackID.uuidString : appTrackID.uuidString
                let spkID = speakerID(trackKind: trackKind, displayName: seg.speakerName, isLocal: isMic)
                let startMs = max(prevStartMs, Int64(((seg.relativeSeconds ?? Double(idx * 5)) * 1000).rounded()))
                let endMs = max(startMs + 500, startMs + Int64(max(1000, min(15_000, text.count * 50))))
                prevStartMs = startMs
                segmentsList.append([
                    "attributionState": "assigned",
                    "completeness": "complete",
                    "end": ["timescale": 1000, "value": endMs],
                    "id": Self.uuidv5(name: "granola:seg:\(meeting.sourceId):\(idx)").uuidString,
                    "isLikelyEcho": false,
                    "overlap": "none",
                    "revision": 0,
                    "sourceTrackID": trackID,
                    "speakerID": spkID,
                    "start": ["timescale": 1000, "value": startMs],
                    "status": "final",
                    "text": text,
                ])
            }
        }

        let summaryPreview = meeting.summaryMarkdown
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(280)) }

        let contentSha = manifestEntry?.contentSha256 ?? (try? Self.serialize(meeting).contentSha256) ?? ""
        let relPath = manifestEntry?.relativePath ?? Self.relativePath(
            primaryFolderDisk: meeting.folders.first?.diskFolderName ?? meeting.primaryFolder,
            startedAt: meeting.startedAt,
            title: meeting.title,
            sourceId: meeting.sourceId
        )

        var cloudSyncObj: [String: Any] = [
            "cachedHasPrivateNotes": !(meeting.privateNotesMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
            "cachedHasSummary": !(meeting.summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
            "cachedSegmentCount": meeting.transcriptSegments.count,
            "cloudSyncedAt": Self.formatISO8601WholeSeconds(now),
            "contentSha256": contentSha,
            "driveRelativePath": relPath,
            "isLocallyEvicted": asEvictedStub,
            "source": meeting.source,
            "sourceId": meeting.sourceId,
        ]
        if asEvictedStub {
            cloudSyncObj["evictedAt"] = Self.formatISO8601WholeSeconds(now)
        }
        if let summaryPreview, !summaryPreview.isEmpty {
            cloudSyncObj["cachedSummaryPreview"] = summaryPreview
        }
        if let driveFileIds = manifestEntry?.driveFileIds, !driveFileIds.isEmpty {
            cloudSyncObj["driveFileIDs"] = driveFileIds
        }

        var sessionObj: [String: Any] = [
            "audioTracks": audioTracks,
            "cloudSync": cloudSyncObj,
            "endedAt": Self.formatISO8601WholeSeconds(endedDate),
            "events": [] as [Any],
            "failures": [] as [Any],
            "id": sessionID.uuidString,
            "languageCode": "en",
            "mode": "systemAudio",
            "processingAttempts": [] as [Any],
            "retention": [
                "audioDeletedAt": Self.formatISO8601WholeSeconds(endedDate),
            ],
            "schemaVersion": 1,
            "selectedMicrophone": [
                "captureDeviceID": "\(meeting.source)-sync-microphone",
                "displayName": "Synced (\(meeting.source))",
                "identitySchemaVersion": 2,
                "role": "unknown",
            ],
            "speakers": speakersList,
            "startedAt": Self.formatISO8601WholeSeconds(startedDate),
            "state": "completed",
            "timebase": zeroTimebase,
            "title": meeting.title,
            "transcriptSegments": segmentsList,
            "transcriptTimeDomain": "meetingRelative",
            "updatedAt": Self.formatISO8601WholeSeconds(updatedDate),
        ]

        if let calendarTitle = meeting.calendarTitle, !calendarTitle.isEmpty {
            sessionObj["calendarTitle"] = calendarTitle
        }
        if !meeting.folders.isEmpty {
            sessionObj["folderIDs"] = meeting.folders.map(\.id)
            sessionObj["folderNames"] = meeting.folders.map(\.name)
        }
        if let notes = meeting.privateNotesMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            sessionObj["notes"] = notes
        }
        if let chapters = meeting.chapters, !chapters.isEmpty {
            sessionObj["chapters"] = chapters.map { ch in
                [
                    "id": UUID(uuidString: ch.id)?.uuidString ?? Self.uuidv5(name: "chapter:\(meeting.sourceId):\(ch.id)").uuidString,
                    "title": ch.title,
                    "summary": ch.summary,
                    "startSeconds": ch.startSeconds,
                    "endSeconds": ch.endSeconds,
                ] as [String: Any]
            }
        }

        let sessionData = try JSONSerialization.data(withJSONObject: sessionObj, options: [.prettyPrinted, .sortedKeys])
        try sessionData.write(to: sessionDir.appendingPathComponent("session.json", isDirectory: false), options: .atomic)

        // Write saved AI summary file when present (kept even for evicted stubs because summaries are small and valuable!)
        if let summary = meeting.summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            let summaryObj: [String: Any] = [
                "generatedAt": updatedDate.timeIntervalSinceReferenceDate,
                "modelID": "\(meeting.source)-sync",
                "modelName": meeting.source.capitalized,
                "providerID": "\(meeting.source)-sync",
                "providerName": meeting.source.capitalized,
                "text": summary,
                "transcriptHash": contentSha,
                "transcriptHashVersion": 2,
            ]
            let sumData = try JSONSerialization.data(withJSONObject: summaryObj, options: [.prettyPrinted, .sortedKeys])
            try sumData.write(to: sessionDir.appendingPathComponent("manual-summary-detailed.json", isDirectory: false), options: .atomic)
        }

        return sessionID
    }
}
