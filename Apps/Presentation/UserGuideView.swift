import SwiftUI
import WebKit

struct UserGuideView: View {
    let session: UserGuideSession

    var body: some View {
        if let page = session.page {
            GuideWebView(session: session, page: page)
        } else {
            ContentUnavailableView(
                "无法打开使用指南", systemImage: "book.closed",
                description: Text("应用缺少指南文件，请重新安装后再试。")
            )
        }
    }
}

/// The window keeps its place in the guide when the user switches back to a backup.
@MainActor
final class UserGuideSession: NSObject, WKNavigationDelegate, WKUIDelegate {
    fileprivate let page = Bundle.main.url(forResource: "user-guide", withExtension: "html", subdirectory: "UserGuide")
    private var reader: WKWebView?
    private var openURL: OpenURLAction?

    fileprivate func webView(for page: URL, openURL: OpenURLAction) -> WKWebView {
        self.openURL = openURL
        if let reader { return reader }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        #if os(macOS)
        view.allowsMagnification = true
        #endif
        view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        reader = view
        return view
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        // A new-window link is handled once by the UI delegate below.
        if navigationAction.targetFrame == nil { return .allow }
        return handleNavigation(navigationAction) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if handleNavigation(navigationAction), let url = navigationAction.request.url, let page {
            webView.loadFileURL(url, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        return nil
    }

    private func handleNavigation(_ action: WKNavigationAction) -> Bool {
        guard let url = action.request.url else { return false }
        if url.isFileURL, let page {
            let directory = page.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            return url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: directory.pathComponents)
        }
        if action.navigationType == .linkActivated, url.scheme == "https" {
            openURL?(url)
        }
        return false
    }
}

@MainActor
private struct GuideWebView {
    let session: UserGuideSession
    let page: URL
    @Environment(\.openURL) fileprivate var openURL
}

#if os(macOS)
extension GuideWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { session.webView(for: page, openURL: openURL) }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
extension GuideWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { session.webView(for: page, openURL: openURL) }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
