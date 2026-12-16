@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingGranolaFoldersDriveSyncTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        self.tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingPart5Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.tempRoot)
    }

    // MARK: - 5a. Granola-Style Titles, People & Structured Notes

    func testCalendarTitleIsDefaultAndPreservedSeparatelyAfterRename() throws {
        var session = self.makeCompletedSession(
            title: "Meeting",
            defaultTitleBase: "Meeting",
            startedAt: Date(timeIntervalSince1970: 1_765_000_000)
        )
        let attendee = try XCTUnwrap(MeetingCalendarAttendee(
            url: "mailto:jeb@baliseauto.com",
            name: "Jeb Balise",
            isCurrentUser: false,
            isOrganizer: true,
            response: .accepted
        ))
        XCTAssertEqual(attendee.emailDomain, "baliseauto.com")

        let event = MeetingCalendarEvent(
            id: "evt-balise-1",
            calendarID: "cal-work",
            title: "Flash Car Wash — Portal Migration & SOW 3 Support",
            start: session.startedAt,
            end: session.startedAt.addingTimeInterval(1800),
            attendees: [attendee]
        )
        session.linkCalendarEvent(event, source: .automatic)

        XCTAssertEqual(session.title, "Flash Car Wash — Portal Migration & SOW 3 Support")
        XCTAssertEqual(session.calendarTitle, "Flash Car Wash — Portal Migration & SOW 3 Support")
        XCTAssertFalse(session.canTakeGeneratedTitle, "Non-generic calendar invite title should stay default")

        // User renames meeting: calendarTitle remains preserved separately.
        session.title = "Balise SOW 3 Kickoff"
        XCTAssertEqual(session.calendarTitle, "Flash Car Wash — Portal Migration & SOW 3 Support")
    }

    func testGenericCalendarTitleAllowsAITitleWhilePreservingCalendarTitle() throws {
        var session = self.makeCompletedSession(
            title: "Meeting",
            defaultTitleBase: "Meeting",
            startedAt: Date(timeIntervalSince1970: 1_765_000_000)
        )
        let event = MeetingCalendarEvent(
            id: "evt-generic",
            calendarID: "cal-work",
            title: "Zoom Meeting",
            start: session.startedAt,
            end: session.startedAt.addingTimeInterval(1800),
            attendees: []
        )
        session.linkCalendarEvent(event, source: .automatic)
        XCTAssertTrue(MeetingTitleGeneration.isGenericCalendarTitle("Zoom Meeting"))
        XCTAssertTrue(MeetingTitleGeneration.isGenericCalendarTitle("Meeting"))
        XCTAssertFalse(MeetingTitleGeneration.isGenericCalendarTitle("FreeAxez QC Architecture Review"))
        XCTAssertTrue(session.canTakeGeneratedTitle)

        XCTAssertTrue(session.applyGeneratedTitle("Spencer & Arman — Aiscend Weekly Debrief"))
        XCTAssertEqual(session.title, "Spencer & Arman — Aiscend Weekly Debrief")
        XCTAssertEqual(session.calendarTitle, "Zoom Meeting")
    }

    func testAdHocTitleContextIncludesAttendeesDomainsFolderAndTitleCaseUpTo80Chars() async throws {
        var session = self.makeCompletedSession(
            title: "Meeting",
            defaultTitleBase: "Meeting",
            startedAt: Date(timeIntervalSince1970: 1_765_000_000),
            transcriptText: Array(repeating: "portal migration support for Flash Car Wash SOW 3", count: 10).joined(separator: " ")
        )
        session.speakers[0].displayName = "Spencer Karns"
        let flashAttendee = try XCTUnwrap(MeetingCalendarAttendee(
            url: "mailto:ops@flashcarwash.biz",
            name: "Jeb Balise",
            isCurrentUser: false,
            isOrganizer: false,
            response: .accepted
        ))
        let genericEvent = MeetingCalendarEvent(
            id: "evt-1",
            calendarID: "cal-1",
            title: "Meeting",
            start: session.startedAt,
            end: session.startedAt.addingTimeInterval(1800),
            attendees: [flashAttendee]
        )
        session.linkCalendarEvent(genericEvent, source: .automatic)

        let context = MeetingTitleGeneration.promptContext(
            for: session,
            folders: MeetingFolderRegistry.defaultClientFolders
        )
        XCTAssertTrue(context.attendees.contains("Jeb Balise"))
        XCTAssertTrue(context.attendees.contains("Spencer Karns"))
        XCTAssertEqual(context.domains, ["flashcarwash.biz"])
        XCTAssertEqual(context.folderNames, ["Balise"])

        let prompt = MeetingTitleGeneration.formatPrompt(context: context, excerptCharacterBudget: 2000)
        XCTAssertTrue(prompt.contains("Client / Folder: Balise"))
        XCTAssertTrue(prompt.contains("Attendees / Speakers:"))
        XCTAssertTrue(prompt.contains("Company Domains: flashcarwash.biz"))

        // Lowercase reply is upgraded to Granola Title Case; acronyms and em-dash titles up to 10 words / 80 chars pass.
        XCTAssertEqual(
            MeetingTitleGeneration.cleaned("portal migration tasks", replacing: "Meeting"),
            "Portal Migration Tasks"
        )
        XCTAssertEqual(
            MeetingTitleGeneration.cleaned("flash car wash — portal migration & sow 3 support", replacing: "Meeting", normalizeTitleCase: true),
            "Flash Car Wash — Portal Migration & SOW 3 Support"
        )
        XCTAssertEqual(
            MeetingTitleGeneration.cleaned("FreeAxez QC Revit API Review", replacing: "Meeting", normalizeTitleCase: true),
            "FreeAxez QC Revit API Review"
        )

        let outcome = await MeetingTitleGeneration.title(
            for: session,
            folders: MeetingFolderRegistry.defaultClientFolders,
            generateContext: { received in
                XCTAssertEqual(received.folderNames, ["Balise"])
                return "flash car wash — portal migration & sow 3 support"
            }
        )
        XCTAssertEqual(outcome, .titled("Flash Car Wash — Portal Migration & SOW 3 Support"))
    }

    func testGranolaSummaryTemplatesAndStructuredPromptPreservingRawNotes() throws {
        XCTAssertEqual(MeetingSummaryTemplate.builtIn.count, 7)
        XCTAssertEqual(MeetingSummaryTemplate.resolve("one_on_one").title, "1-on-1")
        XCTAssertEqual(MeetingSummaryTemplate.resolve("73d51b00-c2e0-4e2d-b787-369709ad7586").id, "one_on_one")
        XCTAssertEqual(MeetingSummaryTemplate.resolve("unknown").id, "default")

        var session = self.makeCompletedSession(title: "FreeAxez Architecture Review")
        session.notes = "- Check Revit add-in C# pipeline\n- Confirm $3k RAG scope"
        session.assignFolders([MeetingFolderRegistry.defaultClientFolders[0]])
        let peopleContext = MeetingSummaryInput.peopleContext(for: session)
        XCTAssertTrue(peopleContext.contains("Client / Folder: FreeAxez"))

        let prompt = MeetingSummaryRemoteService.prompt(
            for: .detailed,
            template: .clientDiscovery,
            peopleContext: peopleContext
        )
        XCTAssertTrue(prompt.contains("### <Topic Heading>"))
        XCTAssertTrue(prompt.contains("### Next Steps"))
        XCTAssertTrue(prompt.contains("- **Action** (Owner)"))
        XCTAssertTrue(prompt.contains("### Pain Points & Needs"))
        XCTAssertTrue(prompt.contains("Attendees"))
        // User's raw private notes on the session remain completely untouched.
        XCTAssertEqual(session.notes, "- Check Revit add-in C# pipeline\n- Confirm $3k RAG scope")
    }

    // MARK: - 5b. Native Client Folders & Domain Auto-Assignment

    func testFolderPersistenceAndDomainAutoAssignmentRules() throws {
        let meetingsRoot = self.tempRoot.appendingPathComponent("Meetings", isDirectory: true)
        let initialized = try MeetingFolderStore.ensureInitialized(in: meetingsRoot)
        XCTAssertEqual(initialized.folders.map(\.name), ["FreeAxez", "Balise", "Mastercool", "Ping"])

        let created = try MeetingFolderStore.createFolder(
            name: "OHW",
            domainRules: ["ohwclinic.com"],
            titleKeywords: ["ohw"],
            in: meetingsRoot
        )
        let reloaded = MeetingFolderStore.load(from: meetingsRoot)
        XCTAssertTrue(reloaded.folders.contains(where: { $0.id == created.id && $0.name == "OHW" }))

        // Domain auto-match checks
        XCTAssertEqual(
            MeetingFolderMatcher.matchFolders(title: "Weekly Call", attendeeDomains: ["freeaxez.com"], in: reloaded.folders).map(\.name),
            ["FreeAxez"]
        )
        XCTAssertEqual(
            MeetingFolderMatcher.matchFolders(title: "Check-in", attendeeEmails: ["jeb@baliseauto.com"], in: reloaded.folders).map(\.name),
            ["Balise"]
        )
        XCTAssertEqual(
            MeetingFolderMatcher.matchFolders(title: "Ops Call", attendeeEmails: ["ops@flashcarwash.biz"], in: reloaded.folders).map(\.name),
            ["Balise"]
        )
        XCTAssertEqual(
            MeetingFolderMatcher.matchFolders(title: "Sync", attendeeDomains: ["mastercool.com"], in: reloaded.folders).map(\.name),
            ["Mastercool"]
        )
        XCTAssertEqual(
            MeetingFolderMatcher.matchFolders(title: "Sync", attendeeDomains: ["getping.today"], in: reloaded.folders).map(\.name),
            ["Ping"]
        )

        // Consumer domains & substring false positives do NOT match
        XCTAssertTrue(
            MeetingFolderMatcher.matchFolders(title: "Shipping logistics", attendeeEmails: ["alex@gmail.com"], in: reloaded.folders).isEmpty
        )

        // Manual folder assignment is never overwritten by auto-assignment
        var session = self.makeCompletedSession(title: "FreeAxez Review")
        session.assignFolders([created])
        XCTAssertFalse(session.autoAssignFoldersIfEmpty(from: reloaded.folders))
        XCTAssertEqual(session.folderNames, ["OHW"])
    }

    func testCLIAndMCPExposeFoldersAndFolderFiltering() throws {
        let meetingsRoot = self.tempRoot.appendingPathComponent("Meetings", isDirectory: true)
        let registry = try MeetingFolderStore.ensureInitialized(in: meetingsRoot)
        let freeAxez = try XCTUnwrap(registry.folder(matching: "FreeAxez"))
        let balise = try XCTUnwrap(registry.folder(matching: "Balise"))

        var s1 = self.makeCompletedSession(title: "FreeAxez Revit Scope", transcriptText: "We need JSON and SVG export from Revit.")
        s1.assignFolders([freeAxez])
        var s2 = self.makeCompletedSession(title: "Flash Car Wash Portal", transcriptText: "Portal migration and SOW 3 support items.")
        s2.assignFolders([balise])
        let s3 = self.makeCompletedSession(title: "Internal Brainstorm", transcriptText: "General agency roadmap ideas.")

        try self.writeSession(s1, in: meetingsRoot)
        try self.writeSession(s2, in: meetingsRoot)
        try self.writeSession(s3, in: meetingsRoot)

        // CLI: meet folders + --folder filter
        let foldersCLI = FluidServeCommand.run(arguments: ["meet", "folders"], root: meetingsRoot, accessEnabled: true)
        XCTAssertEqual(foldersCLI.exitCode, 0)
        XCTAssertTrue(foldersCLI.output.contains("FreeAxez"))
        XCTAssertTrue(foldersCLI.output.contains("freeaxez.com"))

        let filteredCLI = FluidServeCommand.run(arguments: ["meet", "list", "--folder", "FreeAxez"], root: meetingsRoot, accessEnabled: true)
        XCTAssertEqual(filteredCLI.exitCode, 0)
        XCTAssertTrue(filteredCLI.output.contains("FreeAxez Revit Scope"))
        XCTAssertFalse(filteredCLI.output.contains("Flash Car Wash Portal"))

        let unfiledCLI = FluidServeCommand.run(arguments: ["meet", "list", "--folder", "unfiled"], root: meetingsRoot, accessEnabled: true)
        XCTAssertTrue(unfiledCLI.output.contains("Internal Brainstorm"))
        XCTAssertFalse(unfiledCLI.output.contains("FreeAxez Revit Scope"))

        // MCP: list_folders + folder filter on list_meetings & search_transcripts
        let mcp = FluidServeMCPServer(root: meetingsRoot)
        let toolsReply = try XCTUnwrap(mcp.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#))
        XCTAssertTrue(toolsReply.contains("list_folders"))

        let listFoldersReply = try XCTUnwrap(mcp.handleLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_folders","arguments":{}}}"#))
        XCTAssertTrue(listFoldersReply.contains("FreeAxez"))
        XCTAssertTrue(listFoldersReply.contains("Balise"))

        let listBaliseReply = try XCTUnwrap(mcp.handleLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_meetings","arguments":{"folder":"Balise"}}}"#))
        XCTAssertTrue(listBaliseReply.contains("Flash Car Wash Portal"))
        XCTAssertFalse(listBaliseReply.contains("FreeAxez Revit Scope"))

        let searchFreeAxez = try XCTUnwrap(mcp.handleLine(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"Revit","folder":"FreeAxez"}}}"#))
        XCTAssertTrue(searchFreeAxez.contains("JSON and SVG"))
        let searchWrongFolder = try XCTUnwrap(mcp.handleLine(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"Revit","folder":"Balise"}}}"#))
        XCTAssertTrue(searchWrongFolder.contains("No transcript or note passages matched"))
    }

    // MARK: - 5c. Canonical Drive Sync Round-Trip, Deduplication & Offline Queue

    func testCanonicalDriveSyncBidirectionalRoundTripAndDeduplication() async throws {
        let spencerRoot = self.tempRoot.appendingPathComponent("SpencerMeetings", isDirectory: true)
        let armanRoot = self.tempRoot.appendingPathComponent("ArmanMeetings", isDirectory: true)
        let sharedDriveMirror = self.tempRoot.appendingPathComponent("SharedDriveMirror", isDirectory: true)

        let registry = try MeetingFolderStore.ensureInitialized(in: spencerRoot)
        let freeAxez = try XCTUnwrap(registry.folder(matching: "FreeAxez"))

        let now = Date(timeIntervalSince1970: 1_765_900_000)
        var session = self.makeCompletedSession(
            title: "FreeAxez — QC Revit Pipeline",
            startedAt: now.addingTimeInterval(-3600),
            transcriptText: "We should extract Revit data into JSON and SVG."
        )
        session.assignFolders([freeAxez])
        session.notes = "Backup all .rvt files before opening."
        try self.writeSession(session, in: spencerRoot)
        try self.writeSummary("### File Format Strategy\n\n- Export to JSON + SVG\n\n### Next Steps\n\n- **Validate parser** (Spencer)", for: session, in: spencerRoot)

        let transport = LocalDirectoryDriveTransport(rootDirectory: sharedDriveMirror)
        let config = MeetingDriveSyncConfiguration(
            enabled: true,
            mirrorDirectoryPath: sharedDriveMirror.path,
            localCacheDays: 60
        )

        // 1. Spencer pushes to shared Drive mirror
        let pushReport = try await MeetingDriveSyncEngine.sync(
            meetingsRoot: spencerRoot,
            configuration: config,
            transport: transport,
            now: now
        )
        XCTAssertEqual(pushReport.status, "ok")
        XCTAssertEqual(pushReport.pushedCount, 1)
        XCTAssertEqual(pushReport.evictedCount, 0)

        // Verify canonical path layout: <Folder>/<YYYY-MM-DD> - <SanitizedTitle>__<shortId>/{meeting.json, notes.md, transcript.md} + manifest.json
        let manifestData = try Data(contentsOf: sharedDriveMirror.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(CanonicalDriveManifest.self, from: manifestData)
        XCTAssertEqual(manifest.meetings.count, 1)
        let entry = try XCTUnwrap(manifest.meetings.first)
        XCTAssertTrue(entry.relativePath.hasPrefix("FreeAxez/"))
        XCTAssertTrue(entry.relativePath.contains("__\(MeetingDriveSyncSerializer.shortID(from: session.id.uuidString))"))

        let bundleDir = sharedDriveMirror.appendingPathComponent(entry.relativePath, isDirectory: true)
        let mjBytes = try Data(contentsOf: bundleDir.appendingPathComponent("meeting.json"))
        let notesBytes = try Data(contentsOf: bundleDir.appendingPathComponent("notes.md"))
        let trBytes = try Data(contentsOf: bundleDir.appendingPathComponent("transcript.md"))
        XCTAssertEqual(MeetingDriveSyncSerializer.sha256Hex(mjBytes), entry.contentSha256)
        XCTAssertEqual(MeetingDriveSyncSerializer.sha256Hex(notesBytes), entry.files["notes.md"]?.sha256)
        XCTAssertEqual(MeetingDriveSyncSerializer.sha256Hex(trBytes), entry.files["transcript.md"]?.sha256)

        // 2. Second sync from Spencer is a no-op (zero duplicates)
        let repeatReport = try await MeetingDriveSyncEngine.sync(
            meetingsRoot: spencerRoot,
            configuration: config,
            transport: transport,
            now: now
        )
        XCTAssertEqual(repeatReport.pushedCount, 0)
        XCTAssertEqual(repeatReport.unchangedCount, 1)

        // 3. Arman pulls the same shared Drive mirror cleanly
        let pullReport = try await MeetingDriveSyncEngine.sync(
            meetingsRoot: armanRoot,
            configuration: config,
            transport: transport,
            now: now
        )
        XCTAssertEqual(pullReport.pulledCount, 1)
        XCTAssertEqual(pullReport.pushedCount, 0)

        let armanEntries = FluidServeMeetings.entries(root: armanRoot)
        XCTAssertEqual(armanEntries.count, 1)
        XCTAssertEqual(armanEntries[0].meeting.title, "FreeAxez — QC Revit Pipeline")
        XCTAssertEqual(armanEntries[0].meeting.folderNames, ["FreeAxez"])
        XCTAssertEqual(armanEntries[0].meeting.notes, "Backup all .rvt files before opening.")
        XCTAssertTrue(FluidServeMeetings.transcript(for: armanEntries[0].meeting).contains("JSON and SVG"))
    }

    func testOfflineSyncQueuesMeetingsCleanlyWithoutDataLoss() async throws {
        let meetingsRoot = self.tempRoot.appendingPathComponent("OfflineMeetings", isDirectory: true)
        let session = self.makeCompletedSession(title: "Offline Client Sync")
        try self.writeSession(session, in: meetingsRoot)

        struct OfflineTransport: MeetingDriveTransport {
            var transportName: String { "offline-mock" }
            func isAvailable() async -> Bool { false }
            func readFile(relativePath _: String) async throws -> Data? { nil }
            func writeFile(_: Data, relativePath _: String, mimeType _: String) async throws -> String { "" }
            func listEntries(relativeDirectory _: String) async throws -> [DriveRemoteEntry] { [] }
        }

        let report = try await MeetingDriveSyncEngine.sync(
            meetingsRoot: meetingsRoot,
            configuration: .default,
            transport: OfflineTransport()
        )
        XCTAssertEqual(report.status, "queued_offline")
        XCTAssertEqual(report.queuedOfflineCount, 1)

        let queue = MeetingDriveOfflineQueue.load(from: meetingsRoot)
        XCTAssertEqual(queue.items.map(\.sessionID), [session.id.uuidString])
    }

    // MARK: - 5c. 60-Day Local Disk Cache Eviction Safety & On-Demand Hydration

    func testSixtyDayEvictionNeverEvictsUnsyncedOrModifiedAndHydratesOnDemand() async throws {
        let meetingsRoot = self.tempRoot.appendingPathComponent("RetentionMeetings", isDirectory: true)
        let sharedDriveMirror = self.tempRoot.appendingPathComponent("RetentionDrive", isDirectory: true)
        let now = Date(timeIntervalSince1970: 1_765_900_000)

        let oldDate = now.addingTimeInterval(-75 * 86_400) // 75 days ago (> 60d)
        let recentDate = now.addingTimeInterval(-10 * 86_400) // 10 days ago (< 60d)

        let oldSynced = self.makeCompletedSession(
            title: "Old Verified Synced Meeting",
            startedAt: oldDate,
            transcriptText: String(repeating: "Detailed historical engineering discussion about Revit export. ", count: 40)
        )
        let oldUnsynced = self.makeCompletedSession(
            title: "Old Unsynced Local Meeting",
            startedAt: oldDate,
            transcriptText: "Must never be evicted because it was never synced."
        )
        let recentSynced = self.makeCompletedSession(
            title: "Recent Synced Meeting",
            startedAt: recentDate,
            transcriptText: "Within 60 day window so stays local."
        )

        try self.writeSession(oldSynced, in: meetingsRoot)
        try self.writeSession(recentSynced, in: meetingsRoot)

        let transport = LocalDirectoryDriveTransport(rootDirectory: sharedDriveMirror)
        let config = MeetingDriveSyncConfiguration(
            enabled: true,
            mirrorDirectoryPath: sharedDriveMirror.path,
            localCacheDays: 60
        )

        // First sync without eviction so oldSynced & recentSynced get verified cloud hashes in manifest.json
        let syncReport = try await MeetingDriveSyncEngine.sync(
            meetingsRoot: meetingsRoot,
            configuration: config,
            transport: transport,
            runEviction: false,
            now: now
        )
        XCTAssertEqual(syncReport.pushedCount, 2)

        // Now add oldUnsynced AFTER sync (so it has NO cloudSync metadata and is NOT in manifest.json)
        try self.writeSession(oldUnsynced, in: meetingsRoot)

        // Run eviction policy
        let eviction = try MeetingLocalCachePolicy.runEviction(
            meetingsRoot: meetingsRoot,
            cacheDays: 60,
            verifiedManifest: nil,
            now: now
        )
        XCTAssertEqual(eviction.evicted, [oldSynced.id.uuidString], "Only verified cloud-synced meeting > 60 days may be evicted")
        XCTAssertEqual(eviction.skipped[oldUnsynced.id.uuidString], .notCloudSynced, "Unsynced meeting must NEVER be evicted")
        XCTAssertEqual(eviction.skipped[recentSynced.id.uuidString], .withinRetentionWindow, "Recent meeting must stay local")

        // Verify evicted stub is compact, still visible in FluidServeMeetings, and has 0 local transcript segments
        let entriesAfterEvict = FluidServeMeetings.entries(root: meetingsRoot)
        let stubEntry = try XCTUnwrap(entriesAfterEvict.first(where: { $0.meeting.id == oldSynced.id }))
        XCTAssertTrue(stubEntry.meeting.isCloudArchived)
        XCTAssertTrue(stubEntry.meeting.transcriptSegments.isEmpty)

        // Verify unsynced meeting still has its full transcript untouched
        let unsyncedEntry = try XCTUnwrap(entriesAfterEvict.first(where: { $0.meeting.id == oldUnsynced.id }))
        XCTAssertFalse(unsyncedEntry.meeting.isCloudArchived)
        XCTAssertTrue(FluidServeMeetings.transcript(for: unsyncedEntry.meeting).contains("Must never be evicted"))

        // Verify MCP get_transcript seamlessly hydrates the evicted stub on demand from Drive mirror!
        let mcp = FluidServeMCPServer(
            root: meetingsRoot,
            driveConfiguration: config,
            driveTransport: transport
        )
        let transcriptReply = try XCTUnwrap(mcp.handleLine(
            #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"get_transcript","arguments":{"meeting_id":"\#(oldSynced.id.uuidString)"}}}"#
        ))
        XCTAssertTrue(transcriptReply.contains("Detailed historical engineering discussion about Revit export."))
    }

    func testEvictionProtectsLocallyModifiedSyncedMeetingAndCLISyncWorks() async throws {
        let meetingsRoot = self.tempRoot.appendingPathComponent("EditedMeetings", isDirectory: true)
        let mirrorDir = self.tempRoot.appendingPathComponent("EditedMirror", isDirectory: true)
        let now = Date(timeIntervalSince1970: 1_765_900_000)
        let oldDate = now.addingTimeInterval(-80 * 86_400)

        let session = self.makeCompletedSession(
            title: "Mastercool Pipeline Architecture",
            startedAt: oldDate,
            transcriptText: "Original synced transcript."
        )
        try self.writeSession(session, in: meetingsRoot)

        // Sync via FluidServeSync CLI
        let options = try FluidServeSync.parse(
            arguments: ["--root", meetingsRoot.path, "--mirror-dir", mirrorDir.path, "--no-evict", "--json"]
        )
        let output = try await FluidServeSync.execute(options: options, now: now)
        let report = try JSONDecoder().decode(MeetingDriveSyncReport.self, from: Data(output.utf8))
        XCTAssertEqual(report.status, "ok")
        XCTAssertEqual(report.pushedCount, 1)

        // User edits private notes locally AFTER sync without pushing yet.
        let sessionURL = meetingsRoot.appendingPathComponent(session.id.uuidString).appendingPathComponent("session.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sessionURL)) as? [String: Any])
        json["notes"] = "Important new unpushed follow-up note!"
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: sessionURL, options: .atomic)

        let eviction = try MeetingLocalCachePolicy.runEviction(
            meetingsRoot: meetingsRoot,
            cacheDays: 60,
            verifiedManifest: nil,
            now: now
        )
        XCTAssertTrue(eviction.evicted.isEmpty)
        XCTAssertEqual(eviction.skipped[session.id.uuidString], .localChangesUnsynced)

        // Status subcommand returns JSON summary
        let statusOptions = try FluidServeSync.parse(
            arguments: ["status", "--root", meetingsRoot.path, "--mirror-dir", mirrorDir.path, "--json"]
        )
        let statusOut = try await FluidServeSync.execute(options: statusOptions, now: now)
        XCTAssertTrue(statusOut.contains("\"cachedManifestMeetings\" : 1"))
    }

    // MARK: - Fixtures

    private func makeCompletedSession(
        title: String,
        defaultTitleBase: String? = nil,
        startedAt: Date = Date(timeIntervalSince1970: 1_765_000_000),
        transcriptText: String = "Let us review the project deliverables and next steps."
    ) -> MeetingSession {
        let config = MeetingCaptureConfiguration(
            mode: .systemAudio,
            title: title,
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Built-in Mic"),
            timestampDefaultTitle: defaultTitleBase != nil
        )
        var session = MeetingSession(
            configuration: config,
            startedAt: startedAt,
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1)
        )
        session.endedAt = startedAt.addingTimeInterval(1800)
        session.state = .completed
        let appTrackID = UUID()
        let micTrackID = UUID()
        session.audioTracks = [
            MeetingAudioTrack(
                id: appTrackID,
                kind: .applicationAudio,
                sourceIdentifier: "system-audio",
                sourceDisplayName: "System audio",
                format: nil,
                timebase: session.timebase,
                health: MeetingTrackHealth(status: .stopped, level: 0, droppedSampleCount: 0),
                chunks: []
            ),
            MeetingAudioTrack(
                id: micTrackID,
                kind: .microphone,
                sourceIdentifier: "mic-1",
                sourceDisplayName: "Built-in Mic",
                format: nil,
                timebase: session.timebase,
                health: MeetingTrackHealth(status: .stopped, level: 0, droppedSampleCount: 0),
                chunks: []
            ),
        ]
        let speakerID = UUID()
        session.speakers = [
            MeetingSessionSpeaker(
                id: speakerID,
                displayName: "Spencer Karns",
                diarizationClusterID: nil,
                trackKind: .microphone,
                isLocalUser: true,
                identityCandidates: []
            ),
        ]
        session.transcriptSegments = [
            MeetingTranscriptSegment(
                id: UUID(),
                start: MeetingMediaTime(value: 1000, timescale: 1000),
                end: MeetingMediaTime(value: 6000, timescale: 1000),
                sourceTrackID: micTrackID,
                speakerID: speakerID,
                text: transcriptText,
                revision: 0,
                status: .final,
                overlap: .none,
                completeness: .complete
            ),
        ]
        session.transcriptTimeDomain = .meetingRelative
        return session
    }

    private func writeSession(_ session: MeetingSession, in root: URL) throws {
        let dir = root.appendingPathComponent(session.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(session).write(to: dir.appendingPathComponent("session.json"), options: .atomic)
    }

    private func writeSummary(_ text: String, for session: MeetingSession, in root: URL) throws {
        let dir = root.appendingPathComponent(session.id.uuidString, isDirectory: true)
        let saved = MeetingSummaryController.SavedSummary(
            transcriptHash: MeetingSummaryInput.contentFingerprint(for: session),
            modelID: "claude-sonnet",
            text: text,
            providerID: "anthropic",
            providerName: "Anthropic",
            generatedAt: Date(),
            transcriptHashVersion: MeetingSummaryController.SavedSummary.currentTranscriptHashVersion
        )
        try JSONEncoder().encode(saved).write(to: dir.appendingPathComponent("manual-summary-detailed.json"), options: .atomic)
    }
}
