import Foundation
import Security

/// Metadata for a remote file or directory in Google Drive (or a local mirror).
nonisolated struct DriveRemoteEntry: Equatable, Sendable {
    var id: String
    var name: String
    var mimeType: String
    var modifiedTime: String? = nil

    var isFolder: Bool {
        self.mimeType == "application/vnd.google-apps.folder"
    }
}

nonisolated enum MeetingDriveTransportError: LocalizedError, Equatable {
    case offline(String)
    case unauthorized(String)
    case apiError(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case let .offline(msg): "Drive sync offline: \(msg)"
        case let .unauthorized(msg): "Drive sync authorization required: \(msg)"
        case let .apiError(msg): "Drive API error: \(msg)"
        case let .invalidResponse(msg): "Unexpected Drive API response: \(msg)"
        }
    }
}

/// Abstract Drive storage transport so the sync engine works identically against:
/// 1. Executor's local HTTP API (`http://localhost:4400`, zero extra OAuth prompts),
/// 2. Direct Google Drive v3 REST API with a Keychain OAuth token, or
/// 3. A local filesystem mirror (Google Drive for Desktop or test fixtures).
protocol MeetingDriveTransport: Sendable {
    var transportName: String { get }
    func isAvailable() async -> Bool
    func readFile(relativePath: String) async throws -> Data?
    /// Writes/updates a file at `relativePath` (creating parent folders as needed) and returns its remote file ID.
    func writeFile(_ data: Data, relativePath: String, mimeType: String) async throws -> String
    func listEntries(relativeDirectory: String) async throws -> [DriveRemoteEntry]
}

// MARK: - Keychain Token Helper (never prints or logs tokens)

nonisolated enum GoogleDriveKeychainStore {
    static let service = "com.FluidApp.GoogleDriveSync"
    static let accessTokenAccount = "google_drive_access_token"
    static let executorTokenAccount = "executor_bearer_token"

    static func readToken(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty
        else { return nil }
        return token
    }

    static func saveToken(_ token: String, account: String) throws {
        let data = Data(token.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw MeetingDriveTransportError.apiError("Keychain save failed (status \(status)).")
        }
    }
}

// MARK: - Local Directory Mirror Transport (also supports Google Drive for Desktop & unit tests)

nonisolated final class LocalDirectoryDriveTransport: MeetingDriveTransport, @unchecked Sendable {
    let rootDirectory: URL
    private let fileManager: FileManager

    var transportName: String { "local-mirror" }

    init(rootDirectory: URL, fileManager: FileManager = .default) {
        self.rootDirectory = rootDirectory
        self.fileManager = fileManager
    }

    func isAvailable() async -> Bool {
        true
    }

    private func resolvedURL(for relativePath: String) -> URL {
        let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.isEmpty { return self.rootDirectory }
        return clean.split(separator: "/").reduce(self.rootDirectory) { partial, component in
            partial.appendingPathComponent(String(component))
        }
    }

    func readFile(relativePath: String) async throws -> Data? {
        let url = self.resolvedURL(for: relativePath)
        guard self.fileManager.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    func writeFile(_ data: Data, relativePath: String, mimeType _: String) async throws -> String {
        let url = self.resolvedURL(for: relativePath)
        let parent = url.deletingLastPathComponent()
        if !self.fileManager.fileExists(atPath: parent.path) {
            try self.fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        try data.write(to: url, options: .atomic)
        return "local:\(relativePath)"
    }

    func listEntries(relativeDirectory: String) async throws -> [DriveRemoteEntry] {
        let url = self.resolvedURL(for: relativeDirectory)
        guard self.fileManager.fileExists(atPath: url.path) else { return [] }
        let items = try self.fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )
        let iso = ISO8601DateFormatter()
        return items.compactMap { item in
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            let isDir = values?.isDirectory == true
            return DriveRemoteEntry(
                id: "local:\(item.lastPathComponent)",
                name: item.lastPathComponent,
                mimeType: isDir ? "application/vnd.google-apps.folder" : "application/octet-stream",
                modifiedTime: values?.contentModificationDate.map { iso.string(from: $0) }
            )
        }
    }
}

// MARK: - Executor Local HTTP/MCP Transport (http://localhost:4400)

/// Connects to Executor's local MCP HTTP endpoint to call `tools.google.api.drive.files.*`
/// using the user's already-connected Google account with zero extra OAuth prompts.
actor ExecutorDriveTransport: MeetingDriveTransport {
    nonisolated let transportName = "executor-drive"

    private let baseURL: URL
    private let parentFolderID: String
    private let subfolderName: String
    private var accountID: String?
    private let bearerTokenProvider: @Sendable () -> String?
    private let session: URLSession
    private var folderIDCache: [String: String] = [:]
    private var fileIDCache: [String: String] = [:]
    private var mcpSessionID: String?

    init(
        baseURL: URL = URL(string: MeetingDriveSyncConfiguration.defaultExecutorBaseURL)!,
        parentFolderID: String = MeetingDriveSyncConfiguration.defaultAiscendFolderID,
        subfolderName: String = MeetingDriveSyncConfiguration.defaultSubfolderName,
        accountID: String? = nil,
        bearerTokenProvider: @escaping @Sendable () -> String? = {
            ProcessInfo.processInfo.environment["EXECUTOR_API_TOKEN"]
                ?? GoogleDriveKeychainStore.readToken(account: GoogleDriveKeychainStore.executorTokenAccount)
        },
        session: URLSession? = nil
    ) {
        self.baseURL = baseURL
        self.parentFolderID = parentFolderID
        self.subfolderName = subfolderName
        self.accountID = accountID
        self.bearerTokenProvider = bearerTokenProvider
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 120
            self.session = URLSession(configuration: config)
        }
    }

    func isAvailable() async -> Bool {
        let healthURL = self.baseURL.appendingPathComponent("health")
        var req = URLRequest(url: healthURL)
        req.timeoutInterval = 3
        guard let (data, response) = try? await self.session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8),
              text.contains("ok")
        else { return false }
        // Confirm MCP calls are authorized before claiming live transport availability.
        do {
            _ = try await self.resolveAccountID()
            return true
        } catch {
            return false
        }
    }

    func readFile(relativePath: String) async throws -> Data? {
        let (dirPath, fileName) = Self.splitPath(relativePath)
        guard let folderID = try await self.findFolderID(relativePath: dirPath, createIfMissing: false) else {
            return nil
        }
        guard let fileID = try await self.findChildID(name: fileName, parentID: folderID, isFolder: false) else {
            return nil
        }
        let account = try await self.resolveAccountID()
        let result = try await self.callExecutorTool(
            path: "tools.google.api.drive.files.driveFilesDownload",
            input: [
                "accountId": account,
                "input": [
                    "path": ["fileId": fileID],
                ],
            ]
        )
        if let text = result as? String {
            return Data(text.utf8)
        }
        if let dict = result as? [String: Any] {
            if let content = dict["content"] as? String {
                return Data(content.utf8)
            }
            if let data = try? JSONSerialization.data(withJSONObject: dict) {
                return data
            }
        }
        return nil
    }

    func writeFile(_ data: Data, relativePath: String, mimeType: String) async throws -> String {
        let (dirPath, fileName) = Self.splitPath(relativePath)
        guard let folderID = try await self.findFolderID(relativePath: dirPath, createIfMissing: true) else {
            throw MeetingDriveTransportError.apiError("Could not create Drive directory for \(relativePath)")
        }
        let account = try await self.resolveAccountID()
        let bodyString = String(data: data, encoding: .utf8) ?? data.base64EncodedString()

        if let existingID = try await self.findChildID(name: fileName, parentID: folderID, isFolder: false) {
            _ = try await self.callExecutorTool(
                path: "tools.google.api.drive.files.driveFilesUpdateMedia",
                input: [
                    "accountId": account,
                    "input": [
                        "path": ["fileId": existingID],
                        "query": ["supportsAllDrives": true],
                        "contentType": mimeType,
                        "body": bodyString,
                    ],
                ]
            )
            return existingID
        }

        // Create metadata entry inside parent folder first, then upload media content.
        let created = try await self.callExecutorTool(
            path: "tools.google.api.drive.files.driveFilesCreate",
            input: [
                "accountId": account,
                "input": [
                    "query": ["supportsAllDrives": true, "fields": "id,name"],
                    "contentType": "application/json",
                    "body": [
                        "name": fileName,
                        "mimeType": mimeType,
                        "parents": [folderID],
                    ],
                ],
            ]
        )
        guard let createdDict = created as? [String: Any],
              let fileID = createdDict["id"] as? String
        else {
            throw MeetingDriveTransportError.invalidResponse("Missing file ID from driveFilesCreate")
        }
        _ = try await self.callExecutorTool(
            path: "tools.google.api.drive.files.driveFilesUpdateMedia",
            input: [
                "accountId": account,
                "input": [
                    "path": ["fileId": fileID],
                    "query": ["supportsAllDrives": true],
                    "contentType": mimeType,
                    "body": bodyString,
                ],
            ]
        )
        self.fileIDCache["\(folderID)/\(fileName)"] = fileID
        return fileID
    }

    func listEntries(relativeDirectory: String) async throws -> [DriveRemoteEntry] {
        guard let folderID = try await self.findFolderID(relativePath: relativeDirectory, createIfMissing: false) else {
            return []
        }
        return try await self.listChildren(parentID: folderID)
    }

    // MARK: - Folder Resolution

    private func resolveSyncRootFolderID(createIfMissing: Bool) async throws -> String? {
        let key = ""
        if let cached = self.folderIDCache[key] { return cached }
        guard !self.subfolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            self.folderIDCache[key] = self.parentFolderID
            return self.parentFolderID
        }
        if let existing = try await self.findChildID(name: self.subfolderName, parentID: self.parentFolderID, isFolder: true) {
            self.folderIDCache[key] = existing
            return existing
        }
        guard createIfMissing else { return nil }
        let created = try await self.createFolder(name: self.subfolderName, parentID: self.parentFolderID)
        self.folderIDCache[key] = created
        return created
    }

    private func findFolderID(relativePath: String, createIfMissing: Bool) async throws -> String? {
        guard var currentID = try await self.resolveSyncRootFolderID(createIfMissing: createIfMissing) else {
            return nil
        }
        let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.isEmpty { return currentID }
        if let cached = self.folderIDCache[clean] { return cached }

        var walked = ""
        for component in clean.split(separator: "/").map(String.init) {
            walked = walked.isEmpty ? component : "\(walked)/\(component)"
            if let cached = self.folderIDCache[walked] {
                currentID = cached
                continue
            }
            if let childID = try await self.findChildID(name: component, parentID: currentID, isFolder: true) {
                self.folderIDCache[walked] = childID
                currentID = childID
            } else if createIfMissing {
                let created = try await self.createFolder(name: component, parentID: currentID)
                self.folderIDCache[walked] = created
                currentID = created
            } else {
                return nil
            }
        }
        return currentID
    }

    private func findChildID(name: String, parentID: String, isFolder: Bool) async throws -> String? {
        let cacheKey = "\(parentID)/\(name)"
        if !isFolder, let cached = self.fileIDCache[cacheKey] {
            return cached
        }
        let escaped = name.replacingOccurrences(of: "'", with: "\\'")
        let mimeClause = isFolder
            ? "mimeType = 'application/vnd.google-apps.folder'"
            : "mimeType != 'application/vnd.google-apps.folder'"
        let query = "'\(parentID)' in parents and name = '\(escaped)' and \(mimeClause) and trashed = false"
        let account = try await self.resolveAccountID()
        let result = try await self.callExecutorTool(
            path: "tools.google.api.drive.files.driveFilesList",
            input: [
                "accountId": account,
                "input": [
                    "query": [
                        "q": query,
                        "pageSize": 5,
                        "supportsAllDrives": true,
                        "includeItemsFromAllDrives": true,
                        "fields": "files(id,name,mimeType,modifiedTime)",
                    ],
                ],
            ]
        )
        guard let dict = result as? [String: Any],
              let files = dict["files"] as? [[String: Any]],
              let first = files.first,
              let id = first["id"] as? String
        else { return nil }
        if !isFolder { self.fileIDCache[cacheKey] = id }
        return id
    }

    private func listChildren(parentID: String) async throws -> [DriveRemoteEntry] {
        let account = try await self.resolveAccountID()
        let result = try await self.callExecutorTool(
            path: "tools.google.api.drive.files.driveFilesList",
            input: [
                "accountId": account,
                "input": [
                    "query": [
                        "q": "'\(parentID)' in parents and trashed = false",
                        "pageSize": 1000,
                        "supportsAllDrives": true,
                        "includeItemsFromAllDrives": true,
                        "fields": "files(id,name,mimeType,modifiedTime)",
                    ],
                ],
            ]
        )
        guard let dict = result as? [String: Any],
              let files = dict["files"] as? [[String: Any]]
        else { return [] }
        return files.compactMap { file in
            guard let id = file["id"] as? String,
                  let name = file["name"] as? String,
                  let mimeType = file["mimeType"] as? String
            else { return nil }
            return DriveRemoteEntry(id: id, name: name, mimeType: mimeType, modifiedTime: file["modifiedTime"] as? String)
        }
    }

    private func createFolder(name: String, parentID: String) async throws -> String {
        let account = try await self.resolveAccountID()
        let result = try await self.callExecutorTool(
            path: "tools.google.api.drive.files.driveFilesCreate",
            input: [
                "accountId": account,
                "input": [
                    "query": ["supportsAllDrives": true, "fields": "id,name"],
                    "contentType": "application/json",
                    "body": [
                        "name": name,
                        "mimeType": "application/vnd.google-apps.folder",
                        "parents": [parentID],
                    ],
                ],
            ]
        )
        guard let dict = result as? [String: Any],
              let id = dict["id"] as? String
        else {
            throw MeetingDriveTransportError.invalidResponse("Missing folder ID from driveFilesCreate")
        }
        return id
    }

    // MARK: - Executor MCP over HTTP

    private func resolveAccountID() async throws -> String {
        if let accountID = self.accountID, !accountID.isEmpty { return accountID }
        let searchResult = try await self.mcpCall(
            toolName: "search",
            arguments: ["namespace": "google.api.drive", "limit": 1]
        )
        if let dict = searchResult as? [String: Any],
           let namespaces = dict["namespaces"] as? [[String: Any]]
        {
            for ns in namespaces {
                if let accounts = ns["accounts"] as? String,
                   let range = accounts.range(of: #"acc_[A-Za-z0-9\-]+"#, options: .regularExpression)
                {
                    let found = String(accounts[range])
                    self.accountID = found
                    return found
                }
            }
        }
        throw MeetingDriveTransportError.unauthorized("No Google account linked in Executor (\(self.baseURL.absoluteString)).")
    }

    private func callExecutorTool(path: String, input: [String: Any]) async throws -> Any {
        let wrapped = try await self.mcpCall(
            toolName: "call",
            arguments: [
                "calls": [
                    "path": path,
                    "input": input,
                ],
            ]
        )
        if let dict = wrapped as? [String: Any] {
            if let ok = dict["ok"] as? Bool, !ok {
                let errText = (dict["error"] as? String) ?? String(describing: dict["error"] ?? "unknown")
                throw MeetingDriveTransportError.apiError(errText)
            }
            if let value = dict["value"] {
                return value
            }
        }
        return wrapped
    }

    private func mcpCall(toolName: String, arguments: [String: Any]) async throws -> Any {
        if self.mcpSessionID == nil {
            try await self.initializeMCPSession()
        }
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": UUID().uuidString,
            "method": "tools/call",
            "params": [
                "name": toolName,
                "arguments": arguments,
            ],
        ]
        let response = try await self.postMCP(body: body)
        guard let result = response["result"] as? [String: Any],
              let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String
        else {
            if let err = response["error"] as? [String: Any], let msg = err["message"] as? String {
                throw MeetingDriveTransportError.apiError(msg)
            }
            throw MeetingDriveTransportError.invalidResponse("Empty Executor MCP tool response")
        }
        if let data = text.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data)
        {
            return parsed
        }
        return text
    }

    private func initializeMCPSession() async throws {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": "init",
            "method": "initialize",
            "params": [
                "protocolVersion": "2024-11-05",
                "capabilities": [:] as [String: Any],
                "clientInfo": ["name": "FluidVoiceDriveSync", "version": "1.0"],
            ],
        ]
        _ = try await self.postMCP(body: body)
    }

    private func postMCP(body: [String: Any]) async throws -> [String: Any] {
        let url = self.baseURL.appendingPathComponent("mcp")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token = self.bearerTokenProvider(), !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let sessionID = self.mcpSessionID {
            req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await self.session.data(for: req)
        } catch {
            throw MeetingDriveTransportError.offline(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw MeetingDriveTransportError.invalidResponse("Non-HTTP response")
        }
        if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
            self.mcpSessionID = sid
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw MeetingDriveTransportError.unauthorized("Executor returned HTTP \(http.statusCode).")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw MeetingDriveTransportError.apiError("Executor returned HTTP \(http.statusCode).")
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return json
        }
        // Handle SSE `data: {...}` responses if streamed.
        if let text = String(data: data, encoding: .utf8) {
            for line in text.split(separator: "\n") where line.hasPrefix("data:") {
                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if let payloadData = payload.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
                {
                    return json
                }
            }
        }
        throw MeetingDriveTransportError.invalidResponse("Could not parse Executor JSON-RPC response.")
    }

    private static func splitPath(_ path: String) -> (dir: String, file: String) {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = clean.split(separator: "/").map(String.init)
        guard let last = parts.last else { return ("", "") }
        let dir = parts.dropLast().joined(separator: "/")
        return (dir, last)
    }
}

// MARK: - Direct Google Drive v3 REST Transport (Keychain OAuth Token)

actor GoogleDriveRESTTransport: MeetingDriveTransport {
    nonisolated let transportName = "google-drive-rest"

    private let parentFolderID: String
    private let subfolderName: String
    private let tokenProvider: @Sendable () -> String?
    private let session: URLSession
    private var folderIDCache: [String: String] = [:]
    private var fileIDCache: [String: String] = [:]

    init(
        parentFolderID: String = MeetingDriveSyncConfiguration.defaultAiscendFolderID,
        subfolderName: String = MeetingDriveSyncConfiguration.defaultSubfolderName,
        tokenProvider: @escaping @Sendable () -> String? = {
            ProcessInfo.processInfo.environment["FLUID_GOOGLE_DRIVE_TOKEN"]
                ?? GoogleDriveKeychainStore.readToken(account: GoogleDriveKeychainStore.accessTokenAccount)
        },
        session: URLSession? = nil
    ) {
        self.parentFolderID = parentFolderID
        self.subfolderName = subfolderName
        self.tokenProvider = tokenProvider
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 120
            self.session = URLSession(configuration: config)
        }
    }

    func isAvailable() async -> Bool {
        guard let token = self.tokenProvider(), !token.isEmpty else { return false }
        return true
    }

    private func requireToken() throws -> String {
        guard let token = self.tokenProvider(), !token.isEmpty else {
            throw MeetingDriveTransportError.unauthorized("No Google Drive OAuth token configured in Keychain.")
        }
        return token
    }

    func readFile(relativePath: String) async throws -> Data? {
        let (dirPath, fileName) = Self.splitPath(relativePath)
        guard let folderID = try await self.findFolderID(relativePath: dirPath, createIfMissing: false),
              let fileID = try await self.findChildID(name: fileName, parentID: folderID, isFolder: false)
        else { return nil }

        let token = try self.requireToken()
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(fileID)")!
        components.queryItems = [
            URLQueryItem(name: "alt", value: "media"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
        ]
        var req = URLRequest(url: components.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await self.perform(req)
        if response.statusCode == 404 { return nil }
        guard (200..<300).contains(response.statusCode) else {
            throw MeetingDriveTransportError.apiError("Drive download failed (HTTP \(response.statusCode)).")
        }
        return data
    }

    func writeFile(_ data: Data, relativePath: String, mimeType: String) async throws -> String {
        let (dirPath, fileName) = Self.splitPath(relativePath)
        guard let folderID = try await self.findFolderID(relativePath: dirPath, createIfMissing: true) else {
            throw MeetingDriveTransportError.apiError("Could not resolve Drive folder for \(relativePath)")
        }
        let token = try self.requireToken()

        if let existingID = try await self.findChildID(name: fileName, parentID: folderID, isFolder: false) {
            var components = URLComponents(string: "https://www.googleapis.com/upload/drive/v3/files/\(existingID)")!
            components.queryItems = [
                URLQueryItem(name: "uploadType", value: "media"),
                URLQueryItem(name: "supportsAllDrives", value: "true"),
            ]
            var req = URLRequest(url: components.url!)
            req.httpMethod = "PATCH"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
            req.httpBody = data
            let (_, response) = try await self.perform(req)
            guard (200..<300).contains(response.statusCode) else {
                throw MeetingDriveTransportError.apiError("Drive file update failed (HTTP \(response.statusCode)).")
            }
            return existingID
        }

        let boundary = "FluidVoiceDriveBoundary-\(UUID().uuidString)"
        let metadata: [String: Any] = [
            "name": fileName,
            "mimeType": mimeType,
            "parents": [folderID],
        ]
        let metaData = try JSONSerialization.data(withJSONObject: metadata)
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        body.append(metaData)
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var components = URLComponents(string: "https://www.googleapis.com/upload/drive/v3/files")!
        components.queryItems = [
            URLQueryItem(name: "uploadType", value: "multipart"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields", value: "id,name"),
        ]
        var req = URLRequest(url: components.url!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (respData, response) = try await self.perform(req)
        guard (200..<300).contains(response.statusCode),
              let dict = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let id = dict["id"] as? String
        else {
            throw MeetingDriveTransportError.apiError("Drive multipart upload failed (HTTP \(response.statusCode)).")
        }
        self.fileIDCache["\(folderID)/\(fileName)"] = id
        return id
    }

    func listEntries(relativeDirectory: String) async throws -> [DriveRemoteEntry] {
        guard let folderID = try await self.findFolderID(relativePath: relativeDirectory, createIfMissing: false) else {
            return []
        }
        let token = try self.requireToken()
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        components.queryItems = [
            URLQueryItem(name: "q", value: "'\(folderID)' in parents and trashed = false"),
            URLQueryItem(name: "pageSize", value: "1000"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "includeItemsFromAllDrives", value: "true"),
            URLQueryItem(name: "fields", value: "files(id,name,mimeType,modifiedTime)"),
        ]
        var req = URLRequest(url: components.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await self.perform(req)
        guard (200..<300).contains(response.statusCode),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = dict["files"] as? [[String: Any]]
        else { return [] }
        return files.compactMap { file in
            guard let id = file["id"] as? String,
                  let name = file["name"] as? String,
                  let mimeType = file["mimeType"] as? String
            else { return nil }
            return DriveRemoteEntry(id: id, name: name, mimeType: mimeType, modifiedTime: file["modifiedTime"] as? String)
        }
    }

    private func findFolderID(relativePath: String, createIfMissing: Bool) async throws -> String? {
        let rootKey = ""
        let rootID: String
        if let cached = self.folderIDCache[rootKey] {
            rootID = cached
        } else if self.subfolderName.isEmpty {
            rootID = self.parentFolderID
            self.folderIDCache[rootKey] = rootID
        } else if let existing = try await self.findChildID(name: self.subfolderName, parentID: self.parentFolderID, isFolder: true) {
            rootID = existing
            self.folderIDCache[rootKey] = rootID
        } else if createIfMissing {
            rootID = try await self.createFolder(name: self.subfolderName, parentID: self.parentFolderID)
            self.folderIDCache[rootKey] = rootID
        } else {
            return nil
        }

        let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.isEmpty { return rootID }
        if let cached = self.folderIDCache[clean] { return cached }

        var current = rootID
        var walked = ""
        for part in clean.split(separator: "/").map(String.init) {
            walked = walked.isEmpty ? part : "\(walked)/\(part)"
            if let cached = self.folderIDCache[walked] {
                current = cached
                continue
            }
            if let existing = try await self.findChildID(name: part, parentID: current, isFolder: true) {
                self.folderIDCache[walked] = existing
                current = existing
            } else if createIfMissing {
                let created = try await self.createFolder(name: part, parentID: current)
                self.folderIDCache[walked] = created
                current = created
            } else {
                return nil
            }
        }
        return current
    }

    private func findChildID(name: String, parentID: String, isFolder: Bool) async throws -> String? {
        let cacheKey = "\(parentID)/\(name)"
        if !isFolder, let cached = self.fileIDCache[cacheKey] { return cached }
        let token = try self.requireToken()
        let escaped = name.replacingOccurrences(of: "'", with: "\\'")
        let mimeClause = isFolder
            ? "mimeType = 'application/vnd.google-apps.folder'"
            : "mimeType != 'application/vnd.google-apps.folder'"
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        components.queryItems = [
            URLQueryItem(name: "q", value: "'\(parentID)' in parents and name = '\(escaped)' and \(mimeClause) and trashed = false"),
            URLQueryItem(name: "pageSize", value: "5"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "includeItemsFromAllDrives", value: "true"),
            URLQueryItem(name: "fields", value: "files(id,name)"),
        ]
        var req = URLRequest(url: components.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await self.perform(req)
        guard (200..<300).contains(response.statusCode),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = dict["files"] as? [[String: Any]],
              let id = files.first?["id"] as? String
        else { return nil }
        if !isFolder { self.fileIDCache[cacheKey] = id }
        return id
    }

    private func createFolder(name: String, parentID: String) async throws -> String {
        let token = try self.requireToken()
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        components.queryItems = [
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields", value: "id,name"),
        ]
        var req = URLRequest(url: components.url!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "name": name,
            "mimeType": "application/vnd.google-apps.folder",
            "parents": [parentID],
        ])
        let (data, response) = try await self.perform(req)
        guard (200..<300).contains(response.statusCode),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = dict["id"] as? String
        else {
            throw MeetingDriveTransportError.apiError("Drive createFolder failed (HTTP \(response.statusCode)).")
        }
        return id
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await self.session.data(for: request)
        } catch {
            throw MeetingDriveTransportError.offline(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw MeetingDriveTransportError.invalidResponse("Non-HTTP response")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw MeetingDriveTransportError.unauthorized("Google Drive OAuth token rejected (HTTP \(http.statusCode)).")
        }
        return (data, http)
    }

    private static func splitPath(_ path: String) -> (dir: String, file: String) {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = clean.split(separator: "/").map(String.init)
        guard let last = parts.last else { return ("", "") }
        return (parts.dropLast().joined(separator: "/"), last)
    }
}
