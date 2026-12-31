import SwiftUI
import WebKit

// A local WebKit surface for test pages. Never dispatch a navigation to
// Launch Services, or share the user's default Safari cookie store.
@MainActor
final class BrowserSession: NSObject, ObservableObject, WKNavigationDelegate {
    let web: WKWebView
    @Published var address = ""
    @Published var message = ""
    @Published var started = false
    @Published var back = false
    @Published var forward = false

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
    }

    static func allowed(_ url: URL?) -> Bool {
        guard let url, let host = url.host, !host.isEmpty,
              let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" || scheme == "http"
    }

    func go() {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let local = ["localhost", "127.0.0.1", "[::1]"].contains { raw == $0 || raw.hasPrefix($0 + ":") }
        let target = raw.contains("://") ? raw : (local ? "http://" : "https://") + raw
        guard let url = URL(string: target), Self.allowed(url) else {
            message = "Enter an HTTP or HTTPS address."
            return
        }
        message = ""
        started = true
        web.load(URLRequest(url: url))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard Self.allowed(action.request.url), action.targetFrame != nil, !action.shouldPerformDownload else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        address = web.url?.absoluteString ?? address
        back = web.canGoBack
        forward = web.canGoForward
        message = ""
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { message = error.localizedDescription }
    }
}

struct SessionBrowser: View {
    @StateObject private var session = BrowserSession()
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { session.web.goBack() } label: { Image(systemName: "chevron.left") }.disabled(!session.back)
                Button { session.web.goForward() } label: { Image(systemName: "chevron.right") }.disabled(!session.forward)
                TextField("Address", text: $session.address)
                    .textFieldStyle(.roundedBorder).onSubmit(session.go).focused($editing)
                Button("Go", action: session.go)
                Button { session.web.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(!session.started)
            }.padding(10)
            Divider()
            if !session.message.isEmpty { Text(session.message).foregroundStyle(.red).padding(8) }
            if session.started {
                Page(web: session.web)
            } else {
                ContentUnavailableView("Open a test page", systemImage: "globe",
                    description: Text("Enter a URL or localhost port. Closing this browser discards its website data."))
            }
        }.onAppear { editing = true }
    }

    private struct Page: NSViewRepresentable {
        let web: WKWebView
        func makeNSView(context: Context) -> WKWebView { web }
        func updateNSView(_ view: WKWebView, context: Context) {}
        static func dismantleNSView(_ view: WKWebView, coordinator: ()) { view.stopLoading() }
    }
}
