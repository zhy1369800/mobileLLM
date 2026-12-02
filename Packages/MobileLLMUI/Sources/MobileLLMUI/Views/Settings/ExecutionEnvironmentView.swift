// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI
import AgentRuntime

struct ExecutionEnvironmentView: View {
    @Bindable var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var endpoint = ""
    @State private var apiKey = ""
    @State private var busy = false
    @State private var error: String?
    @State private var connecting: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text("OpenSandbox")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)

                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text("Server URL").font(.subheadline.weight(.medium))
                        TextField("https://...", text: $endpoint)
                            .textFieldStyle(.plain)
                            .studioField()
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never).keyboardType(.URL)
                            #endif
                            .accessibilityIdentifier("execution.endpoint")
                    }

                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text("API key").font(.subheadline.weight(.medium))
                        SecureField(settings.sandboxConnection == nil ? "API key" : "API key (stored for this endpoint)", text: $apiKey)
                            .textFieldStyle(.plain)
                            .studioField()
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .accessibilityIdentifier("execution.api-key")
                    }

                    HStack(spacing: Theme.Space.md) {
                        Button(busy ? "Checking…" : "Check and connect") { connect() }
                            .buttonStyle(.borderedProminent)
                            .disabled(busy || endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("execution.connect")
                        if busy { ProgressView() }
                    }
                    if let error { Text(error).foregroundStyle(Theme.danger).font(.callout) }

                    Text("Project files, commands and browser checks run on this server. The API key is stored in Keychain.")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .studioCard()

                if let connection = settings.sandboxConnection {
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        Text("Access")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)

                        Label("Connected to OpenSandbox \(connection.backendVersion)", systemImage: "checkmark.shield")
                            .foregroundStyle(Theme.fitGreen).accessibilityIdentifier("execution.connected")
                        Toggle("Allow for new tasks", isOn: $settings.sandboxEnabled)
                            .tint(Theme.accent)
                            .disabled(busy)
                            .accessibilityIdentifier("execution.enabled")
                        Text("New chats use this selection. For an existing chat, apply its tool settings before sending a new task.")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Remove saved connection", role: .destructive) {
                            connecting?.cancel()
                            do { try settings.disconnectSandbox(); apiKey = ""; error = nil }
                            catch { self.error = error.localizedDescription }
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("execution.remove")
                    }
                    .studioCard()

                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text("Available capabilities")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)

                        if connection.capabilities.contains(.workspaceFiles) { Label("Workspace files", systemImage: "folder") }
                        if connection.capabilities.contains(.codeExecution) { Label("Commands and application servers", systemImage: "terminal") }
                        if connection.capabilities.contains(.applicationInspection) {
                            Label("Browser interaction and screenshots", systemImage: "globe")
                        }
                    }
                    .studioCard()
                }
            }
            .padding(Theme.Space.lg)
            .frame(maxWidth: 560).frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .onAppear { endpoint = settings.sandboxConnection?.endpoint.absoluteString ?? "" }
        .onDisappear { connecting?.cancel() }
    }

    private func connect() {
        connecting?.cancel(); error = nil
        connecting = Task { @MainActor in
            busy = true
            defer { busy = false }
            do {
                let url = try OpenSandboxConnection.validatedEndpoint(endpoint)
                let key: String
                if !apiKey.isEmpty { key = apiKey }
                else if url == settings.sandboxConnection?.endpoint, let stored = try settings.sandboxAPIKey() { key = stored }
                else { throw OpenSandboxError.unavailable }
                let connection = try await OpenSandboxHTTPClient.connect(endpoint: url.absoluteString, apiKey: key)
                try Task.checkCancellation()
                try settings.configureSandbox(connection, apiKey: key)
                apiKey = ""
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
}
