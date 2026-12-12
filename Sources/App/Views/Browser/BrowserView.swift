import SwiftUI
import WebKit
import LotusDownloadEngine

/// Detected downloadable resource intercepted by the built-in WKWebView browser.
struct InterceptedDownloadRequest: Identifiable {
    let id = UUID()
    let url: URL
    let filename: String?
    let referer: String?
    let cookies: String?
    let userAgent: String?
}

@MainActor
final class BrowserController: NSObject, ObservableObject {
    @Published var urlString: String = "https://www.apple.com"
    @Published var pageTitle: String = ""
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isLoading: Bool = false
    @Published var estimatedProgress: Double = 0
    @Published var interceptedDownload: InterceptedDownloadRequest?

    weak var webView: WKWebView?
    private var observations: [NSKeyValueObservation] = []

    static let downloadableExtensions: Set<String> = [
        "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz",
        "iso", "dmg", "img", "pkg", "ipa", "apk", "exe", "msi", "deb", "rpm",
        "mp4", "mkv", "mov", "avi", "webm", "m4v",
        "mp3", "flac", "wav", "m4a", "aac",
        "pdf", "epub", "bin"
    ]

    func attach(webView: WKWebView) {
        self.webView = webView
        observations = [
            webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.canGoBack = wv.canGoBack }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.canGoForward = wv.canGoForward }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.isLoading = wv.isLoading }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.estimatedProgress = wv.estimatedProgress }
            },
            webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in
                    if let current = wv.url?.absoluteString {
                        self?.urlString = current
                    }
                }
            },
            webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.pageTitle = wv.title ?? "" }
            }
        ]
    }

    func navigate(to rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetURL: URL?
        if trimmed.contains("://") {
            targetURL = URL(string: trimmed)
        } else if trimmed.contains(".") && !trimmed.contains(" ") {
            targetURL = URL(string: "https://\(trimmed)")
        } else if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            targetURL = URL(string: "https://duckduckgo.com/?q=\(encoded)")
        } else {
            targetURL = nil
        }

        if let targetURL {
            webView?.load(URLRequest(url: targetURL))
        }
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reloadOrStop() {
        if isLoading {
            webView?.stopLoading()
        } else {
            webView?.reload()
        }
    }

    /// Captures matching WKHTTPCookieStore cookies + User-Agent + current page Referer and triggers AddDownloadSheet.
    func captureAndPresentDownload(url: URL, suggestedFilename: String? = nil) {
        let referer = webView?.url?.absoluteString
        let customUA = webView?.customUserAgent
        let cookieStore = webView?.configuration.websiteDataStore.httpCookieStore

        let finish: @MainActor (String?, String?) -> Void = { [weak self] cookieHeader, ua in
            self?.interceptedDownload = InterceptedDownloadRequest(
                url: url,
                filename: suggestedFilename,
                referer: referer,
                cookies: cookieHeader,
                userAgent: ua
            )
        }

        guard let cookieStore else {
            finish(nil, customUA)
            return
        }

        cookieStore.getAllCookies { [weak self] allCookies in
            let host = url.host?.lowercased() ?? ""
            let matched = allCookies.filter { cookie in
                let domain = cookie.domain.lowercased()
                let domainOK = domain.hasPrefix(".")
                    ? (host == String(domain.dropFirst()) || host.hasSuffix(domain))
                    : (host == domain)
                let pathOK = url.path.isEmpty || url.path.hasPrefix(cookie.path)
                return domainOK && pathOK
            }
            let cookieHeader = matched.isEmpty
                ? nil
                : matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

            Task { @MainActor in
                if let wv = self?.webView {
                    wv.evaluateJavaScript("navigator.userAgent") { result, _ in
                        Task { @MainActor in
                            let ua = (result as? String) ?? customUA
                            finish(cookieHeader, ua)
                        }
                    }
                } else {
                    finish(cookieHeader, customUA)
                }
            }
        }
    }
}

struct LotusWebViewRepresentable: UIViewRepresentable {
    @ObservedObject var controller: BrowserController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        controller.attach(webView: webView)

        if let initial = URL(string: controller.urlString) {
            webView.load(URLRequest(url: initial))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let controller: BrowserController

        init(controller: BrowserController) {
            self.controller = controller
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.shouldPerformDownload, let url = navigationAction.request.url {
                Task { @MainActor in
                    self.controller.captureAndPresentDownload(url: url)
                }
                decisionHandler(.cancel)
                return
            }

            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                let ext = url.pathExtension.lowercased()
                if BrowserController.downloadableExtensions.contains(ext) {
                    Task { @MainActor in
                        self.controller.captureAndPresentDownload(url: url)
                    }
                    decisionHandler(.cancel)
                    return
                }
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            guard let url = navigationResponse.response.url else {
                decisionHandler(.allow)
                return
            }

            let http = navigationResponse.response as? HTTPURLResponse
            let disposition = http?.value(forHTTPHeaderField: "Content-Disposition")
            let isAttachment = disposition?.lowercased().contains("attachment") == true
            let suggestedName = HTTPHeaderParser.parseContentDispositionFilename(disposition)
                ?? navigationResponse.response.suggestedFilename

            if !navigationResponse.canShowMIMEType || isAttachment {
                Task { @MainActor in
                    self.controller.captureAndPresentDownload(url: url, suggestedFilename: suggestedName)
                }
                decisionHandler(.cancel)
                return
            }

            decisionHandler(.allow)
        }
    }
}

struct BrowserView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var controller = BrowserController()
    @FocusState private var addressFocused: Bool

    var body: some View {
        let s = appState.strings
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField(s.t("Enter URL or search", "输入网址或搜索"), text: $controller.urlString)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .focused($addressFocused)
                        .onSubmit {
                            addressFocused = false
                            controller.navigate(to: controller.urlString)
                        }

                    Button {
                        if let current = controller.webView?.url {
                            controller.captureAndPresentDownload(url: current)
                        }
                    } label: {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                    }
                    .disabled(controller.webView?.url == nil)
                    .accessibilityLabel(s.t("Download Current URL", "下载当前链接"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                if controller.isLoading {
                    ProgressView(value: controller.estimatedProgress)
                        .progressViewStyle(.linear)
                        .frame(height: 2)
                }

                LotusWebViewRepresentable(controller: controller)
                    .ignoresSafeArea(.container, edges: .bottom)

                Divider()

                HStack {
                    Button { controller.goBack() } label: {
                        Image(systemName: "chevron.backward")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!controller.canGoBack)

                    Button { controller.goForward() } label: {
                        Image(systemName: "chevron.forward")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!controller.canGoForward)

                    Button { controller.reloadOrStop() } label: {
                        Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }

                    Button {
                        if let current = controller.webView?.url {
                            controller.captureAndPresentDownload(url: current)
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(controller.webView?.url == nil)
                }
                .padding(.vertical, 10)
                .background(.bar)
            }
            .navigationTitle(s.tabBrowser)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $controller.interceptedDownload) { item in
                AddDownloadSheet(
                    prefilledURL: item.url.absoluteString,
                    prefilledReferer: item.referer,
                    prefilledCookies: item.cookies,
                    prefilledUserAgent: item.userAgent,
                    prefilledFilename: item.filename
                )
            }
        }
    }
}
