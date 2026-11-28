// SPDX-License-Identifier: MIT

import Foundation
import LLMCore

/// Small display formatters shared across the chat + models surfaces.
enum Format {

    /// Recency bucket for the conversation list (DESIGN §4 — Pinned / Today / Yesterday / …).
    enum RecencyGroup: String, CaseIterable {
        case pinned = "Pinned"
        case today = "Today"
        case yesterday = "Yesterday"
        case thisWeek = "Previous 7 Days"
        case thisMonth = "Previous 30 Days"
        case older = "Older"
    }

    static func group(for entry: ConversationIndexEntry, now: Date = Date(),
                      calendar: Calendar = .current) -> RecencyGroup {
        if entry.pinned { return .pinned }
        return group(for: entry.updatedAt, now: now, calendar: calendar)
    }

    static func group(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> RecencyGroup {
        if calendar.isDateInToday(date) { return .today }
        if calendar.isDateInYesterday(date) { return .yesterday }
        guard let days = calendar.dateComponents([.day], from: date, to: now).day else { return .older }
        if days < 7 { return .thisWeek }
        if days < 30 { return .thisMonth }
        return .older
    }

    /// A relative timestamp for a list row ("2h", "Mon", "3 Jul").
    static func relative(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) {
            let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: date)
        }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let days = calendar.dateComponents([.day], from: date, to: now).day ?? 0
        let f = DateFormatter()
        f.dateFormat = days < 7 ? "EEE" : "d MMM"
        return f.string(from: date)
    }

    /// The quiet per-message stats footer (DESIGN §4): "Bonsai 8B · 41 tok · 23 tok/s · stop: eos".
    ///
    /// A zero count means "this engine doesn't report one", not "it generated nothing" — the Apple system
    /// engine has no token counters to read — so it's omitted rather than printed as a false `0 tok`. Same
    /// rule the rate has always followed.
    static func statsFooter(_ stats: Stats, modelName: String) -> String {
        var parts = [modelName]
        if stats.genTokens > 0 {
            parts.append("\(stats.genTokens) tok")
        }
        if stats.tokensPerSecond > 0 {
            if stats.tokensPerSecond < 0.1 {
                // A very slow but positive decode rate must not be rounded into a false zero.
                parts.append("<0.1 tok/s")
            } else {
                parts.append(String(format: "%.1f tok/s", stats.tokensPerSecond))
            }
        }
        if stats.stopReason == .maxTokens {
            parts.append("stop: maxTokens ⚠︎ 已达上限 · 可能截断")
        } else if stats.stopReason == .repetition {
            parts.append("stop: repetition ⚠︎ 异常复读拦截")
        } else {
            parts.append("stop: \(stats.stopReason.rawValue)")
        }
        return parts.joined(separator: " · ")
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    /// Compact context count ("1.24k / 8K" or "500 / 8K").
    static func context(_ used: Int, _ cap: Int) -> String {
        "\(compactTokenCount(used)) / \(shortCount(cap))"
    }

    /// Formats a token count: below 1000 as raw number, >= 1000 with 'k' unit and up to 2 decimal places.
    static func compactTokenCount(_ n: Int) -> String {
        guard n >= 1000 else { return "\(n)" }
        let value = (Double(n) / 1000.0 * 100).rounded() / 100.0
        if value.truncatingRemainder(dividingBy: 1) == 0 {
            return "\(Int(value))k"
        } else if (value * 10).truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.1fk", value)
        } else {
            return String(format: "%.2fk", value)
        }
    }

    static func shortCount(_ n: Int) -> String {
        if n >= 1000 { return "\(n / 1000)K" }
        return "\(n)"
    }

    static func shortCount(_ n: Int64) -> String {
        shortCount(Int(clamping: n))
    }

    /// Compact elapsed time ("42s", "3m 12s", "1h 04m").
    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%dh %02dm", hours, minutes) }
        if minutes > 0 { return String(format: "%dm %02ds", minutes, secs) }
        return "\(secs)s"
    }
}
