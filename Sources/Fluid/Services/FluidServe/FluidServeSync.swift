import Foundation

/// CLI handler for `fluidvoice sync` / `fluid sync` (bidirectional Google Drive sync + 60-day local cache cap).
nonisolated enum FluidServeSync {
    static let usage = """
    fluidvoice sync — Bidirectional Google Drive sync (FluidVoice ↔ Hex) and local disk cache cap.

    Usage:
      fluidvoice sync [--dry-run] [--pull-only | --push-only] [--no-evict]
                      [--cache-days N] [--root PATH] [--drive-folder-id ID]
                      [--subfolder NAME] [--mirror-dir PATH] [--executor-url URL] [--json]
      fluidvoice sync status [--root PATH] [--json]
    """

    struct Options: Equatable {
        var subcommand: String = "run"
        var root: URL = FluidServeMeetings.defaultRoot()
        var mode: MeetingDriveSyncMode = .bidirectional
        var dryRun: Bool = false
        var runEviction: Bool = true
        var json: Bool = false
        var configuration: MeetingDriveSyncConfiguration = .default
    }

    enum SyncCLIError: LocalizedError, Equatable {
        case usage(String)

        var errorDescription: String? {
            switch self {
            case let .usage(msg): msg
            }
        }
    }

    static func parse(
        arguments: [String],
        baseConfiguration: MeetingDriveSyncConfiguration = .default,
        defaultRoot: URL = FluidServeMeetings.defaultRoot()
    ) throws -> Options {
        var options = Options(root: defaultRoot, configuration: baseConfiguration)
        var args = arguments
        if let first = args.first {
            if first == "-h" || first == "--help" || first == "help" {
                throw SyncCLIError.usage(Self.usage)
            }
            if first == "status" {
                options.subcommand = "status"
                args.removeFirst()
            }
        }

        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "--dry-run":
                options.dryRun = true
                idx += 1
            case "--pull-only":
                options.mode = .pullOnly
                idx += 1
            case "--push-only":
                options.mode = .pushOnly
                idx += 1
            case "--no-evict":
                options.runEviction = false
                idx += 1
            case "--json":
                options.json = true
                idx += 1
            case "--root":
                guard idx + 1 < args.count else { throw SyncCLIError.usage("--root needs a path.") }
                let expanded = (args[idx + 1] as NSString).expandingTildeInPath
                options.root = URL(fileURLWithPath: expanded, isDirectory: true)
                idx += 2
            case "--drive-folder-id":
                guard idx + 1 < args.count else { throw SyncCLIError.usage("--drive-folder-id needs an ID.") }
                options.configuration.parentFolderID = args[idx + 1]
                idx += 2
            case "--subfolder":
                guard idx + 1 < args.count else { throw SyncCLIError.usage("--subfolder needs a name.") }
                options.configuration.subfolderName = args[idx + 1]
                idx += 2
            case "--mirror-dir":
                guard idx + 1 < args.count else { throw SyncCLIError.usage("--mirror-dir needs a path.") }
                options.configuration.mirrorDirectoryPath = (args[idx + 1] as NSString).expandingTildeInPath
                idx += 2
            case "--executor-url":
                guard idx + 1 < args.count else { throw SyncCLIError.usage("--executor-url needs a URL.") }
                options.configuration.executorBaseURL = args[idx + 1]
                idx += 2
            case "--cache-days":
                guard idx + 1 < args.count, let days = Int(args[idx + 1]), days >= 0 else {
                    throw SyncCLIError.usage("--cache-days takes a non-negative integer (0 = keep all locally).")
                }
                options.configuration.localCacheDays = days
                idx += 2
            default:
                throw SyncCLIError.usage("Unknown option \(arg).\n\n\(Self.usage)")
            }
        }
        return options
    }

    static func configurationFromAppPreferences(bundleIdentifier: String = FluidServeMeetings.releaseBundleIdentifier) -> MeetingDriveSyncConfiguration {
        var config = MeetingDriveSyncConfiguration.default
        let app = bundleIdentifier as CFString
        func readString(_ key: String) -> String? {
            CFPreferencesCopyValue(key as CFString, app, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String
        }
        func readInt(_ key: String) -> Int? {
            (CFPreferencesCopyValue(key as CFString, app, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? NSNumber)?.intValue
        }
        func readBool(_ key: String) -> Bool? {
            CFPreferencesCopyValue(key as CFString, app, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Bool
        }
        if let enabled = readBool("MeetingDriveSyncEnabled") {
            config.enabled = enabled
        }
        if let parentID = readString("MeetingDriveParentFolderID"), !parentID.isEmpty {
            config.parentFolderID = parentID
        }
        if let subfolder = readString("MeetingDriveSubfolderName") {
            config.subfolderName = subfolder
        }
        if let mirror = readString("MeetingDriveMirrorPath"), !mirror.isEmpty {
            config.mirrorDirectoryPath = mirror
        }
        if let days = readInt("MeetingLocalCacheDays"), days >= 0 {
            config.localCacheDays = days
        }
        return config
    }

    static func execute(
        options: Options,
        transport: (any MeetingDriveTransport)? = nil,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) async throws -> String {
        if options.subcommand == "status" {
            let queue = MeetingDriveOfflineQueue.load(from: options.root, fileManager: fileManager)
            let cachedManifest = MeetingLocalCachePolicy.loadCachedManifest(from: options.root, fileManager: fileManager)
            let folders = MeetingFolderStore.load(from: options.root, fileManager: fileManager).folders
            let payload: [String: Any] = [
                "enabled": options.configuration.enabled,
                "parentFolderID": options.configuration.parentFolderID,
                "subfolderName": options.configuration.subfolderName,
                "mirrorDirectoryPath": options.configuration.mirrorDirectoryPath ?? NSNull(),
                "localCacheDays": options.configuration.localCacheDays,
                "queuedOfflineCount": queue.items.count,
                "cachedManifestMeetings": cachedManifest?.meetings.count ?? 0,
                "cachedManifestExportedAt": cachedManifest?.exportedAt ?? NSNull(),
                "foldersCount": folders.count,
            ]
            if options.json {
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
                return String(decoding: data, as: UTF8.self)
            }
            return """
            Drive sync: \(options.configuration.enabled ? "enabled" : "disabled")
            Drive root: \(options.configuration.parentFolderID) / \(options.configuration.subfolderName)
            Local mirror: \(options.configuration.mirrorDirectoryPath ?? "none")
            Local cache window: \(options.configuration.localCacheDays == 0 ? "forever" : "\(options.configuration.localCacheDays) days")
            Folders configured: \(folders.count)
            Cached manifest meetings: \(cachedManifest?.meetings.count ?? 0)
            Queued offline: \(queue.items.count)
            """
        }

        let report = try await MeetingDriveSyncEngine.sync(
            meetingsRoot: options.root,
            configuration: options.configuration,
            transport: transport,
            mode: options.mode,
            runEviction: options.runEviction,
            dryRun: options.dryRun,
            now: now,
            fileManager: fileManager
        )
        if options.json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            return String(decoding: data, as: UTF8.self)
        }
        var lines = [
            "Sync status: \(report.status) (\(report.transportName))",
            "Pushed: \(report.pushedCount)  Pulled: \(report.pulledCount)  Pulled as stubs: \(report.pulledAsStubCount)  Unchanged: \(report.unchangedCount)",
            "Deduplicated: \(report.deduplicatedCount)  Folders: \(report.syncedFoldersCount)  Queued offline: \(report.queuedOfflineCount)",
        ]
        if report.evictedCount > 0 {
            let mb = Double(report.bytesFreed) / 1_048_576.0
            lines.append(String(format: "Local cache evicted: %d meeting(s) (%.2f MB freed)", report.evictedCount, mb))
        }
        for warning in report.warnings {
            lines.append("Warning: \(warning)")
        }
        return lines.joined(separator: "\n")
    }
}
