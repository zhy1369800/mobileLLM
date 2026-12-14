// SPDX-License-Identifier: MIT

import AgentRuntime
import AppUI
import SwiftUI

private struct ActiveAppPreview: Identifiable {
    let id: String
    let appName: String
    let url: URL
}

struct CloudComputerAppSpaceView: View {
    let connection: OpenSandboxConnection
    let apiKey: String
    @State private var client: CloudComputerAppSpaceClient

    @State private var apps: [CloudComputerAppItem] = []
    @State private var storageBackend: String = "local"
    @State private var loading = false
    @State private var busyAppID: String?
    @State private var activePreview: ActiveAppPreview?
    @State private var showImport = false
    @State private var deleteCandidate: CloudComputerAppItem?
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @Environment(\.dismiss) private var dismiss

    init(connection: OpenSandboxConnection, apiKey: String) {
        self.connection = connection
        self.apiKey = apiKey
        _client = State(initialValue: CloudComputerAppSpaceClient(connection: connection, apiKey: apiKey))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.lg) {
                    headerCard

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(Theme.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .studioCard()
                    }
                    if let statusMessage {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(Theme.fitGreen)
                    }

                    if loading && apps.isEmpty {
                        HStack(spacing: Theme.Space.sm) {
                            ProgressView()
                            Text("Loading saved apps…")
                                .font(.callout)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, Theme.Space.lg)
                    } else if apps.isEmpty {
                        ContentUnavailableView(
                            "No saved apps yet",
                            systemImage: "square.grid.2x2",
                            description: Text("Import a generated project from an active workspace to persist it on your Cloud Computer storage.")
                        )
                        .padding(.vertical, Theme.Space.lg)
                    } else {
                        ForEach(apps) { app in
                            appCard(app)
                        }
                    }
                }
                .padding(Theme.Space.lg)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.bg)
            .navigationTitle("App space")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    HStack(spacing: Theme.Space.sm) {
                        Button {
                            Task { await refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(loading)
                        .accessibilityLabel("Refresh apps")

                        Button {
                            showImport = true
                        } label: {
                            Label("Import", systemImage: "plus")
                        }
                        .accessibilityIdentifier("app-space.import")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await refresh() }
            .sheet(item: $activePreview) { preview in
                CloudComputerAppPreviewSheet(
                    appName: preview.appName,
                    previewURL: preview.url,
                    allowedHost: connection.endpoint.host,
                    apiKey: apiKey,
                    onStop: { await stopApp(appID: preview.id) }
                )
            }
            .sheet(isPresented: $showImport) {
                ImportWorkspaceSheet(client: client) { imported in
                    upsert(imported)
                    statusMessage = "Saved \(imported.name) to App space."
                }
            }
            .alert(
                "Delete \(deleteCandidate?.name ?? "app")?",
                isPresented: Binding(
                    get: { deleteCandidate != nil },
                    set: { if !$0 { deleteCandidate = nil } }
                )
            ) {
                Button("Delete", role: .destructive) {
                    if let target = deleteCandidate {
                        deleteCandidate = nil
                        Task { await deleteApp(appID: target.appID) }
                    }
                }
                Button("Cancel", role: .cancel) { deleteCandidate = nil }
            } message: {
                Text("This stops the app if running and removes its saved source and data from storage.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 560)
        #endif
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Label(
                    storageBackend == "bucket" ? "Storage: Bucket /data" : "Storage: Container local",
                    systemImage: storageBackend == "bucket" ? "externaldrive.connected.to.line.below" : "internaldrive"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(storageBackend == "bucket" ? Theme.fitGreen : Theme.textSecondary)

                Spacer()

                Text("\(apps.count) apps")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
            }

            Text("Tap an app to start it on demand and open its live preview inside the app.")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .studioCard()
    }

    private func appCard(_ app: CloudComputerAppItem) -> some View {
        let isBusy = busyAppID == app.appID
        return VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .top, spacing: Theme.Space.md) {
                Image(systemName: app.icon.isEmpty ? "app.dashed" : app.icon)
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                    .frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: Theme.Space.sm) {
                        Text(app.name)
                            .font(.headline)
                            .foregroundStyle(Theme.textPrimary)

                        if app.running, let port = app.port {
                            Text("Running :\(port)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Theme.fitGreen.opacity(0.15))
                                .foregroundStyle(Theme.fitGreen)
                                .clipShape(Capsule())
                        } else {
                            Text("Stopped")
                                .font(.caption2)
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }

                    if !app.description.isEmpty {
                        Text(app.description)
                            .font(.subheadline)
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text("\(app.fileCount) files · \(app.startCommand)")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
                Spacer()
            }

            HStack(spacing: Theme.Space.sm) {
                Button {
                    Task { await launchAndOpen(app) }
                } label: {
                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label(app.running ? "Open" : "Launch & Open", systemImage: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busyAppID != nil)
                .accessibilityIdentifier("app-space.launch.\(app.appID)")

                if app.running {
                    Button {
                        Task { await syncApp(appID: app.appID) }
                    } label: {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .disabled(busyAppID != nil)

                    Button(role: .destructive) {
                        Task { await stopApp(appID: app.appID) }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .disabled(busyAppID != nil)
                }

                Spacer()

                Button(role: .destructive) {
                    deleteCandidate = app
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .disabled(busyAppID != nil)
                .accessibilityLabel("Delete \(app.name)")
            }
        }
        .studioCard()
    }

    private func upsert(_ item: CloudComputerAppItem) {
        if let idx = apps.firstIndex(where: { $0.appID == item.appID }) {
            apps[idx] = item
        } else {
            apps.insert(item, at: 0)
        }
    }

    private func refresh() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            let res = try await client.listApps()
            apps = res.apps
            storageBackend = res.storageBackend
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func launchAndOpen(_ app: CloudComputerAppItem) async {
        busyAppID = app.appID
        errorMessage = nil
        statusMessage = nil
        defer { busyAppID = nil }
        do {
            let launched = try await client.launchApp(appID: app.appID)
            upsert(launched)
            guard let previewPath = launched.previewPath,
                  let previewURL = CloudComputerEndpoints.previewURL(
                      previewPath: previewPath,
                      sandboxEndpoint: connection.endpoint
                  ) else {
                throw CloudComputerAppSpaceError.invalidURL
            }
            activePreview = ActiveAppPreview(id: launched.appID, appName: launched.name, url: previewURL)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncApp(appID: String) async {
        busyAppID = appID
        errorMessage = nil
        defer { busyAppID = nil }
        do {
            let res = try await client.syncApp(appID: appID)
            statusMessage = res.synced ? "Data synced to storage." : "No runtime data to sync yet."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func stopApp(appID: String) async {
        busyAppID = appID
        errorMessage = nil
        defer { busyAppID = nil }
        do {
            let stopped = try await client.stopApp(appID: appID)
            upsert(stopped)
            statusMessage = "Stopped \(stopped.name) and synced data."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteApp(appID: String) async {
        busyAppID = appID
        errorMessage = nil
        defer { busyAppID = nil }
        do {
            try await client.deleteApp(appID: appID)
            apps.removeAll { $0.appID == appID }
            statusMessage = "Deleted app."
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct ImportWorkspaceSheet: View {
    let client: CloudComputerAppSpaceClient
    let onImported: (CloudComputerAppItem) -> Void

    @State private var workspaces: [CloudComputerWorkspaceItem] = []
    @State private var workspaceID = ""
    @State private var name = ""
    @State private var description = ""
    @State private var startCommand = "python3 -m http.server $PORT"
    @State private var installCommand = ""
    @State private var loadingWorkspaces = false
    @State private var submitting = false
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.lg) {
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        Text("Source workspace")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)

                        if loadingWorkspaces {
                            ProgressView()
                        } else if !workspaces.isEmpty {
                            Menu("Choose active workspace") {
                                ForEach(workspaces) { ws in
                                    Button(ws.id) {
                                        workspaceID = ws.id
                                    }
                                }
                            }
                        }

                        TextField("Workspace UUID", text: $workspaceID)
                            .textFieldStyle(.plain)
                            .studioField()
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                    .studioCard()

                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        Text("App metadata & launch")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)

                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            Text("Name").font(.subheadline.weight(.medium))
                            TextField("My Mini App", text: $name)
                                .textFieldStyle(.plain)
                                .studioField()
                        }

                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            Text("Description (optional)").font(.subheadline.weight(.medium))
                            TextField("Short description", text: $description)
                                .textFieldStyle(.plain)
                                .studioField()
                        }

                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            Text("Start command (use $PORT)").font(.subheadline.weight(.medium))
                            TextField("python3 -m http.server $PORT", text: $startCommand)
                                .textFieldStyle(.plain)
                                .studioField()
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                        }

                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            Text("Install command (optional)").font(.subheadline.weight(.medium))
                            TextField("npm install", text: $installCommand)
                                .textFieldStyle(.plain)
                                .studioField()
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                        }
                    }
                    .studioCard()

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(Theme.danger)
                    }
                }
                .padding(Theme.Space.lg)
            }
            .background(Theme.bg)
            .navigationTitle("Import to App space")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitting ? "Saving…" : "Save") {
                        Task { await submit() }
                    }
                    .disabled(submitting || workspaceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || startCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .task { await loadWorkspaces() }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 540)
        #endif
    }

    private func loadWorkspaces() async {
        loadingWorkspaces = true
        defer { loadingWorkspaces = false }
        if let list = try? await client.listWorkspaces() {
            workspaces = list
            if workspaceID.isEmpty, let first = list.first {
                workspaceID = first.id
            }
        }
    }

    private func submit() async {
        submitting = true
        errorMessage = nil
        defer { submitting = false }
        do {
            let item = try await client.importWorkspace(
                workspaceID: workspaceID,
                name: name,
                description: description,
                startCommand: startCommand,
                installCommand: installCommand
            )
            onImported(item)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
