// SPDX-License-Identifier: MIT

import Foundation
import SwiftUI
import WebKit
import AppUI

/// Derives Cloud Computer desktop/terminal URLs from a configured `/sandbox-api` endpoint.
public enum CloudComputerEndpoints: Sendable {
    public enum Surface: String, CaseIterable, Identifiable, Sendable {
        case desktop
        case terminal

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .desktop: "Desktop"
            case .terminal: "Terminal"
            }
        }

        public var systemImage: String {
            switch self {
            case .desktop: "display"
            case .terminal: "terminal"
            }
        }
    }

    public static func baseURL(from sandboxEndpoint: URL) -> URL? {
        guard var parts = URLComponents(url: sandboxEndpoint, resolvingAgainstBaseURL: false) else { return nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        if parts.path == "/sandbox-api" {
            parts.path = ""
        } else if parts.path.hasSuffix("/sandbox-api") {
            parts.path.removeLast("/sandbox-api".count)
        } else {
            return nil
        }
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    public static func url(for surface: Surface, sandboxEndpoint: URL, apiKey: String?) -> URL? {
        guard let base = baseURL(from: sandboxEndpoint),
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        let basePath = parts.path

        switch surface {
        case .terminal:
            parts.path = basePath + "/terminal/"
            parts.queryItems = nil
            return parts.url
        case .desktop:
            parts.path = basePath + "/desktop/vnc.html"
            let trimmedPrefix = basePath.hasPrefix("/") ? String(basePath.dropFirst()) : basePath
            let wsPath = trimmedPrefix.isEmpty ? "desktop/websockify" : "\(trimmedPrefix)/desktop/websockify"
            var items = [
                URLQueryItem(name: "autoconnect", value: "true"),
                URLQueryItem(name: "resize", value: "scale"),
                URLQueryItem(name: "path", value: wsPath),
            ]
            if let apiKey, !apiKey.isEmpty {
                items.append(URLQueryItem(name: "password", value: String(apiKey.prefix(8))))
            }
            parts.queryItems = items
            return parts.url
        }
    }

    public static func previewURL(previewPath: String, sandboxEndpoint: URL) -> URL? {
        guard previewPath.hasPrefix("/preview/"),
              !previewPath.contains(".."),
              !previewPath.contains("\\"),
              let base = baseURL(from: sandboxEndpoint),
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        parts.path += previewPath
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}

struct CloudComputerSheetView: View {
    let sandboxEndpoint: URL
    let apiKey: String?

    @State private var surface: CloudComputerEndpoints.Surface
    @State private var reloadToken = 0
    @State private var isLoading = false
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    init(sandboxEndpoint: URL, initialSurface: CloudComputerEndpoints.Surface, apiKey: String?) {
        self.sandboxEndpoint = sandboxEndpoint
        self.apiKey = apiKey
        _surface = State(initialValue: initialSurface)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isLoading {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(Theme.accent)
                }
                if let errorMessage {
                    HStack(spacing: Theme.Space.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.danger)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(Theme.danger)
                            .lineLimit(2)
                        Spacer()
                        Button("Retry") { reloadToken += 1 }
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                    .background(Theme.bg)
                }

                if let targetURL = CloudComputerEndpoints.url(for: surface, sandboxEndpoint: sandboxEndpoint, apiKey: apiKey) {
                    CloudComputerWebViewRepresentable(
                        url: targetURL,
                        allowedHost: sandboxEndpoint.host,
                        apiKey: apiKey,
                        reloadToken: reloadToken,
                        isLoading: $isLoading,
                        errorMessage: $errorMessage
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        "Cloud computer unavailable",
                        systemImage: "display.trianglebadge.exclamationmark",
                        description: Text("Configure an endpoint ending in /sandbox-api to open the remote desktop or terminal.")
                    )
                }
            }
            .background(Theme.bg)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Surface", selection: $surface) {
                        ForEach(CloudComputerEndpoints.Surface.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 220)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        reloadToken += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Reload")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 640)
        #endif
    }
}

struct CloudComputerAppPreviewSheet: View {
    let appName: String
    let previewURL: URL
    let allowedHost: String?
    let apiKey: String?
    var onStop: (() async -> Void)? = nil

    @State private var reloadToken = 0
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var stopping = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isLoading {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(Theme.accent)
                }
                if let errorMessage {
                    HStack(spacing: Theme.Space.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.danger)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(Theme.danger)
                            .lineLimit(2)
                        Spacer()
                        Button("Retry") { reloadToken += 1 }
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                    .background(Theme.bg)
                }

                CloudComputerWebViewRepresentable(
                    url: previewURL,
                    allowedHost: allowedHost,
                    apiKey: apiKey,
                    reloadToken: reloadToken,
                    isLoading: $isLoading,
                    errorMessage: $errorMessage
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Theme.bg)
            .navigationTitle(appName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    HStack(spacing: Theme.Space.sm) {
                        Button {
                            reloadToken += 1
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("Reload")

                        if let onStop {
                            Button(role: .destructive) {
                                stopping = true
                                Task {
                                    await onStop()
                                    stopping = false
                                    dismiss()
                                }
                            } label: {
                                Image(systemName: "stop.circle")
                            }
                            .disabled(stopping)
                            .accessibilityLabel("Stop app")
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 640)
        #endif
    }
}

final class CloudComputerWebCoordinator: NSObject, WKNavigationDelegate {
    var lastLoadedURL: URL?
    var lastReloadToken: Int = 0
    var allowedHost: String?
    var apiKey: String?
    var setLoading: (Bool) -> Void
    var setError: (String?) -> Void

    init(
        allowedHost: String?,
        apiKey: String?,
        setLoading: @escaping (Bool) -> Void,
        setError: @escaping (String?) -> Void
    ) {
        self.allowedHost = allowedHost
        self.apiKey = apiKey
        self.setLoading = setLoading
        self.setError = setError
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        DispatchQueue.main.async {
            self.setLoading(true)
            self.setError(nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        DispatchQueue.main.async {
            self.setLoading(false)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    private func handleNavigationError(_ error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        DispatchQueue.main.async {
            self.setLoading(false)
            self.setError(error.localizedDescription)
        }
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic,
           let allowedHost,
           space.host.lowercased() == allowedHost.lowercased(),
           challenge.previousFailureCount == 0,
           let password = apiKey,
           !password.isEmpty {
            let credential = URLCredential(user: "mobilellm", password: password, persistence: .forSession)
            completionHandler(.useCredential, credential)
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

@MainActor
private func makeCloudComputerWebView(coordinator: CloudComputerWebCoordinator) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.defaultWebpagePreferences.allowsContentJavaScript = true
    config.websiteDataStore = .default()
    let webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = coordinator
    #if os(iOS)
    webView.scrollView.contentInsetAdjustmentBehavior = .automatic
    #endif
    return webView
}

@MainActor
private func syncCloudComputerWebView(
    _ webView: WKWebView,
    url: URL,
    allowedHost: String?,
    apiKey: String?,
    reloadToken: Int,
    coordinator: CloudComputerWebCoordinator
) {
    coordinator.allowedHost = allowedHost
    coordinator.apiKey = apiKey
    if coordinator.lastLoadedURL != url {
        coordinator.lastLoadedURL = url
        coordinator.lastReloadToken = reloadToken
        webView.load(URLRequest(url: url))
    } else if coordinator.lastReloadToken != reloadToken {
        coordinator.lastReloadToken = reloadToken
        webView.reload()
    }
}

@MainActor
private func teardownCloudComputerWebView(_ webView: WKWebView) {
    webView.stopLoading()
    webView.navigationDelegate = nil
    if let blank = URL(string: "about:blank") {
        webView.load(URLRequest(url: blank))
    }
}

#if os(iOS)
private struct CloudComputerWebViewRepresentable: UIViewRepresentable {
    let url: URL
    let allowedHost: String?
    let apiKey: String?
    let reloadToken: Int
    @Binding var isLoading: Bool
    @Binding var errorMessage: String?

    func makeCoordinator() -> CloudComputerWebCoordinator {
        CloudComputerWebCoordinator(
            allowedHost: allowedHost,
            apiKey: apiKey,
            setLoading: { isLoading = $0 },
            setError: { errorMessage = $0 }
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        makeCloudComputerWebView(coordinator: context.coordinator)
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        syncCloudComputerWebView(
            uiView,
            url: url,
            allowedHost: allowedHost,
            apiKey: apiKey,
            reloadToken: reloadToken,
            coordinator: context.coordinator
        )
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: CloudComputerWebCoordinator) {
        teardownCloudComputerWebView(uiView)
    }
}
#elseif os(macOS)
private struct CloudComputerWebViewRepresentable: NSViewRepresentable {
    let url: URL
    let allowedHost: String?
    let apiKey: String?
    let reloadToken: Int
    @Binding var isLoading: Bool
    @Binding var errorMessage: String?

    func makeCoordinator() -> CloudComputerWebCoordinator {
        CloudComputerWebCoordinator(
            allowedHost: allowedHost,
            apiKey: apiKey,
            setLoading: { isLoading = $0 },
            setError: { errorMessage = $0 }
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        makeCloudComputerWebView(coordinator: context.coordinator)
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        syncCloudComputerWebView(
            nsView,
            url: url,
            allowedHost: allowedHost,
            apiKey: apiKey,
            reloadToken: reloadToken,
            coordinator: context.coordinator
        )
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: CloudComputerWebCoordinator) {
        teardownCloudComputerWebView(nsView)
    }
}
#endif
