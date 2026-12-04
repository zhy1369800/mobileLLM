// SPDX-License-Identifier: MIT

import AgentContracts
import Foundation

/// Complete frozen input to deterministic per-pass tool selection.
public struct ToolSelectionInput: Hashable, Codable, Sendable {
    public let policy: ConversationToolPolicy
    public let catalog: ToolCatalogSnapshot
    public let availableCapabilities: AgentCapabilitySet
    public let latestUserRequest: String
    public let attachmentMIMETypes: [String]
    public let activeSkillToolHints: [AgentToolLogicalID]
    public let recentSuccessfulToolChain: [AgentToolLogicalID]
    public let explicitlyRequestedToolIDs: [AgentToolLogicalID]
    public let maximumAdvertisedTools: UInt16

    public init(
        policy: ConversationToolPolicy,
        catalog: ToolCatalogSnapshot,
        availableCapabilities: AgentCapabilitySet,
        latestUserRequest: String,
        attachmentMIMETypes: some Sequence<String> = [],
        activeSkillToolHints: some Sequence<AgentToolLogicalID> = [],
        recentSuccessfulToolChain: [AgentToolLogicalID] = [],
        explicitlyRequestedToolIDs: some Sequence<AgentToolLogicalID> = [],
        maximumAdvertisedTools: UInt16 = 5
    ) throws {
        let attachments = Array(Set(attachmentMIMETypes)).sorted()
        let skillHints = Array(Set(activeSkillToolHints)).sorted()
        let explicit = Array(Set(explicitlyRequestedToolIDs)).sorted()
        guard latestUserRequest.utf8.count <= 1_048_576,
              (1 ... 64).contains(maximumAdvertisedTools),
              attachments.allSatisfy(Self.isMIMEType),
              recentSuccessfulToolChain.count <= 64
        else { throw ToolSelectionError.invalidInput }
        self.policy = policy
        self.catalog = catalog
        self.availableCapabilities = availableCapabilities
        self.latestUserRequest = latestUserRequest
        self.attachmentMIMETypes = attachments
        self.activeSkillToolHints = skillHints
        self.recentSuccessfulToolChain = recentSuccessfulToolChain
        self.explicitlyRequestedToolIDs = explicit
        self.maximumAdvertisedTools = maximumAdvertisedTools
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let attachments = try container.decode([String].self, forKey: .attachmentMIMETypes)
        let skillHints = try container.decode([AgentToolLogicalID].self, forKey: .activeSkillToolHints)
        let recent = try container.decode([AgentToolLogicalID].self, forKey: .recentSuccessfulToolChain)
        let explicit = try container.decode([AgentToolLogicalID].self, forKey: .explicitlyRequestedToolIDs)
        do {
            try self.init(
                policy: container.decode(ConversationToolPolicy.self, forKey: .policy),
                catalog: container.decode(ToolCatalogSnapshot.self, forKey: .catalog),
                availableCapabilities: container.decode(AgentCapabilitySet.self, forKey: .availableCapabilities),
                latestUserRequest: container.decode(String.self, forKey: .latestUserRequest),
                attachmentMIMETypes: attachments,
                activeSkillToolHints: skillHints,
                recentSuccessfulToolChain: recent,
                explicitlyRequestedToolIDs: explicit,
                maximumAdvertisedTools: container.decode(UInt16.self, forKey: .maximumAdvertisedTools)
            )
            guard attachmentMIMETypes == attachments,
                  activeSkillToolHints == skillHints,
                  explicitlyRequestedToolIDs == explicit
            else { throw ToolSelectionError.invalidInput }
        } catch {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: String(describing: error))
            )
        }
    }

    fileprivate var digest: StableDigest {
        var components: [Data] = [
            Data(String(policy.masterEnabled).utf8),
            Data(String(policy.selectionPolicyVersion).utf8),
            Data(String(policy.materializedFromGlobalTemplate).utf8),
            Data(String(catalog.revision).utf8),
            Data(latestUserRequest.utf8),
            Data(String(maximumAdvertisedTools).utf8),
            Data(availableCapabilities.fingerprint.rawValue.utf8),
        ]
        components += policy.allowedToolIDs.map { Data("allowed:\($0.description)".utf8) }
        components += policy.pinnedToolIDs.map { Data("pinned:\($0.description)".utf8) }
        components += catalog.descriptors.map { Data("descriptor:\($0.id.description)".utf8) }
        components += catalog.unavailable.map {
            Data("unavailable:\($0.logicalID.description):\($0.reason.rawValue)".utf8)
        }
        components += attachmentMIMETypes.map { Data("attachment:\($0)".utf8) }
        components += activeSkillToolHints.map { Data("skill:\($0.description)".utf8) }
        components += recentSuccessfulToolChain.map { Data("recent:\($0.description)".utf8) }
        components += explicitlyRequestedToolIDs.map { Data("explicit:\($0.description)".utf8) }
        return StableDigest.fingerprint(domain: "tool-selector-input.v1", components: components)
    }

    private static func isMIMEType(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        return value == value.lowercased()
            && value.utf8.count <= 127
            && parts.count == 2
            && parts.allSatisfy {
                !$0.isEmpty && $0.allSatisfy { $0.isASCII && !$0.isWhitespace }
            }
    }

    private enum CodingKeys: String, CodingKey {
        case policy, catalog, availableCapabilities, latestUserRequest, attachmentMIMETypes
        case activeSkillToolHints, recentSuccessfulToolChain, explicitlyRequestedToolIDs
        case maximumAdvertisedTools
    }
}

/// Exact selected descriptors plus unavailable allowed tools retained for UI inspection.
public struct ToolSelectionResult: Hashable, Codable, Sendable {
    public let snapshot: AgentToolSelectionSnapshot
    public let descriptors: [AgentToolDescriptor]
    public let unavailable: [UnavailableTool]

    public init(
        snapshot: AgentToolSelectionSnapshot,
        descriptors: [AgentToolDescriptor],
        unavailable: [UnavailableTool]
    ) throws {
        guard snapshot.decisions.map(\.descriptorID) == descriptors.map(\.id),
              unavailable == Array(Set(unavailable)).sorted()
        else { throw ToolSelectionError.invalidInput }
        self.snapshot = snapshot
        self.descriptors = descriptors
        self.unavailable = unavailable
    }
}

/// Pure deterministic selector. It can narrow user authority but has no API capable of expanding it
/// or performing model inference/tool execution.
public struct DeterministicToolSelector: Sendable {
    public static let selectorID = "mobilellm.selector-v2"

    public init() {}

    public func select(_ input: ToolSelectionInput) throws -> ToolSelectionResult {
        let allowed = Set(input.policy.allowedToolIDs)
        let pinned = Set(input.policy.pinnedToolIDs)
        let skillHints = Set(input.activeSkillToolHints)
        let explicit = Set(input.explicitlyRequestedToolIDs)
        let recentRanks = Dictionary(
            input.recentSuccessfulToolChain.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: min
        )
        let catalogByLogicalID = Dictionary(
            uniqueKeysWithValues: input.catalog.descriptors.map { ($0.id.logicalID, $0) }
        )
        let unavailableByLogicalID = Dictionary(
            uniqueKeysWithValues: input.catalog.unavailable.map { ($0.logicalID, $0.reason) }
        )

        var unavailable: [UnavailableTool] = []
        for logicalID in input.policy.allowedToolIDs {
            if let reason = unavailableByLogicalID[logicalID] {
                unavailable.append(UnavailableTool(logicalID: logicalID, reason: reason))
            } else if let descriptor = catalogByLogicalID[logicalID] {
                if !descriptor.requiredCapabilities.isSubset(of: input.availableCapabilities) {
                    unavailable.append(
                        UnavailableTool(logicalID: logicalID, reason: .capabilityUnavailable)
                    )
                }
            } else {
                unavailable.append(UnavailableTool(logicalID: logicalID, reason: .descriptorMissing))
            }
        }

        guard input.policy.masterEnabled else {
            let snapshot = try AgentToolSelectionSnapshot(
                selectorID: Self.selectorID,
                policyVersion: input.policy.selectionPolicyVersion,
                inputDigest: input.digest,
                decisions: []
            )
            return try ToolSelectionResult(
                snapshot: snapshot,
                descriptors: [],
                unavailable: unavailable.sorted()
            )
        }

        let unavailableIDs = Set(unavailable.map(\.logicalID))
        let requestTokens = Self.tokens(in: input.latestUserRequest)
        let isMetaQuery = Self.hasMetaToolQuery(in: input.latestUserRequest)
        var candidates: [Candidate] = []
        for descriptor in input.catalog.descriptors {
            let logicalID = descriptor.id.logicalID
            guard allowed.contains(logicalID), !unavailableIDs.contains(logicalID) else { continue }
            var reasons: Set<String> = []
            var score = 0
            if pinned.contains(logicalID) {
                score += 10_000
                reasons.insert("user.pinned")
            }
            if explicit.contains(logicalID) || Self.isExplicitlyNamed(descriptor, in: input.latestUserRequest) {
                score += 8_000
                reasons.insert("request.explicit")
            }
            if skillHints.contains(logicalID) {
                score += 4_000
                reasons.insert("skill.hint")
            }
            if let rank = recentRanks[logicalID] {
                score += max(1, 1_000 - rank)
                reasons.insert("chain.recent")
            }
            let lexicalMatches = Self.lexicalScore(descriptor: descriptor, requestTokens: requestTokens)
            if lexicalMatches > 0 {
                score += lexicalMatches
                reasons.insert("request.semantic")
            }
            let localizedMatches = Self.localizedScore(descriptor: descriptor, in: input.latestUserRequest)
            if localizedMatches > 0 {
                score += localizedMatches
                reasons.insert("request.localized")
            }
            if isMetaQuery {
                score += 500
                reasons.insert("request.meta")
            }

            // Images are model input, not a reason to browse. Network tools require a positive,
            // request-derived signal; an attachment or generic phrase such as “what's this?” never
            // selects Web Search by itself.
            let isNetworkTool = descriptor.effects.contains(.networkRead)
                || descriptor.effects.contains(.unknownExternal)
            let hasStrongNetworkSignal = reasons.contains("request.explicit")
                || reasons.contains("request.meta")
                || reasons.contains("request.localized")
                || (reasons.contains("request.semantic") && Self.hasNetworkIntent(requestTokens))
                || reasons.contains("user.pinned")
                || reasons.contains("skill.hint")
            if isNetworkTool, !hasStrongNetworkSignal { continue }
            guard score > 0 else { continue }
            candidates.append(
                Candidate(descriptor: descriptor, score: score, reasons: reasons.sorted())
            )
        }

        candidates.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.descriptor.id < $1.descriptor.id
        }
        let selected = Array(candidates.prefix(Int(input.maximumAdvertisedTools)))
        let decisions = try selected.map {
            try AgentToolSelectionDecision(
                descriptorID: $0.descriptor.id,
                rationaleCodes: $0.reasons
            )
        }
        let snapshot = try AgentToolSelectionSnapshot(
            selectorID: Self.selectorID,
            policyVersion: input.policy.selectionPolicyVersion,
            inputDigest: input.digest,
            decisions: decisions
        )
        return try ToolSelectionResult(
            snapshot: snapshot,
            descriptors: selected.map(\.descriptor),
            unavailable: unavailable.sorted()
        )
    }

    private struct Candidate {
        let descriptor: AgentToolDescriptor
        let score: Int
        let reasons: [String]
    }

    private static func isExplicitlyNamed(
        _ descriptor: AgentToolDescriptor,
        in request: String
    ) -> Bool {
        let request = asciiLowercased(request)
        let names = [descriptor.id.logicalID.name, descriptor.title]
            .map(asciiLowercased)
            .filter { $0.utf8.count >= 3 }
        return names.contains { request.contains($0) }
    }

    private static func lexicalScore(
        descriptor: AgentToolDescriptor,
        requestTokens: Set<String>
    ) -> Int {
        guard !requestTokens.isEmpty else { return 0 }
        let descriptorTokens = tokens(
            in: descriptor.id.logicalID.name + " " + descriptor.title + " " + descriptor.summary
        ).subtracting(stopWords)
        return requestTokens.subtracting(stopWords).intersection(descriptorTokens).count * 20
    }

    private static func localizedScore(
        descriptor: AgentToolDescriptor,
        in request: String
    ) -> Int {
        let lower = request.lowercased()
        let name = descriptor.id.logicalID.name.lowercased()
        var score = 0
        if ["web_search", "fetch_webpage", "wikipedia"].contains(name) {
            let searchKeywords = [
                "搜索", "查找", "搜一下", "新闻", "百度", "谷歌", "查一下", "网页", "浏览",
                "上网", "百科", "天气", "气温", "最新", "实时", "行情", "汇率", "股价", "今天发生了什么"
            ]
            if searchKeywords.contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["calculator"].contains(name) {
            let calcKeywords = ["计算", "等于多少", "求和", "算一下", "算法", "加法", "减法", "乘法", "除法", "算算"]
            if calcKeywords.contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["current_datetime", "clock"].contains(name) {
            let timeKeywords = ["几点", "时间", "日期", "今天几号", "星期几", "当前时间", "现在时间", "今天是几月几日"]
            if timeKeywords.contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["calendar", "calendar_event_tool", "create_calendar_event", "list_calendar_events"].contains(name) {
            if ["日历", "日程", "安排", "会议", "空闲", "排期", "是否有空"].contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["generate_image"].contains(name) {
            let imageKeywords = [
                "画", "生图", "生成图片", "画一张", "画个", "作画", "绘图", "插画", "海报",
                "draw", "paint", "generate image", "create image", "illustration", "image"
            ]
            if imageKeywords.contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["vision_analysis"].contains(name) {
            let visionKeywords = [
                "图片", "照片", "截图", "图像", "文件", "文档", "pdf", "表格", "音频", "视频", "附件",
                "看看", "识别", "提取", "ocr", "读一下", "分析一下", "总结",
                "attached_file", "attached_image", "image", "photo", "picture", "screenshot",
                "file", "document", "attachment", "audio", "video", "analyze"
            ]
            if visionKeywords.contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["reminder_task_tool", "create_reminder", "reminders"].contains(name) {
            if ["提醒", "备忘", "别忘", "待办"].contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["location_info_tool", "current_location", "location"].contains(name) {
            if ["位置", "定位", "在哪", "当前城市", "经纬度", "坐标", "地址"].contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["map_kit_tool", "maps", "navigation"].contains(name) {
            if ["路线", "怎么去", "导航", "去哪", "多久能到", "距离", "附近", "周边", "多远", "公里", "ETA", "驾车", "步行"].contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["remember", "recall", "memory"].contains(name) {
            if ["记住", "回忆", "之前说过", "你还记得"].contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        if ["shortcut_automation_tool", "shortcut_automation", "shortcuts"].contains(name) {
            let shortcutKeywords = ["快捷指令", "捷径", "自动化", "shortcut", "shortcuts", "执行指令", "运行指令", "跑个捷径"]
            if shortcutKeywords.contains(where: { lower.contains($0) }) {
                score += 300
            }
        }
        return score
    }

    private static func hasMetaToolQuery(in request: String) -> Bool {
        let lower = request.lowercased()
        let keywords = [
            "哪些工具", "什么工具", "可用工具", "有什么工具", "你的工具", "工具列表",
            "你能做什么", "你的能力", "支持什么功能", "有哪些功能", "what tools",
            "which tools", "available tools", "list tools", "help"
        ]
        return keywords.contains { lower.contains($0) }
    }

    private static func hasNetworkIntent(_ tokens: Set<String>) -> Bool {
        !tokens.isDisjoint(with: networkIntentTokens)
    }

    private static func tokens(in value: String) -> Set<String> {
        let normalized = asciiLowercased(value)
        var result = Set(normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        // Descriptors use English identifiers. Match explicit Chinese intent without requiring the
        // user to name those identifiers or sending their request to an extra translation model.
        for (phrase, aliases) in chineseIntentAliases where normalized.contains(phrase) {
            result.formUnion(aliases)
        }
        // Regional research prompts often say 检索 instead of 搜索. Require web context so a
        // request to search local files does not gain a network advertisement from that synonym.
        if normalized.contains("检索") || normalized.contains("檢索"),
           ["官方", "网页", "網頁", "网站", "網站", "在线", "联网", "域名", "一手来源", "https://", "http://"]
            .contains(where: normalized.contains) {
            result.formUnion(["search", "web", "source"])
        }
        return result
    }

    private static let chineseIntentAliases: [(String, [String])] = [
        ("搜索", ["search", "web"]), ("搜尋", ["search", "web"]),
        ("查找", ["search"]), ("联网", ["internet", "web"]), ("上网", ["web"]),
        ("最新", ["latest", "current"]), ("今天", ["today", "current"]),
        ("天气", ["weather", "search"]), ("天氣", ["weather", "search"]),
        ("网页", ["web", "page", "fetch"]), ("網頁", ["web", "page", "fetch"]),
        ("官网", ["web", "website"]), ("官網", ["web", "website"]),
        ("维基", ["wikipedia"]), ("維基", ["wikipedia"]),
        ("几点", ["clock", "time"]), ("时间", ["clock", "time"]),
        ("计算", ["calculator", "calculate"]), ("計算", ["calculator", "calculate"]),
        ("记住", ["remember", "memory"]), ("記住", ["remember", "memory"]),
        ("回忆", ["recall", "memory"]), ("回憶", ["recall", "memory"]),
        ("日历", ["calendar"]), ("日曆", ["calendar"]),
        ("提醒", ["reminder"]), ("位置", ["location"]),
    ]

    private static func asciiLowercased(_ value: String) -> String {
        String(value.unicodeScalars.map { scalar in
            if (65 ... 90).contains(scalar.value),
               let lowered = UnicodeScalar(scalar.value + 32)
            {
                return Character(lowered)
            }
            return Character(scalar)
        })
    }

    private static let stopWords: Set<String> = [
        "a", "an", "and", "are", "can", "do", "for", "from", "how", "i", "in", "is",
        "it", "me", "my", "of", "on", "please", "the", "this", "to", "tool", "what",
        "with", "you",
    ]

    private static let networkIntentTokens: Set<String> = [
        "browse", "current", "internet", "latest", "lookup", "news", "online", "search",
        "source", "sources", "today", "web", "website",
    ]
}
