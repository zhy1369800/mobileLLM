// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI

/// A bottom banner that surfaces `ChatStore.banner` on whichever screen the user is on (DESIGN §2.5 /
/// §4). Carries an optional forward action (Undo / Switch to 8B) so errors + destructive actions
/// never dead-end.
struct BannerHost: ViewModifier {
    @Bindable var chat: ChatStore

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let toast = chat.banner {
                banner(toast)
                    .padding(.horizontal, Theme.Space.lg)
                    .padding(.bottom, Theme.Space.xl)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.canvas, value: chat.banner)
    }

    private func banner(_ toast: Toast) -> some View {
        let displayText = Self.displayMessage(for: toast)
        return HStack(spacing: Theme.Space.md) {
            Image(systemName: icon(toast.kind))
                .foregroundStyle(tint(toast.kind))
            Text(displayText)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
                .truncationMode(.tail)
            Spacer(minLength: Theme.Space.sm)
            // Show the forward action AND the dismiss together — an action-carrying sticky banner (a
            // non-auto-dismissing error with "Retry"/"Switch to 8B") was previously undismissable.
            if let title = toast.actionTitle {
                Button(title) { chat.runBannerAction() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
            }
            Button { chat.dismissBanner() } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, Theme.Space.lg).padding(.vertical, Theme.Space.md)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline))
        .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
        .frame(maxWidth: 520)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(displayText)
    }

    static func displayMessage(for toast: Toast) -> String {
        guard toast.kind == .error,
              let braceIndex = toast.message.firstIndex(of: "{")
        else { return toast.message }
        let jsonSlice = String(toast.message[braceIndex...])
        if let endBrace = jsonSlice.lastIndex(of: "}"),
           let data = String(jsonSlice[...endBrace]).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let candidates: [String?] = [
                (obj["error"] as? [String: Any])?["message"] as? String,
                obj["message"] as? String,
                obj["detail"] as? String,
                obj["error"] as? String,
            ]
            if let extracted = candidates.compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty }) {
                return extracted
            }
        }
        if let regex = try? NSRegularExpression(pattern: #""message"\s*:\s*"((?:[^"\\]|\\.)*)""#),
           let match = regex.firstMatch(in: jsonSlice, range: NSRange(jsonSlice.startIndex..., in: jsonSlice)),
           let range = Range(match.range(at: 1), in: jsonSlice) {
            let raw = String(jsonSlice[range])
            let decoded = (try? JSONDecoder().decode(String.self, from: Data("\"\(raw)\"".utf8))) ?? raw
            let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let prefix = String(toast.message[..<braceIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? toast.message : prefix
    }

    private func icon(_ kind: Toast.Kind) -> String {
        switch kind {
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "thermometer.medium"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    private func tint(_ kind: Toast.Kind) -> Color {
        switch kind {
        case .info: Theme.accent
        case .success: Theme.fitGreen
        case .warning: Theme.fitAmber
        case .error: Theme.danger
        }
    }
}

extension View {
    /// Attach the shared chat banner host.
    func bannerHost(_ chat: ChatStore) -> some View { modifier(BannerHost(chat: chat)) }
}
