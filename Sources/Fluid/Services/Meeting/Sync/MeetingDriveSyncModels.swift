import Foundation

/// Canonical shared Google Drive sync schema (`schemaVersion: 1`).
///
/// Exact structural match to `/Users/impossibletechnology/Archive/granola-export-2026-12-16/drive-sync/`
/// so Spencer's FluidVoice and Arman's Hex can read and write the same Drive folder with zero conflicts.

nonisolated struct CanonicalDriveFolderRef: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var diskFolderName: String
    var visibility: String? = nil
    var url: String? = nil
}

nonisolated struct CanonicalDriveOrganizer: Codable, Equatable, Sendable {
    var name: String
    var email: String? = nil
}

nonisolated struct CanonicalDrivePerson: Codable, Equatable, Sendable {
    var name: String
    var email: String? = nil
    var company: String? = nil
    var isNoteCreator: Bool? = nil
    var isOrganizer: Bool? = nil
}

nonisolated struct CanonicalDriveTranscriptSegment: Codable, Equatable, Sendable {
    var index: Int
    var speaker: String
    var audioSource: String
    var speakerName: String
    var clockTime: String? = nil
    var timestamp: String? = nil
    var relativeSeconds: Double? = nil
    var text: String
}

nonisolated struct CanonicalDriveChapter: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var summary: String
    var startSeconds: Double
    var endSeconds: Double
}

nonisolated struct CanonicalDriveAttachment: Codable, Equatable, Sendable {
    var name: String? = nil
    var url: String? = nil
    var mimeType: String? = nil
}

nonisolated struct CanonicalDriveRecordingContext: Codable, Equatable, Sendable {
    struct Recorder: Codable, Equatable, Sendable {
        var name: String? = nil
    }

    var description: String? = nil
    var recorder: Recorder? = nil
    var microphoneSharing: String? = nil

    private enum CodingKeys: String, CodingKey {
        case description
        case recorder
        case microphoneSharing = "microphone_sharing"
    }
}

nonisolated struct CanonicalDriveMeeting: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = Self.currentSchemaVersion
    var source: String
    var sourceId: String
    var sourceUrl: String? = nil
    var title: String
    var calendarTitle: String? = nil
    var startedAt: String? = nil
    var endedAt: String? = nil
    var createdAt: String? = nil
    var updatedAt: String? = nil
    var recordingMinutes: Int? = nil
    var primaryFolder: String
    var folders: [CanonicalDriveFolderRef]
    var organizer: CanonicalDriveOrganizer? = nil
    var attendees: [CanonicalDrivePerson]
    var calendarEventId: String? = nil
    var recurringEventId: String? = nil
    var isDuplicateRecording: Bool = false
    var primaryRecordingId: String? = nil
    var duplicateRecordingIds: [String] = []
    var summaryStatus: String
    var summaryMarkdown: String? = nil
    var privateNotesStatus: String
    var privateNotesMarkdown: String? = nil
    var attachments: [CanonicalDriveAttachment] = []
    var recordingContext: CanonicalDriveRecordingContext? = nil
    var transcriptAvailable: Bool
    var transcriptUnavailableReason: String? = nil
    var transcriptVersion: String? = nil
    var transcriptSegments: [CanonicalDriveTranscriptSegment]
    /// Optional extension shared by FluidVoice & Hex for topic chapters.
    var chapters: [CanonicalDriveChapter]? = nil

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, source, sourceId, sourceUrl, title, calendarTitle
        case startedAt, endedAt, createdAt, updatedAt, recordingMinutes
        case primaryFolder, folders, organizer, attendees
        case calendarEventId, recurringEventId, isDuplicateRecording, primaryRecordingId, duplicateRecordingIds
        case summaryStatus, summaryMarkdown, privateNotesStatus, privateNotesMarkdown
        case attachments, recordingContext
        case transcriptAvailable, transcriptUnavailableReason, transcriptVersion, transcriptSegments
        case chapters
    }

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        source: String,
        sourceId: String,
        sourceUrl: String? = nil,
        title: String,
        calendarTitle: String? = nil,
        startedAt: String? = nil,
        endedAt: String? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil,
        recordingMinutes: Int? = nil,
        primaryFolder: String = "Unfiled",
        folders: [CanonicalDriveFolderRef] = [],
        organizer: CanonicalDriveOrganizer? = nil,
        attendees: [CanonicalDrivePerson] = [],
        calendarEventId: String? = nil,
        recurringEventId: String? = nil,
        isDuplicateRecording: Bool = false,
        primaryRecordingId: String? = nil,
        duplicateRecordingIds: [String] = [],
        summaryStatus: String = "empty",
        summaryMarkdown: String? = nil,
        privateNotesStatus: String = "empty",
        privateNotesMarkdown: String? = nil,
        attachments: [CanonicalDriveAttachment] = [],
        recordingContext: CanonicalDriveRecordingContext? = nil,
        transcriptAvailable: Bool = false,
        transcriptUnavailableReason: String? = nil,
        transcriptVersion: String? = nil,
        transcriptSegments: [CanonicalDriveTranscriptSegment] = [],
        chapters: [CanonicalDriveChapter]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.source = source
        self.sourceId = sourceId
        self.sourceUrl = sourceUrl
        self.title = title
        self.calendarTitle = calendarTitle
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.recordingMinutes = recordingMinutes
        self.primaryFolder = primaryFolder
        self.folders = folders
        self.organizer = organizer
        self.attendees = attendees
        self.calendarEventId = calendarEventId
        self.recurringEventId = recurringEventId
        self.isDuplicateRecording = isDuplicateRecording
        self.primaryRecordingId = primaryRecordingId
        self.duplicateRecordingIds = duplicateRecordingIds
        self.summaryStatus = summaryStatus
        self.summaryMarkdown = summaryMarkdown
        self.privateNotesStatus = privateNotesStatus
        self.privateNotesMarkdown = privateNotesMarkdown
        self.attachments = attachments
        self.recordingContext = recordingContext
        self.transcriptAvailable = transcriptAvailable
        self.transcriptUnavailableReason = transcriptUnavailableReason
        self.transcriptVersion = transcriptVersion
        self.transcriptSegments = transcriptSegments
        self.chapters = chapters
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.source = try c.decodeIfPresent(String.self, forKey: .source) ?? "granola"
        self.sourceId = try c.decode(String.self, forKey: .sourceId)
        self.sourceUrl = try c.decodeIfPresent(String.self, forKey: .sourceUrl)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Untitled Meeting"
        self.calendarTitle = try c.decodeIfPresent(String.self, forKey: .calendarTitle)
        self.startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt)
        self.endedAt = try c.decodeIfPresent(String.self, forKey: .endedAt)
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        self.recordingMinutes = try c.decodeIfPresent(Int.self, forKey: .recordingMinutes)
        self.primaryFolder = try c.decodeIfPresent(String.self, forKey: .primaryFolder) ?? "Unfiled"
        self.folders = try c.decodeIfPresent([CanonicalDriveFolderRef].self, forKey: .folders) ?? []
        self.organizer = try c.decodeIfPresent(CanonicalDriveOrganizer.self, forKey: .organizer)
        self.attendees = try c.decodeIfPresent([CanonicalDrivePerson].self, forKey: .attendees) ?? []
        self.calendarEventId = try c.decodeIfPresent(String.self, forKey: .calendarEventId)
        self.recurringEventId = try c.decodeIfPresent(String.self, forKey: .recurringEventId)
        self.isDuplicateRecording = try c.decodeIfPresent(Bool.self, forKey: .isDuplicateRecording) ?? false
        self.primaryRecordingId = try c.decodeIfPresent(String.self, forKey: .primaryRecordingId)
        self.duplicateRecordingIds = try c.decodeIfPresent([String].self, forKey: .duplicateRecordingIds) ?? []
        self.summaryStatus = try c.decodeIfPresent(String.self, forKey: .summaryStatus) ?? "empty"
        self.summaryMarkdown = try c.decodeIfPresent(String.self, forKey: .summaryMarkdown)
        self.privateNotesStatus = try c.decodeIfPresent(String.self, forKey: .privateNotesStatus) ?? "empty"
        self.privateNotesMarkdown = try c.decodeIfPresent(String.self, forKey: .privateNotesMarkdown)
        self.attachments = (try? c.decodeIfPresent([CanonicalDriveAttachment].self, forKey: .attachments)) ?? []
        self.recordingContext = try? c.decodeIfPresent(CanonicalDriveRecordingContext.self, forKey: .recordingContext)
        self.transcriptAvailable = try c.decodeIfPresent(Bool.self, forKey: .transcriptAvailable) ?? false
        // Granola stores `transcriptUnavailableReason` as either a String or a dict `{reason: ...}`.
        if let reasonStr = try? c.decodeIfPresent(String.self, forKey: .transcriptUnavailableReason) {
            self.transcriptUnavailableReason = reasonStr
        } else if let reasonObj = try? c.decodeIfPresent([String: String].self, forKey: .transcriptUnavailableReason) {
            self.transcriptUnavailableReason = reasonObj["reason"]
        } else {
            self.transcriptUnavailableReason = nil
        }
        self.transcriptVersion = try c.decodeIfPresent(String.self, forKey: .transcriptVersion)
        self.transcriptSegments = try c.decodeIfPresent([CanonicalDriveTranscriptSegment].self, forKey: .transcriptSegments) ?? []
        self.chapters = try c.decodeIfPresent([CanonicalDriveChapter].self, forKey: .chapters)
    }
}

nonisolated struct CanonicalDriveFileDigest: Codable, Equatable, Sendable {
    var sha256: String
    var bytes: Int
}

nonisolated struct CanonicalDriveManifestCounts: Codable, Equatable, Sendable {
    var folders: Int = 0
    var meetings: Int = 0
    var primaryMeetings: Int = 0
    var duplicateRecordings: Int = 0
    var withSummary: Int = 0
    var withPrivateNotes: Int = 0
    var withTranscript: Int = 0
    var withAttachments: Int = 0
    var totalTranscriptSegments: Int = 0
    var totalTranscriptChars: Int = 0
}

nonisolated struct CanonicalDriveManifestFolder: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var diskFolderName: String
    var visibility: String? = nil
    var audience: String? = nil
    var description: String? = nil
    var url: String? = nil
    var granolaNoteCount: Int? = nil
    var archivedCount: Int? = nil
    var domainRules: [String]? = nil
    var titleKeywords: [String]? = nil
}

nonisolated struct CanonicalDriveManifestMeeting: Codable, Equatable, Sendable {
    var sourceId: String
    var source: String? = nil
    var relativePath: String
    var primaryFolder: String
    var primaryFolderDisk: String
    var folderIds: [String]
    var title: String
    var startedAt: String? = nil
    var endedAt: String? = nil
    var updatedAt: String? = nil
    var isDuplicateRecording: Bool = false
    var primaryRecordingId: String? = nil
    var hasSummary: Bool = false
    var hasPrivateNotes: Bool = false
    var hasTranscript: Bool = false
    var segmentCount: Int = 0
    var contentSha256: String
    var files: [String: CanonicalDriveFileDigest]
    var driveFileIds: [String: String]? = nil
}

nonisolated struct CanonicalDriveManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    struct Workspace: Codable, Equatable, Sendable {
        var id: String? = nil
        var displayName: String? = nil

        private enum CodingKeys: String, CodingKey {
            case id
            case displayName = "display_name"
        }
    }

    var schemaVersion: Int = Self.currentSchemaVersion
    var exportedAt: String
    var source: String
    var accountEmail: String? = nil
    var workspace: Workspace? = nil
    var counts: CanonicalDriveManifestCounts
    var unfiledCount: Int
    var folders: [String: CanonicalDriveManifestFolder]
    var metadataFiles: [String]
    var meetings: [CanonicalDriveManifestMeeting]

    static func empty(now: Date = Date(), source: String = "fluidvoice") -> Self {
        Self(
            schemaVersion: Self.currentSchemaVersion,
            exportedAt: ISO8601DateFormatter().string(from: now),
            source: source,
            accountEmail: nil,
            workspace: nil,
            counts: .init(),
            unfiledCount: 0,
            folders: [:],
            metadataFiles: [],
            meetings: []
        )
    }

    /// Recomputes `counts` and `unfiledCount` deterministically from `meetings` and `folders`.
    mutating func recomputeCounts() {
        var c = CanonicalDriveManifestCounts()
        c.folders = self.folders.count
        c.meetings = self.meetings.count
        var unfiled = 0
        var archivedPerFolder: [String: Int] = [:]
        for m in self.meetings {
            if m.isDuplicateRecording {
                c.duplicateRecordings += 1
            } else {
                c.primaryMeetings += 1
            }
            if m.hasSummary { c.withSummary += 1 }
            if m.hasPrivateNotes { c.withPrivateNotes += 1 }
            if m.hasTranscript {
                c.withTranscript += 1
                c.totalTranscriptSegments += m.segmentCount
            }
            if m.folderIds.isEmpty {
                unfiled += 1
            } else {
                for fid in m.folderIds {
                    archivedPerFolder[fid, default: 0] += 1
                }
            }
        }
        for key in self.folders.keys {
            self.folders[key]?.archivedCount = archivedPerFolder[key] ?? 0
        }
        self.counts = c
        self.unfiledCount = unfiled
    }
}

/// Configuration for shared Google Drive sync & 2-month local disk retention policy.
nonisolated struct MeetingDriveSyncConfiguration: Codable, Equatable, Sendable {
    /// Default Google Drive folder ID for the shared `Aiscend` folder.
    static let defaultAiscendFolderID = "1byZPUVyTh1m793PC-I9obh_RhFyjfmxa"
    static let defaultSubfolderName = "Meetings"
    static let defaultExecutorBaseURL = "http://localhost:4400"
    static let defaultLocalCacheDays = 60

    var enabled: Bool = true
    var parentFolderID: String = Self.defaultAiscendFolderID
    var subfolderName: String = Self.defaultSubfolderName
    var executorBaseURL: String = Self.defaultExecutorBaseURL
    var executorAccountID: String? = nil
    /// Optional local directory mirror (e.g., Google Drive for Desktop mount or local archive).
    var mirrorDirectoryPath: String? = nil
    /// Meetings older than this many days that are verified synced to Drive may be evicted to ~1 KB local stubs.
    /// `0` keeps all meetings locally forever.
    var localCacheDays: Int = Self.defaultLocalCacheDays
    var accountEmail: String? = nil

    static let `default` = Self()
}

/// Persisted at `<MeetingsRoot>/sync-queue.json` when offline or when Drive transport is temporarily unavailable.
nonisolated struct MeetingDriveOfflineQueue: Codable, Equatable, Sendable {
    struct PendingItem: Codable, Equatable, Sendable {
        var sessionID: String
        var queuedAt: Date
        var reason: String
    }

    static let fileName = "sync-queue.json"
    var items: [PendingItem] = []

    static func load(from meetingsRoot: URL, fileManager: FileManager = .default) -> Self {
        let url = meetingsRoot.appendingPathComponent(Self.fileName, isDirectory: false)
        guard let data = try? Data(contentsOf: url) else { return Self() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Self.self, from: data)) ?? Self()
    }

    func save(to meetingsRoot: URL, fileManager: FileManager = .default) throws {
        if !fileManager.fileExists(atPath: meetingsRoot.path) {
            try fileManager.createDirectory(at: meetingsRoot, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: meetingsRoot.appendingPathComponent(Self.fileName, isDirectory: false), options: .atomic)
    }

    mutating func enqueue(sessionID: String, reason: String, now: Date = Date()) {
        if let idx = self.items.firstIndex(where: { $0.sessionID == sessionID }) {
            self.items[idx].queuedAt = now
            self.items[idx].reason = reason
        } else {
            self.items.append(PendingItem(sessionID: sessionID, queuedAt: now, reason: reason))
        }
    }

    mutating func remove(sessionIDs: Set<String>) {
        self.items.removeAll { sessionIDs.contains($0.sessionID) }
    }
}
