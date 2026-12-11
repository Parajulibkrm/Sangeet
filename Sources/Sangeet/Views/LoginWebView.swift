import SwiftUI
import WebKit

struct LoginWebView: NSViewRepresentable {
    var onNavigationToYouTubeMusic: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onNavigationToYouTubeMusic: self.onNavigationToYouTubeMusic)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(LoginPasskeySuppression.makeUserScript())
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = NativeCookieStore.userAgent
        #if DEBUG
            webView.isInspectable = true
        #endif

        if let url = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https%3A%2F%2Fwww.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26app%3Ddesktop%26hl%3Den%26next%3Dhttps%253A%252F%252Fmusic.youtube.com%252F") {
            webView.load(URLRequest(url: url))
        }

        return webView
    }

    func updateNSView(_: WKWebView, context: Context) {
        context.coordinator.onNavigationToYouTubeMusic = self.onNavigationToYouTubeMusic
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        nsView.uiDelegate = nil
        nsView.configuration.userContentController.removeAllScriptMessageHandlers()
        nsView.configuration.userContentController.removeAllUserScripts()
        nsView.loadHTMLString("", baseURL: nil)
        coordinator.onNavigationToYouTubeMusic = nil
        let dataStore = nsView.configuration.websiteDataStore
        Task {
            await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        }
        nsView.removeFromSuperview()
    }

    class Coordinator: NSObject, WKNavigationDelegate {
        var onNavigationToYouTubeMusic: (() -> Void)?
        private var harvestGeneration = 0

        init(onNavigationToYouTubeMusic: (() -> Void)?) {
            self.onNavigationToYouTubeMusic = onNavigationToYouTubeMusic
        }

        func webView(_ webView: WKWebView, didCommit _: WKNavigation!) {
            self.harvestCookiesIfNeeded(from: webView)
        }

        func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
            self.harvestCookiesIfNeeded(from: webView)
        }

        private func harvestCookiesIfNeeded(from webView: WKWebView) {
            guard let url = webView.url, Self.isYouTubeHost(url) else { return }
            self.harvestGeneration += 1
            let generation = self.harvestGeneration
            let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
            Task { @MainActor [weak self] in
                let cookies = await cookieStore.allCookies()
                guard let self, self.harvestGeneration == generation else { return }
                let loginCookies = cookies.filter(AuthCookies.isLoginDomainCookie)
                NativeCookieStore.shared.stageLoginCookies(loginCookies)
                self.onNavigationToYouTubeMusic?()
            }
        }

        private static func isYouTubeHost(_ url: URL) -> Bool {
            guard let host = url.host?.lowercased() else { return false }
            return host == "music.youtube.com" || host == "youtube.com" || host.hasSuffix(".youtube.com")
        }
    }
}

#Preview {
    LoginWebView()
        .frame(width: 500, height: 600)
}
