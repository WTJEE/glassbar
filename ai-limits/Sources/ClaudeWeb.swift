import AppKit
import WebKit

/// The Claude desktop app keeps no readable copy of your limits, so this asks claude.ai from a web view
/// you sign into yourself. Each account has its own cookie store; nothing is read from other apps.
@MainActor
final class ClaudeWeb: NSObject, NSWindowDelegate, WKUIDelegate {
    private var window: NSWindow?
    private var browser: WKWebView?
    private var popups: [WKWebView: NSWindow] = [:]
    private var finished: () -> Void = {}
    private var signingIn: Profile?

    private func storeID(_ profile: Profile) -> UUID {
        UUID(uuidString: profile.id) ?? UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    }

    private func webView(_ profile: Profile, frame: NSRect = .zero) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: storeID(profile))
        return WKWebView(frame: frame, configuration: configuration)
    }

    func isConnected(_ profile: Profile) -> Bool {
        UserDefaults.standard.bool(forKey: "claudeConnected." + profile.id)
    }

    func signIn(_ profile: Profile, done: @escaping () -> Void) {
        window?.close()
        finished = done
        signingIn = profile

        let size = NSRect(x: 0, y: 0, width: 480, height: 680)
        let view = webView(profile, frame: size)
        view.uiDelegate = self
        view.load(URLRequest(url: URL(string: "https://claude.ai/login")!))

        let window = NSWindow(contentRect: size, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Sign in to Claude: \(profile.name) (close when done)"
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let buttons = NSStackView(views: [("Start over", #selector(startOver)), ("Paste sign-in link", #selector(pasteLink))]
            .map { title, action in
                let button = NSButton(title: title, target: self, action: action)
                button.bezelStyle = .toolbar
                return button
            })
        buttons.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 8)
        buttons.frame.size = buttons.fittingSize
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = buttons
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)

        self.window = window
        browser = view
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// The emailed sign-in link would open in the default browser; this opens it here instead.
    @objc private func pasteLink() {
        guard let text = NSPasteboard.general.string(forType: .string),
              let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host == "claude.ai" else { return NSSound.beep() }
        browser?.load(URLRequest(url: url))
    }

    /// Wipes this account's cookies here (nothing else) and shows the sign-in page again.
    @objc private func startOver() {
        guard let browser else { return }
        closePopups()
        browser.configuration.websiteDataStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {
            browser.load(URLRequest(url: URL(string: "https://claude.ai/login")!))
        }
    }

    private func closePopups() {
        let open = popups
        popups = [:]
        open.values.forEach { $0.close() }
    }

    func windowWillClose(_ notification: Notification) {
        let closed = notification.object as? NSWindow
        if closed !== window {      // a popup closed by hand
            popups = popups.filter { $0.value !== closed }
            return
        }
        closePopups()
        window = nil
        if let signingIn {
            UserDefaults.standard.set(true, forKey: "claudeConnected." + signingIn.id)
        }
        signingIn = nil
        browser = nil
        finished()
    }

    // Sign-in popups must be real windows: they report back to the page that opened them,
    // and hang forever if that page is replaced by them.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let size = NSRect(x: 0, y: 0, width: 460, height: 620)
        let popup = WKWebView(frame: size, configuration: configuration)
        popup.uiDelegate = self
        let window = NSWindow(contentRect: size, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Sign in"
        window.contentView = popup
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        popups[popup] = window
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        popups.removeValue(forKey: webView)?.close()
    }

    func forget(_ profile: Profile) {
        UserDefaults.standard.removeObject(forKey: "claudeConnected." + profile.id)
        let id = storeID(profile)
        Task { try? await WKWebsiteDataStore.remove(forIdentifier: id) }
    }

    func usage(_ profile: Profile) async throws -> Usage {
        // Only lives for this one request: an idle web view keeps whole WebKit processes around.
        let view = webView(profile)
        // A small same-origin page is enough to make the calls from.
        view.load(URLRequest(url: URL(string: "https://claude.ai/api/organizations")!))
        for _ in 0..<75 {
            try await Task.sleep(for: .milliseconds(200))
            if !view.isLoading { break }
        }

        let script = """
        const list = await fetch('/api/organizations');
        if (!list.ok) return JSON.stringify({status: list.status});
        const orgs = await list.json();
        const last = (document.cookie.match(/lastActiveOrg=([^;]+)/) || [])[1];
        const org = orgs.find(o => o.uuid === last)
            || orgs.find(o => (o.capabilities || []).includes('chat')) || orgs[0];
        const usage = await fetch(`/api/organizations/${org.uuid}/usage`);
        if (!usage.ok) return JSON.stringify({status: usage.status});
        return JSON.stringify({usage: await usage.json()});
        """
        let result = try? await view.callAsyncJavaScript(script, contentWorld: .defaultClient) as? String
        let body = json(result.map { Data($0.utf8) }) ?? [:]
        guard let object = body["usage"] as? [String: Any] else {
            throw Failure("Not signed in. Click “Sign in for limits”.")
        }
        let usage = claudeUsage(object)
        if usage.windows.isEmpty { throw Failure("No limit data") }
        return usage
    }
}
