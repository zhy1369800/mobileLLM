// SPDX-License-Identifier: MIT

import Foundation

/// One configured OpenAI-compatible online service (Responses API). Multiple services are supported:
/// each keeps its own base URL, model id, and Keychain key, and at most one is enabled as the active
/// online model for sends.
public struct OnlineService: Sendable, Hashable, Codable, Identifiable {
    /// Stable identity for the Keychain account and agent-approval destination. NEVER derived from the
    /// mutable base URL: editing a service's address must not re-scope previously approved operations.
    public let id: String
    /// Display name shown in the switcher and settings list.
    public var name: String
    public var baseURL: String
    public var modelID: String?
    /// The selected model's real maximum output tokens when known. nil/0 = unknown: the app omits
    /// the wire limit by default (auto) and uses the conversation context window as the runtime
    /// accounting ceiling.
    public var maximumOutputTokens: Int?
    /// True = this service is the active online model. The settings layer keeps at most one enabled.
    public var isEnabled: Bool
    /// True when this service executes web search natively on the server (spec §15.5).
    /// When active, the app omits its client-side `web_search` tool to prevent duplicate searches.
    public var supportsNativeWebSearch: Bool
    /// True to forbid implicit automatic retries (stream failures, truncation, reasoning-only,
    /// or compatibility fallbacks). Recommended for image generation and pay-per-request endpoints.
    public var disableAutoRetry: Bool
    /// True when this online model accepts image attachments (multimodal vision input).
    public var supportsVision: Bool

    /// The id used by the single-service era (and by the Mac-local config / test env seeding). Keeping
    /// it lets an upgraded install reuse the key already stored under this Keychain account.
    public static let defaultID = "responses-api-key"

    public init(
        id: String = UUID().uuidString,
        name: String,
        baseURL: String,
        modelID: String? = nil,
        maximumOutputTokens: Int? = nil,
        isEnabled: Bool = false,
        supportsNativeWebSearch: Bool = false,
        disableAutoRetry: Bool = false,
        supportsVision: Bool = false
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.modelID = modelID
        self.maximumOutputTokens = maximumOutputTokens
        self.isEnabled = isEnabled
        self.supportsNativeWebSearch = supportsNativeWebSearch
        self.disableAutoRetry = disableAutoRetry
        self.supportsVision = supportsVision
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case baseURL
        case modelID
        case maximumOutputTokens
        case isEnabled
        case supportsNativeWebSearch
        case disableAutoRetry
        case supportsVision
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        baseURL = try container.decode(String.self, forKey: .baseURL)
        modelID = try container.decodeIfPresent(String.self, forKey: .modelID)
        maximumOutputTokens = try container.decodeIfPresent(Int.self, forKey: .maximumOutputTokens)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        supportsNativeWebSearch = try container.decodeIfPresent(
            Bool.self,
            forKey: .supportsNativeWebSearch
        ) ?? false
        disableAutoRetry = try container.decodeIfPresent(
            Bool.self,
            forKey: .disableAutoRetry
        ) ?? false
        supportsVision = try container.decodeIfPresent(
            Bool.self,
            forKey: .supportsVision
        ) ?? false
    }

    /// A copy with the enabled flag replaced.
    public func withEnabled(_ enabled: Bool) -> OnlineService {
        var copy = self
        copy.isEnabled = enabled
        return copy
    }

    /// Non-secret summary used by the settings list.
    public var summary: String {
        let key = modelID ?? "service default"
        return "\(key) · \(baseURL)"
    }

    /// Search/Fetch credentials may only be sent to the official API origin.
    public var supportsDeepSeekWebAPI: Bool {
        guard let url = URL(string: baseURL), url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "api.deepseek.com", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        return ["", "v1"].contains(url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }
}
