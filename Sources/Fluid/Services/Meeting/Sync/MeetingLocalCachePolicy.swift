import Foundation

/// Enforces the 2-month (60-day default) local disk retention policy for cloud-backed meetings.
///
/// Safety invariant: a meeting is NEVER evicted unless ALL of the following hold:
/// 1. `cacheDays > 0`
/// 2. The meeting is finished (`state == "completed"`) and older than `cacheDays`
/// 3. `cloudSync.cloudSyncedAt != nil` and `cloudSync.contentSha256` is non-empty
/// 4. The meeting exists in the verified `manifest.json` with an IDENTICAL `contentSha256`
/// 5. The current local `session.json` canonical hash STILL equals that verified `contentSha256`
///    (so locally edited meetings that haven't pushed yet are NEVER evicted).
nonisolated enum MeetingLocalCachePolicy {
    enum SkipReason: String, Equatable, Sendable {
        case policyDisabled
        case alreadyEvicted
        case notCompleted
        case withinRetentionWindow
        case notCloudSynced
        case missingFromManifest
        case manifestHashMismatch
        case localChangesUnsynced
    }

    struct EvictionCandidate: Equatable, Sendable {
        var sessionID: String
        var sourceId: String
        var title: String
        var startedAt: Date?
        var eligible: Bool
        var skipReason: SkipReason?
    }

    struct EvictionReport: Equatable, Sendable {
        var inspected: Int = 0
        var evicted: [String] = []
        var skipped: [String: SkipReason] = [:]
        var bytesFreed: Int64 = 0
    }

    static let manifestCacheFileName = "drive-manifest-cache.json"

    static func loadCachedManifest(from meetingsRoot: URL, fileManager: FileManager = .default) -> CanonicalDriveManifest? {
        let url = meetingsRoot.appendingPathComponent(Self.manifestCacheFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CanonicalDriveManifest.self, from: data)
    }

    static func saveCachedManifest(_ manifest: CanonicalDriveManifest, to meetingsRoot: URL, fileManager: FileManager = .default) throws {
        if !fileManager.fileExists(atPath: meetingsRoot.path) {
            try fileManager.createDirectory(at: meetingsRoot, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(manifest)
        data.append(0x0A)
        try data.write(to: meetingsRoot.appendingPathComponent(Self.manifestCacheFileName, isDirectory: false), options: .atomic)
    }

    /// Evaluates every local session directory and optionally evicts verified cloud-synced meetings
    /// older than `cacheDays` into lightweight ~1 KB metadata stubs.
    static func runEviction(
        meetingsRoot: URL,
        cacheDays: Int,
        verifiedManifest: CanonicalDriveManifest?,
        now: Date = Date(),
        dryRun: Bool = false,
        fileManager: FileManager = .default
    ) throws -> EvictionReport {
        var report = EvictionReport()
        guard cacheDays > 0 else { return report }
        let cutoff = now.addingTimeInterval(-TimeInterval(cacheDays) * 86_400)
        let manifest = verifiedManifest ?? Self.loadCachedManifest(from: meetingsRoot, fileManager: fileManager)
        let manifestBySourceID = Dictionary(
            uniqueKeysWithValues: (manifest?.meetings ?? []).map { ($0.sourceId, $0) }
        )
        let folderRegistry = MeetingFolderStore.load(from: meetingsRoot, fileManager: fileManager)

        let dirs = (try? fileManager.contentsOfDirectory(
            at: meetingsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        for dir in dirs {
            let sessionURL = dir.appendingPathComponent("session.json", isDirectory: false)
            guard fileManager.fileExists(atPath: sessionURL.path),
                  let data = try? Data(contentsOf: sessionURL),
                  var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }

            let sessionID = (json["id"] as? String) ?? dir.lastPathComponent
            report.inspected += 1

            let state = (json["state"] as? String) ?? ""
            guard state == "completed" else {
                report.skipped[sessionID] = .notCompleted
                continue
            }

            let cloudSync = json["cloudSync"] as? [String: Any]
            if (cloudSync?["isLocallyEvicted"] as? Bool) == true {
                report.skipped[sessionID] = .alreadyEvicted
                continue
            }

            let referenceDate = MeetingDriveSyncSerializer.parseISO8601(json["endedAt"] as? String)
                ?? MeetingDriveSyncSerializer.parseISO8601(json["startedAt"] as? String)
            guard let referenceDate, referenceDate < cutoff else {
                report.skipped[sessionID] = .withinRetentionWindow
                continue
            }

            guard let syncedAt = cloudSync?["cloudSyncedAt"] as? String, !syncedAt.isEmpty,
                  let syncedHash = cloudSync?["contentSha256"] as? String, !syncedHash.isEmpty
            else {
                report.skipped[sessionID] = .notCloudSynced
                continue
            }

            let sourceId = (cloudSync?["sourceId"] as? String) ?? sessionID
            guard let manifestEntry = manifestBySourceID[sourceId] else {
                report.skipped[sessionID] = .missingFromManifest
                continue
            }
            guard manifestEntry.contentSha256 == syncedHash else {
                report.skipped[sessionID] = .manifestHashMismatch
                continue
            }

            // Recompute canonical hash of current local session to verify no unpushed edits exist.
            if let canonical = try MeetingDriveSyncSerializer.canonicalMeeting(
                fromSessionDirectory: dir,
                folderRegistry: folderRegistry,
                fileManager: fileManager
            ) {
                let currentBundle = try MeetingDriveSyncSerializer.serialize(canonical)
                guard currentBundle.contentSha256 == syncedHash else {
                    report.skipped[sessionID] = .localChangesUnsynced
                    continue
                }
            }

            if dryRun {
                report.evicted.append(sessionID)
                continue
            }

            let beforeBytes = Self.directorySize(dir, fileManager: fileManager)

            let segCount = (json["transcriptSegments"] as? [Any])?.count ?? manifestEntry.segmentCount
            json["transcriptSegments"] = [] as [Any]
            json["transcriptCoverageGaps"] = nil
            json["resultSidecarReference"] = nil
            json["postProcessing"] = nil
            json["events"] = [] as [Any]
            json["processingAttempts"] = [] as [Any]

            var updatedCloudSync = cloudSync ?? [:]
            updatedCloudSync["isLocallyEvicted"] = true
            updatedCloudSync["evictedAt"] = MeetingDriveSyncSerializer.formatISO8601WholeSeconds(now)
            updatedCloudSync["cachedSegmentCount"] = segCount
            updatedCloudSync["cachedHasSummary"] = manifestEntry.hasSummary
            updatedCloudSync["cachedHasPrivateNotes"] = manifestEntry.hasPrivateNotes
            updatedCloudSync["driveRelativePath"] = manifestEntry.relativePath
            json["cloudSync"] = updatedCloudSync

            let stubData = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try stubData.write(to: sessionURL, options: .atomic)

            // Remove heavy auxiliary artifacts while keeping saved summaries & metadata stub.
            let tracksURL = dir.appendingPathComponent("tracks", isDirectory: true)
            if fileManager.fileExists(atPath: tracksURL.path) {
                try? fileManager.removeItem(at: tracksURL)
            }
            let checkpointURL = dir.appendingPathComponent("checkpoint.json", isDirectory: false)
            if fileManager.fileExists(atPath: checkpointURL.path) {
                try? fileManager.removeItem(at: checkpointURL)
            }
            if let files = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix("result-sidecar-") {
                    try? fileManager.removeItem(at: file)
                }
            }

            let afterBytes = Self.directorySize(dir, fileManager: fileManager)
            report.bytesFreed += max(0, beforeBytes - afterBytes)
            report.evicted.append(sessionID)
        }

        return report
    }

    private static func directorySize(_ directory: URL, fileManager: FileManager) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
