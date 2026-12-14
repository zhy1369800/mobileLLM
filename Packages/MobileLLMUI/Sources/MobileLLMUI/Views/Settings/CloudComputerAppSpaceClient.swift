// SPDX-License-Identifier: MIT

import AgentRuntime
import Foundation

public struct CloudComputerAppItem: Codable, Identifiable, Hashable, Sendable {
    public let appID: String
    public let name: String
    public let description: String
    public let icon: String
    public let startCommand: String
    public let installCommand: String?
    public let sourceWorkspaceID: String?
    public let fileCount: Int
    public let sourceBytes: Int
    public let createdAtMS: Int64
    public let updatedAtMS: Int64
    public let running: Bool
    public let port: Int?
    public let previewPath: String?
    public let startedAtMS: Int64?
    public let storageBackend: String?

    public var id: String { appID }
}

public struct CloudComputerAppListResponse: Codable, Sendable {
    public let apps: [CloudComputerAppItem]
    public let storageBackend: String
    public let storageDirectory: String
}

public struct CloudComputerWorkspaceItem: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let state: String
}

public struct CloudComputerSyncResponse: Codable, Sendable {
    public let appID: String
    public let synced: Bool
    public let syncedAtMS: Int64
}

public enum CloudComputerAppSpaceError: Error, LocalizedError, Sendable, Equatable {
    case missingCredentials
    case invalidURL
    case gatewayTimeout
    case http(status: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials:
            return "API key is unavailable; reconnect the execution environment first."
        case .invalidURL:
            return "Invalid App Space request URL."
        case .gatewayTimeout:
            return "The cloud gateway timed out while starting the app. Dependencies may still be installing in the background; try opening it again in a minute."
        case .http(let status, let message):
            return message.isEmpty ? "App Space returned HTTP \(status)." : "HTTP \(status): \(message)"
        }
    }
}

public final class CloudComputerAppSpaceClient: @unchecked Sendable {
    public let connection: OpenSandboxConnection
    private let apiKey: String
    private let session: URLSession

    public init(connection: OpenSandboxConnection, apiKey: String) {
        self.connection = connection
        self.apiKey = apiKey
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 120
        self.session = URLSession(configuration: config)
    }

    deinit { session.invalidateAndCancel() }

    public func listApps() async throws -> CloudComputerAppListResponse {
        try await request("GET", path: "v1/apps")
    }

    public func listWorkspaces() async throws -> [CloudComputerWorkspaceItem] {
        struct Response: Decodable { let workspaces: [CloudComputerWorkspaceItem] }
        let res: Response = try await request("GET", path: "v1/workspaces")
        return res.workspaces.filter { $0.state == "running" }
    }

    public func importWorkspace(
        workspaceID: String,
        name: String,
        description: String,
        startCommand: String,
        installCommand: String?
    ) async throws -> CloudComputerAppItem {
        struct Body: Encodable {
            let workspaceID: String
            let name: String
            let description: String
            let startCommand: String
            let installCommand: String?
        }
        let trimmedInstall = installCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = Body(
            workspaceID: workspaceID.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            startCommand: startCommand.trimmingCharacters(in: .whitespacesAndNewlines),
            installCommand: (trimmedInstall?.isEmpty == false) ? trimmedInstall : nil
        )
        return try await request("POST", path: "v1/apps/import", body: body)
    }

    public func launchApp(appID: String) async throws -> CloudComputerAppItem {
        try await request("POST", path: "v1/apps/\(appID)/launch")
    }

    public func stopApp(appID: String) async throws -> CloudComputerAppItem {
        try await request("POST", path: "v1/apps/\(appID)/stop")
    }

    @discardableResult
    public func syncApp(appID: String) async throws -> CloudComputerSyncResponse {
        try await request("POST", path: "v1/apps/\(appID)/sync")
    }

    public func deleteApp(appID: String) async throws {
        struct DeleteResponse: Decodable { let deleted: Bool }
        let _: DeleteResponse = try await request("DELETE", path: "v1/apps/\(appID)")
    }

    private func request<Response: Decodable>(
        _ method: String,
        path: String
    ) async throws -> Response {
        try await send(method, path: path, bodyData: nil)
    }

    private func request<Body: Encodable, Response: Decodable>(
        _ method: String,
        path: String,
        body: Body
    ) async throws -> Response {
        let data = try JSONEncoder().encode(body)
        return try await send(method, path: path, bodyData: data)
    }

    private func send<Response: Decodable>(
        _ method: String,
        path: String,
        bodyData: Data?
    ) async throws -> Response {
        guard !apiKey.isEmpty else { throw CloudComputerAppSpaceError.missingCredentials }
        let url = connection.endpoint.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = bodyData
        req.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        req.setValue(connection.id.uuidString.lowercased(), forHTTPHeaderField: "X-MobileLLM-Server-ID")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch let urlError as URLError where urlError.code == .timedOut {
            throw CloudComputerAppSpaceError.gatewayTimeout
        }

        guard let http = response as? HTTPURLResponse else {
            throw CloudComputerAppSpaceError.http(status: 0, message: "Invalid server response.")
        }
        if http.statusCode == 504 {
            throw CloudComputerAppSpaceError.gatewayTimeout
        }
        guard (200...299).contains(http.statusCode) else {
            let message = Self.extractErrorMessage(from: data)
            throw CloudComputerAppSpaceError.http(status: http.statusCode, message: message)
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    static func extractErrorMessage(from data: Data) -> String {
        struct ErrorPayload: Decodable {
            let detail: String?
            let error: String?
        }
        if let decoded = try? JSONDecoder().decode(ErrorPayload.self, from: data) {
            if let detail = decoded.detail, !detail.isEmpty { return detail }
            if let error = decoded.error, !error.isEmpty { return error }
        }
        return String(data: data.prefix(500), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
