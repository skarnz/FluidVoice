import Foundation

/// Bidirectional shared Google Drive sync engine for FluidVoice ↔ Hex interoperability.
nonisolated enum MeetingDriveSyncMode: String, Codable, Sendable {
    case bidirectional
    case pushOnly
    case pullOnly
}

nonisolated struct MeetingDriveSyncReport: Codable, Equatable, Sendable {
    var status: String
    var transportName: String
    var pushedCount: Int = 0
    var pulledCount: Int = 0
    var pulledAsStubCount: Int = 0
    var unchangedCount: Int = 0
    var deduplicatedCount: Int = 0
    var queuedOfflineCount: Int = 0
    var evictedCount: Int = 0
    var bytesFreed: Int64 = 0
    var syncedFoldersCount: Int = 0
    var warnings: [String] = []
}

nonisolated enum MeetingDriveSyncEngine {
    static let manifestFileName = "manifest.json"

    /// Resolves the best available transport according to configuration:
    /// 1. Local mirror directory (if configured),
    /// 2. Executor HTTP/MCP (`http://localhost:4400`),
    /// 3. Direct Google Drive v3 OAuth token in Keychain.
    static func resolveTransport(for config: MeetingDriveSyncConfiguration) async -> (any MeetingDriveTransport)? {
        if let mirror = config.mirrorDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !mirror.isEmpty {
            let expanded = (mirror as NSString).expandingTildeInPath
            return LocalDirectoryDriveTransport(rootDirectory: URL(fileURLWithPath: expanded, isDirectory: true))
        }
        if let executorURL = URL(string: config.executorBaseURL) {
            let executor = ExecutorDriveTransport(
                baseURL: executorURL,
                parentFolderID: config.parentFolderID,
                subfolderName: config.subfolderName,
                accountID: config.executorAccountID
            )
            if await executor.isAvailable() {
                return executor
            }
        }
        let rest = GoogleDriveRESTTransport(
            parentFolderID: config.parentFolderID,
            subfolderName: config.subfolderName
        )
        if await rest.isAvailable() {
            return rest
        }
        return nil
    }

    /// Runs a full bidirectional (or push-only / pull-only) sync against the shared Drive folder,
    /// queueing unsynced sessions cleanly if offline and optionally running the 60-day local cache cap.
    static func sync(
        meetingsRoot: URL,
        configuration: MeetingDriveSyncConfiguration = .default,
        transport: (any MeetingDriveTransport)? = nil,
        mode: MeetingDriveSyncMode = .bidirectional,
        runEviction: Bool = true,
        dryRun: Bool = false,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) async throws -> MeetingDriveSyncReport {
        var folderRegistry = MeetingFolderStore.load(from: meetingsRoot, fileManager: fileManager)
        let activeTransport: (any MeetingDriveTransport)?
        if let transport {
            activeTransport = await transport.isAvailable() ? transport : nil
        } else {
            activeTransport = await Self.resolveTransport(for: configuration)
        }

        // Offline / unauthenticated fallback: queue any unsynced local meetings and exit cleanly.
        guard let remote = activeTransport else {
            var queue = MeetingDriveOfflineQueue.load(from: meetingsRoot, fileManager: fileManager)
            let localDirs = Self.sessionDirectories(in: meetingsRoot, fileManager: fileManager)
            for dir in localDirs {
                guard let info = Self.readLocalSyncMeta(in: dir) else { continue }
                if info.isEvicted { continue }
                if info.cloudSyncedAt == nil || info.contentSha256 == nil {
                    queue.enqueue(sessionID: info.sessionID, reason: "offline", now: now)
                }
            }
            if !dryRun {
                try? queue.save(to: meetingsRoot, fileManager: fileManager)
            }
            return MeetingDriveSyncReport(
                status: "queued_offline",
                transportName: "offline",
                queuedOfflineCount: queue.items.count,
                warnings: ["Drive transport unavailable; \(queue.items.count) meeting(s) queued for next sync."]
            )
        }

        var report = MeetingDriveSyncReport(status: "ok", transportName: remote.transportName)

        // 1. Load remote manifest (or start fresh).
        var remoteManifest: CanonicalDriveManifest
        if let manifestData = try await remote.readFile(relativePath: Self.manifestFileName),
           let decoded = try? JSONDecoder().decode(CanonicalDriveManifest.self, from: manifestData)
        {
            remoteManifest = decoded
        } else {
            remoteManifest = CanonicalDriveManifest.empty(now: now, source: "fluidvoice")
        }

        // Merge folders bidirectionally (manifest <-> folders.json).
        let remoteFolders = remoteManifest.folders.values.map { mf in
            MeetingFolder(
                id: mf.id,
                name: mf.name,
                diskFolderName: mf.diskFolderName,
                description: mf.description,
                visibility: mf.visibility,
                domainRules: mf.domainRules ?? [],
                titleKeywords: mf.titleKeywords ?? [],
                granolaURL: mf.url
            )
        }
        if !remoteFolders.isEmpty {
            folderRegistry.mergeFolders(remoteFolders, now: now)
            if !dryRun {
                try MeetingFolderStore.save(folderRegistry, to: meetingsRoot, fileManager: fileManager)
            }
        }
        for folder in folderRegistry.folders {
            var mf = remoteManifest.folders[folder.id] ?? CanonicalDriveManifestFolder(
                id: folder.id,
                name: folder.name,
                diskFolderName: folder.diskFolderName
            )
            mf.name = folder.name
            mf.diskFolderName = folder.diskFolderName
            if mf.description == nil { mf.description = folder.description }
            if mf.visibility == nil { mf.visibility = folder.visibility }
            if mf.url == nil { mf.url = folder.granolaURL }
            if !folder.domainRules.isEmpty { mf.domainRules = folder.domainRules }
            if !folder.titleKeywords.isEmpty { mf.titleKeywords = folder.titleKeywords }
            remoteManifest.folders[folder.id] = mf
        }
        report.syncedFoldersCount = folderRegistry.folders.count

        // Index remote manifest entries by sourceId (deduplicating any stray duplicate rows).
        var manifestBySourceID: [String: CanonicalDriveManifestMeeting] = [:]
        var calendarDedupKeyToSourceID: [String: String] = [:]
        for entry in remoteManifest.meetings {
            if manifestBySourceID[entry.sourceId] != nil {
                report.deduplicatedCount += 1
            }
            manifestBySourceID[entry.sourceId] = entry
        }

        // Index local sessions by sourceId and sessionID.
        let localDirs = Self.sessionDirectories(in: meetingsRoot, fileManager: fileManager)
        var localBySourceID: [String: URL] = [:]
        var syncedLocalSessionIDs = Set<String>()

        for dir in localDirs {
            guard let meta = Self.readLocalSyncMeta(in: dir) else { continue }
            localBySourceID[meta.sourceId] = dir
            if let calKey = meta.calendarDedupKey {
                calendarDedupKeyToSourceID[calKey] = meta.sourceId
            }
        }

        var manifestChanged = false

        // 2. Push local finished sessions (when mode == .bidirectional or .pushOnly).
        if mode == .bidirectional || mode == .pushOnly {
            for dir in localDirs {
                guard let meta = Self.readLocalSyncMeta(in: dir) else { continue }
                if meta.isEvicted {
                    // Never overwrite a cloud record with an empty evicted stub!
                    report.unchangedCount += 1
                    continue
                }
                guard let canonical = try MeetingDriveSyncSerializer.canonicalMeeting(
                    fromSessionDirectory: dir,
                    folderRegistry: folderRegistry,
                    fileManager: fileManager
                ) else { continue }

                var bundle = try MeetingDriveSyncSerializer.serialize(canonical)

                if let existingRemote = manifestBySourceID[canonical.sourceId] {
                    if existingRemote.contentSha256 == bundle.contentSha256 {
                        report.unchangedCount += 1
                        if !dryRun, meta.cloudSyncedAt == nil || meta.contentSha256 != bundle.contentSha256 {
                            try Self.stampLocalCloudSync(
                                in: dir,
                                source: canonical.source,
                                sourceId: canonical.sourceId,
                                contentSha256: bundle.contentSha256,
                                relativePath: existingRemote.relativePath,
                                driveFileIDs: existingRemote.driveFileIds,
                                now: now
                            )
                        }
                        syncedLocalSessionIDs.insert(meta.sessionID)
                        continue
                    }

                    // Conflict check: if remote is newer than local, prefer merging remote non-empty fields first.
                    let localUpdated = MeetingDriveSyncSerializer.parseISO8601(canonical.updatedAt) ?? .distantPast
                    let remoteUpdated = MeetingDriveSyncSerializer.parseISO8601(existingRemote.updatedAt) ?? .distantPast
                    if mode == .bidirectional, remoteUpdated > localUpdated,
                       let remoteBytes = try await remote.readFile(relativePath: "\(existingRemote.relativePath)/meeting.json"),
                       let remoteMeeting = try? JSONDecoder().decode(CanonicalDriveMeeting.self, from: remoteBytes)
                    {
                        let merged = Self.mergeConflict(local: canonical, remote: remoteMeeting)
                        bundle = try MeetingDriveSyncSerializer.serialize(merged)
                        if !dryRun {
                            _ = try MeetingDriveSyncSerializer.materializeLocalSession(
                                from: merged,
                                manifestEntry: bundle.manifestEntry,
                                into: meetingsRoot,
                                asEvictedStub: false,
                                now: now,
                                fileManager: fileManager
                            )
                        }
                    }
                }

                if dryRun {
                    report.pushedCount += 1
                    continue
                }

                let mjID = try await remote.writeFile(
                    bundle.meetingJSONData,
                    relativePath: "\(bundle.relativePath)/meeting.json",
                    mimeType: "application/json"
                )
                let notesID = try await remote.writeFile(
                    bundle.notesMarkdownData,
                    relativePath: "\(bundle.relativePath)/notes.md",
                    mimeType: "text/markdown"
                )
                let transcriptID = try await remote.writeFile(
                    bundle.transcriptMarkdownData,
                    relativePath: "\(bundle.relativePath)/transcript.md",
                    mimeType: "text/markdown"
                )
                let fileIDs = [
                    "meeting.json": mjID,
                    "notes.md": notesID,
                    "transcript.md": transcriptID,
                ]

                var updatedEntry = bundle.manifestEntry
                updatedEntry.driveFileIds = fileIDs
                manifestBySourceID[canonical.sourceId] = updatedEntry
                manifestChanged = true

                try Self.stampLocalCloudSync(
                    in: dir,
                    source: canonical.source,
                    sourceId: canonical.sourceId,
                    contentSha256: bundle.contentSha256,
                    relativePath: bundle.relativePath,
                    driveFileIDs: fileIDs,
                    now: now
                )
                syncedLocalSessionIDs.insert(meta.sessionID)
                report.pushedCount += 1
            }
        }

        // 3. Pull remote meetings missing locally (when mode == .bidirectional or .pullOnly).
        if mode == .bidirectional || mode == .pullOnly {
            let cacheCutoff: Date? = configuration.localCacheDays > 0
                ? now.addingTimeInterval(-TimeInterval(configuration.localCacheDays) * 86_400)
                : nil

            for (sourceId, entry) in manifestBySourceID.sorted(by: { $0.key < $1.key }) {
                if localBySourceID[sourceId] != nil { continue }

                guard let remoteBytes = try await remote.readFile(relativePath: "\(entry.relativePath)/meeting.json"),
                      let remoteMeeting = try? JSONDecoder().decode(CanonicalDriveMeeting.self, from: remoteBytes)
                else {
                    report.warnings.append("Could not read remote meeting.json at \(entry.relativePath)")
                    continue
                }

                // Deduplicate against already-present local sessions sharing the same calendar event + start time.
                if let calID = remoteMeeting.calendarEventId,
                   let started = MeetingDriveSyncSerializer.parseISO8601(remoteMeeting.startedAt)
                {
                    let dedupKey = "\(calID)|\(Int(started.timeIntervalSince1970 / 300))"
                    if calendarDedupKeyToSourceID[dedupKey] != nil {
                        report.deduplicatedCount += 1
                        continue
                    }
                }

                let meetingDate = MeetingDriveSyncSerializer.parseISO8601(remoteMeeting.endedAt)
                    ?? MeetingDriveSyncSerializer.parseISO8601(remoteMeeting.startedAt)
                let shouldPullAsStub = cacheCutoff.map { cutoff in
                    meetingDate.map { $0 < cutoff } ?? false
                } ?? false

                if !dryRun {
                    _ = try MeetingDriveSyncSerializer.materializeLocalSession(
                        from: remoteMeeting,
                        manifestEntry: entry,
                        into: meetingsRoot,
                        asEvictedStub: shouldPullAsStub,
                        now: now,
                        fileManager: fileManager
                    )
                }
                if shouldPullAsStub {
                    report.pulledAsStubCount += 1
                } else {
                    report.pulledCount += 1
                }
            }
        }

        // 4. Write updated manifest.json remotely and cache locally.
        remoteManifest.meetings = manifestBySourceID.values.sorted {
            ($0.startedAt ?? "") > ($1.startedAt ?? "")
        }
        remoteManifest.exportedAt = MeetingDriveSyncSerializer.formatISO8601WholeSeconds(now)
        if let email = configuration.accountEmail, !email.isEmpty {
            remoteManifest.accountEmail = email
        }
        remoteManifest.recomputeCounts()

        if !dryRun {
            if manifestChanged || remoteManifest.meetings.isEmpty == false {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var manifestData = try encoder.encode(remoteManifest)
                manifestData.append(0x0A)
                if manifestChanged {
                    _ = try await remote.writeFile(
                        manifestData,
                        relativePath: Self.manifestFileName,
                        mimeType: "application/json"
                    )
                }
                try MeetingLocalCachePolicy.saveCachedManifest(remoteManifest, to: meetingsRoot, fileManager: fileManager)
            }

            // Drain offline queue for synced sessions.
            var queue = MeetingDriveOfflineQueue.load(from: meetingsRoot, fileManager: fileManager)
            if !syncedLocalSessionIDs.isEmpty {
                queue.remove(sessionIDs: syncedLocalSessionIDs)
                try? queue.save(to: meetingsRoot, fileManager: fileManager)
            }
            report.queuedOfflineCount = queue.items.count
        }

        // 5. Enforce 60-day local cache cap on verified synced meetings.
        if runEviction, configuration.localCacheDays > 0 {
            let eviction = try MeetingLocalCachePolicy.runEviction(
                meetingsRoot: meetingsRoot,
                cacheDays: configuration.localCacheDays,
                verifiedManifest: remoteManifest,
                now: now,
                dryRun: dryRun,
                fileManager: fileManager
            )
            report.evictedCount = eviction.evicted.count
            report.bytesFreed = eviction.bytesFreed
        }

        return report
    }

    /// Hydrates a locally evicted (cloud-backed) meeting on demand from Google Drive or local mirror.
    static func hydrate(
        sessionID: UUID,
        meetingsRoot: URL,
        configuration: MeetingDriveSyncConfiguration = .default,
        transport: (any MeetingDriveTransport)? = nil,
        fileManager: FileManager = .default
    ) async throws -> CanonicalDriveMeeting? {
        let dir = meetingsRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        let sessionURL = dir.appendingPathComponent("session.json", isDirectory: false)
        guard let data = try? Data(contentsOf: sessionURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cloudSync = json["cloudSync"] as? [String: Any],
              let relPath = cloudSync["driveRelativePath"] as? String
        else { return nil }

        let activeTransport: (any MeetingDriveTransport)?
        if let transport {
            activeTransport = transport
        } else {
            activeTransport = await Self.resolveTransport(for: configuration)
        }
        guard let remote = activeTransport else { return nil }

        guard let meetingBytes = try await remote.readFile(relativePath: "\(relPath)/meeting.json") else {
            return nil
        }
        let meeting = try JSONDecoder().decode(CanonicalDriveMeeting.self, from: meetingBytes)
        let cachedManifest = MeetingLocalCachePolicy.loadCachedManifest(from: meetingsRoot, fileManager: fileManager)
        let manifestEntry = cachedManifest?.meetings.first { $0.sourceId == meeting.sourceId }
        _ = try MeetingDriveSyncSerializer.materializeLocalSession(
            from: meeting,
            manifestEntry: manifestEntry,
            into: meetingsRoot,
            asEvictedStub: false,
            fileManager: fileManager
        )
        return meeting
    }

    // MARK: - Conflict Merge & Helpers

    /// Non-destructive merge when both local and remote changed: newest `updatedAt` wins scalar
    /// fields, while non-empty summaries, private notes, folders, and transcripts are preserved.
    static func mergeConflict(local: CanonicalDriveMeeting, remote: CanonicalDriveMeeting) -> CanonicalDriveMeeting {
        let localDate = MeetingDriveSyncSerializer.parseISO8601(local.updatedAt) ?? .distantPast
        let remoteDate = MeetingDriveSyncSerializer.parseISO8601(remote.updatedAt) ?? .distantPast
        var winner = remoteDate >= localDate ? remote : local
        let other = remoteDate >= localDate ? local : remote

        if (winner.summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
           let otherSummary = other.summaryMarkdown, !otherSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            winner.summaryMarkdown = otherSummary
            winner.summaryStatus = "present"
        }
        if (winner.privateNotesMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
           let otherNotes = other.privateNotesMarkdown, !otherNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            winner.privateNotesMarkdown = otherNotes
            winner.privateNotesStatus = "present"
        }
        if winner.folders.isEmpty, !other.folders.isEmpty {
            winner.folders = other.folders
            winner.primaryFolder = other.primaryFolder
        }
        if winner.transcriptSegments.isEmpty, !other.transcriptSegments.isEmpty {
            winner.transcriptSegments = other.transcriptSegments
            winner.transcriptAvailable = true
        }
        return winner
    }

    private struct LocalSyncMeta {
        var sessionID: String
        var sourceId: String
        var cloudSyncedAt: String?
        var contentSha256: String?
        var isEvicted: Bool
        var calendarDedupKey: String?
    }

    private static func sessionDirectories(in root: URL, fileManager: FileManager) -> [URL] {
        let items = (try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return items.filter {
            fileManager.fileExists(atPath: $0.appendingPathComponent("session.json", isDirectory: false).path)
        }
    }

    private static func readLocalSyncMeta(in directory: URL) -> LocalSyncMeta? {
        let sessionURL = directory.appendingPathComponent("session.json", isDirectory: false)
        guard let data = try? Data(contentsOf: sessionURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let state = (json["state"] as? String) ?? ""
        guard ["completed", "interrupted", "failed"].contains(state) else { return nil }

        let sessionID = (json["id"] as? String) ?? directory.lastPathComponent
        let cloudSync = json["cloudSync"] as? [String: Any]
        let sourceId = (cloudSync?["sourceId"] as? String) ?? sessionID
        var calKey: String?
        if let calLink = json["calendarLink"] as? [String: Any],
           let event = calLink["event"] as? [String: Any],
           let calID = event["id"] as? String,
           let started = MeetingDriveSyncSerializer.parseISO8601(json["startedAt"] as? String)
        {
            calKey = "\(calID)|\(Int(started.timeIntervalSince1970 / 300))"
        }
        return LocalSyncMeta(
            sessionID: sessionID,
            sourceId: sourceId,
            cloudSyncedAt: cloudSync?["cloudSyncedAt"] as? String,
            contentSha256: cloudSync?["contentSha256"] as? String,
            isEvicted: (cloudSync?["isLocallyEvicted"] as? Bool) == true,
            calendarDedupKey: calKey
        )
    }

    private static func stampLocalCloudSync(
        in directory: URL,
        source: String,
        sourceId: String,
        contentSha256: String,
        relativePath: String,
        driveFileIDs: [String: String]?,
        now: Date
    ) throws {
        let sessionURL = directory.appendingPathComponent("session.json", isDirectory: false)
        let data = try Data(contentsOf: sessionURL)
        guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        var cloudSync = (json["cloudSync"] as? [String: Any]) ?? [:]
        cloudSync["source"] = source
        cloudSync["sourceId"] = sourceId
        cloudSync["cloudSyncedAt"] = MeetingDriveSyncSerializer.formatISO8601WholeSeconds(now)
        cloudSync["contentSha256"] = contentSha256
        cloudSync["driveRelativePath"] = relativePath
        if let driveFileIDs, !driveFileIDs.isEmpty {
            cloudSync["driveFileIDs"] = driveFileIDs
        }
        json["cloudSync"] = cloudSync
        let updated = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        try updated.write(to: sessionURL, options: .atomic)
    }
}
