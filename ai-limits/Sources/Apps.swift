import os
import AppKit

/// One account of a desktop app. Each extra account has its own data folder, so switching means
/// reopening the app on another folder. Logins are never copied or moved between folders.
struct Profile: Codable, Identifiable, Equatable {
    var id: String            // empty for the folder the app uses by default
    var name: String
}

enum DesktopApp: String, CaseIterable {
    case chatGPT, claude

    var title: String { self == .claude ? "Claude" : "ChatGPT" }
    var bundleID: String { self == .claude ? "com.anthropic.claudefordesktop" : "com.openai.codex" }
    var defaultsKey: String { self == .claude ? "profiles" : "chatgptProfiles" }
    var root: String { NSHomeDirectory() + (self == .claude ? "/.claude-profiles" : "/.chatgpt-profiles") }

    var url: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }
    var running: [NSRunningApplication] { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) }

    func folder(_ profile: Profile) -> String { root + "/" + profile.id }

    func userData(_ profile: Profile) -> String? {
        if profile.id.isEmpty { return nil }
        return self == .claude ? folder(profile) : folder(profile) + "/app"
    }

    /// Claude keeps its encrypted login under "oauth:…" in config.json. Only the key names are looked at.
    func isSignedOut(_ profile: Profile) -> Bool {
        guard self == .claude, let data = userData(profile) else { return false }
        let config = json(FileManager.default.contents(atPath: data + "/config.json")) ?? [:]
        return !config.keys.contains { $0.hasPrefix("oauth:") }
    }

    func codexHome(_ profile: Profile) -> String {
        profile.id.isEmpty ? NSHomeDirectory() + "/.codex" : folder(profile) + "/codex-home"
    }

    /// Arguments for /usr/bin/open. ChatGPT needs the same pair of variables it uses for its own extra windows.
    func openArguments(_ profile: Profile, app: URL) -> [String] {
        guard let data = userData(profile) else { return ["-n", app.path] }
        let environment = self == .chatGPT
            ? ["--env", "CODEX_HOME=" + codexHome(profile), "--env", "CODEX_ELECTRON_USER_DATA_PATH=" + data]
            : []
        return ["-n"] + environment + [app.path, "--args", "--user-data-dir=" + data]
    }

    /// Creates the folders of a new profile, carrying settings (not logins) over from the main one.
    func prepare(_ profile: Profile) throws {
        let files = FileManager.default
        let private700: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        let (folders, source, target): ([String], String, String) = self == .claude
            ? ([folder(profile)],
               NSHomeDirectory() + "/Library/Application Support/Claude/claude_desktop_config.json",
               folder(profile) + "/claude_desktop_config.json")
            : ([userData(profile)!, codexHome(profile)],
               NSHomeDirectory() + "/.codex/config.toml",
               codexHome(profile) + "/config.toml")
        for path in folders {
            try files.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: private700)
        }
        if files.fileExists(atPath: source) { try files.copyItem(atPath: source, toPath: target) }
    }
}

/// Running copies of a desktop app, each with its command line.
private func instances(of app: DesktopApp) -> [(app: NSRunningApplication, command: String)] {
    let running = app.running
    guard !running.isEmpty else { return [] }
    let process = Process(), out = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-ww", "-o", "pid=,command=", "-p", running.map { String($0.processIdentifier) }.joined(separator: ",")]
    process.standardOutput = out
    guard (try? process.run()) != nil else { return [] }
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()

    var commands: [pid_t: String] = [:]
    for line in text.split(separator: "\n") {
        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        if parts.count == 2, let pid = pid_t(parts[0]) { commands[pid] = String(parts[1]) }
    }
    return running.compactMap { one in commands[one.processIdentifier].map { (one, $0) } }
}

/// Steps of a switch, numbers and names only. Read with: log show --predicate 'subsystem == "local.ailimity"'
let switchLog = Logger(subsystem: "local.ailimity", category: "switch")

/// True while Claude's (or ChatGPT's) updater is replacing the app, which it does right after the app quits.
private func updaterRunning() -> Bool {
    var pids = [pid_t](repeating: 0, count: 8192)
    let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    for pid in pids.prefix(max(0, count)) where pid > 0 {
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
        if String(cString: buffer).hasSuffix("/ShipIt") { return true }
    }
    return false
}

// MARK: - State

@MainActor
final class Store: ObservableObject {
    @Published var profiles: [DesktopApp: [Profile]] = [:]
    @Published var open: [DesktopApp: Set<String>] = [:]     // profiles with a running window
    @Published var signedOut: Set<String> = []                // keys of open profiles waiting for a login
    @Published var usage: [String: Usage] = [:]
    @Published var errors: [String: String] = [:]
    @Published var switching: DesktopApp?
    @Published var notice: String?
    @Published var updated: Date?
    @Published var busy = false
    @Published var showUsed = UserDefaults.standard.bool(forKey: "showUsed") {
        didSet { UserDefaults.standard.set(showUsed, forKey: "showUsed"); changed() }
    }

    let web = ClaudeWeb()
    var changed: () -> Void = {}
    private let live: Bool

    init(live: Bool = true) {
        self.live = live
        for app in DesktopApp.allCases {
            let saved = live ? UserDefaults.standard.data(forKey: app.defaultsKey)
                .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } : nil
            profiles[app] = saved ?? [Profile(id: "", name: "Main")]
        }
        // Name given by an earlier, Polish version.
        if profiles[.claude]?.first?.name == "Główne konto" { profiles[.claude]?[0].name = "Main" }
        if live { detect() }
    }

    func key(_ app: DesktopApp, _ profile: Profile) -> String { app.rawValue + "/" + profile.id }

    /// The profile whose limits go in the menu bar.
    func current(_ app: DesktopApp) -> Usage? { usage[app.rawValue + "/" + (open[app]?.sorted().first ?? "")] }

    private func save(_ app: DesktopApp) {
        guard live else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(profiles[app]), forKey: app.defaultsKey)
    }

    /// The profile a running copy was started with.
    private func profileID(_ app: DesktopApp, _ command: String) -> String? {
        guard command.contains("--user-data-dir=") else { return "" }
        return profiles[app]?.first { p in
            app.userData(p).map { command.contains("--user-data-dir=" + $0) } ?? false
        }?.id
    }

    func detect() {
        for app in DesktopApp.allCases {
            open[app] = Set(instances(of: app).compactMap { profileID(app, $0.command) })
        }
        signedOut = Set((profiles[.claude] ?? [])
            .filter { open[.claude]?.contains($0.id) == true && DesktopApp.claude.isSignedOut($0) }
            .map { key(.claude, $0) })
    }

    /// Hands the copied email link straight to the open Claude window, skipping the browser.
    func finishSignIn(_ profile: Profile) {
        detect()
        // macOS gives claude:// links to an arbitrary window when several are open.
        guard let url = DesktopApp.claude.url, DesktopApp.claude.running.count == 1,
              open[.claude] == [profile.id] else {
            notice = "Two Claude windows are open, so the link could reach the wrong one. Click “Keep only” first."
            return
        }
        let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link = text.flatMap({ URLComponents(string: $0) }), link.host == "claude.ai",
              link.scheme == "https" || link.scheme == "claude", link.path == "/magic-link",
              link.fragment?.split(separator: ":").count == 2 else {
            notice = "Copy the sign-in link from the Claude email first (right-click the button, Copy Link)."
            return
        }
        var target = link
        target.scheme = "claude"
        notice = nil
        NSWorkspace.shared.open([target.url!], withApplicationAt: url, configuration: .init()) { _, error in
            guard let error else { return }
            Task { @MainActor in self.notice = error.localizedDescription }
        }
    }

    func refresh() {
        guard !busy else { return }
        busy = true
        detect()
        Task {
            for profile in profiles[.chatGPT] ?? [] {
                await load(key(.chatGPT, profile)) { try await chatGPTUsage(home: DesktopApp.chatGPT.codexHome(profile)) }
            }
            for profile in profiles[.claude] ?? [] where web.isConnected(profile) {
                await load(key(.claude, profile)) { try await self.web.usage(profile) }
            }
            updated = Date()
            busy = false
            changed()
        }
    }

    private func load(_ key: String, _ fetch: () async throws -> Usage) async {
        do {
            usage[key] = try await fetch()
            errors[key] = nil
        } catch {
            errors[key] = error.localizedDescription
        }
        changed()
    }

    func connectClaude(_ profile: Profile) {
        web.signIn(profile) { [weak self] in self?.refresh() }
    }

    // MARK: Switching

    func switchTo(_ app: DesktopApp, _ profile: Profile) {
        guard switching == nil else { return }
        guard let url = app.url else {
            notice = "\(app.title) is not installed."
            return
        }
        detect()
        let all = instances(of: app)
        let others = all.filter { profileID(app, $0.command) != profile.id }.map(\.app)
        let target = all.first { profileID(app, $0.command) == profile.id }?.app
        if !others.isEmpty && !confirm("Switch \(app.title) to “\(profile.name)”?",
            "The other \(app.title) window will quit. Replies and tasks in progress there will stop.", button: "Switch") { return }

        switchLog.log("switch \(app.title, privacy: .public) to profile \(profile.id.isEmpty ? "main" : "extra", privacy: .public), \(others.count) window(s) to quit")
        switching = app
        strayWatch?.cancel()
        notice = nil
        announce("Switching \(app.title) to \(profile.name)…")
        others.forEach { _ = $0.terminate() }
        Task {
            // Wait for a clean exit; never force it, the app may be saving.
            for _ in 0..<600 where others.contains(where: { !$0.isTerminated }) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if others.contains(where: { !$0.isTerminated }) {
                switchLog.log("\(app.title, privacy: .public): the old window did not quit")
                notice = "\(app.title) did not quit. Close it and try again."
            } else if let target {
                target.activate()
            } else {
                switchLog.log("\(app.title, privacy: .public): old window quit")
                if app == .claude && ChatSync.isOn {
                    do {
                        let count = try ChatSync.bringUpToDate(profile, from: (profiles[.claude] ?? []).filter { $0.id != profile.id })
                        switchLog.log("chats synced: \(count)")
                    } catch {
                        switchLog.error("chat sync failed: \(error.localizedDescription, privacy: .public)")
                        notice = "Chats were not synced: \(error.localizedDescription)"
                    }
                }
                // Quitting is when an update gets installed; opening the app halfway through that fails.
                try? await Task.sleep(for: .milliseconds(400))
                for _ in 0..<300 where updaterRunning() { try? await Task.sleep(for: .milliseconds(200)) }
                await launch(app, profile, app.url ?? url)
            }
            announce(nil)
            switching = nil
            detect()
            changed()
        }
    }

    private func launch(_ app: DesktopApp, _ profile: Profile, _ url: URL) async {
        // A second try covers an app that was still being replaced by its updater, or died on its first start.
        for attempt in 1...2 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = app.openArguments(profile, app: url)
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch {
                switchLog.error("open failed to run: \(error.localizedDescription, privacy: .public)")
                notice = error.localizedDescription
                return
            }
            for _ in 0..<80 {
                try? await Task.sleep(for: .milliseconds(150))
                if let opened = instances(of: app).first(where: { profileID(app, $0.command) == profile.id }) {
                    switchLog.log("\(app.title, privacy: .public) opened on try \(attempt)")
                    opened.app.activate()
                    watchForStrays(app, profile)
                    return
                }
            }
            switchLog.error("\(app.title, privacy: .public) did not open on try \(attempt), open exit \(process.isRunning ? -1 : process.terminationStatus)")
            for _ in 0..<150 where updaterRunning() { try? await Task.sleep(for: .milliseconds(200)) }
        }
        notice = "\(app.title) did not open. Try again."
    }

    private var strayWatch: Task<Void, Never>?

    /// A Dock click while the app was still quitting brings the default account up next to the chosen
    /// one, which then looks like nothing changed (and can steal the sign-in link). Close such copies.
    private func watchForStrays(_ app: DesktopApp, _ profile: Profile) {
        strayWatch = Task {
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
                let all = instances(of: app)
                guard all.contains(where: { profileID(app, $0.command) == profile.id }) else { return }
                all.filter { profileID(app, $0.command) != profile.id }.forEach { _ = $0.app.terminate() }
            }
            detect()
        }
    }

    private var hud: NSPanel?

    private func announce(_ text: String?) {
        hud?.orderOut(nil)
        hud = nil
        guard let text, let screen = NSScreen.main?.visibleFrame else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 44, height: 44)
        label.frame.origin = NSPoint(x: 22, y: (size.height - label.frame.height) / 2)
        let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
        glass.cornerRadius = size.height / 2
        let content = NSView(frame: glass.bounds)
        content.addSubview(label)
        glass.contentView = content
        let panel = NSPanel(contentRect: NSRect(x: screen.midX - size.width / 2, y: screen.minY + 120,
                                                width: size.width, height: size.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = glass
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.orderFrontRegardless()
        hud = panel
    }

    func add(_ app: DesktopApp) {
        let count = profiles[app]?.count ?? 0
        guard let name = ask("New \(app.title) account", "A name, for example Work", value: "Account \(count + 1)")
        else { return }
        let profile = Profile(id: UUID().uuidString.lowercased(), name: name)
        do { try app.prepare(profile) } catch {
            notice = error.localizedDescription
            return
        }
        profiles[app, default: []].append(profile)
        save(app)
        switchTo(app, profile)      // opens on the sign-in screen
    }

    func rename(_ app: DesktopApp, _ profile: Profile) {
        guard let name = ask("Rename account", "", value: profile.name),
              let i = profiles[app]?.firstIndex(of: profile) else { return }
        profiles[app]?[i].name = name
        save(app)
    }

    func remove(_ app: DesktopApp, _ profile: Profile) {
        detect()
        guard !profile.id.isEmpty, open[app]?.contains(profile.id) != true,
              confirm("Remove “\(profile.name)”?", "Its data folder will go to the Trash.", button: "Remove")
        else { return }
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: app.folder(profile)), resultingItemURL: nil)
            if app == .claude { web.forget(profile) }
            profiles[app]?.removeAll { $0.id == profile.id }
            usage[key(app, profile)] = nil
            save(app)
        } catch {
            notice = error.localizedDescription
        }
    }

    private func confirm(_ title: String, _ text: String, button: String) -> Bool {
        alert(title, text, button: button).runModal() == .alertFirstButtonReturn
    }

    private func ask(_ title: String, _ text: String, value: String) -> String? {
        let dialog = alert(title, text, button: "OK")
        let field = NSTextField(string: value)
        field.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
        dialog.accessoryView = field
        dialog.window.initialFirstResponder = field
        guard dialog.runModal() == .alertFirstButtonReturn else { return nil }
        let result = field.stringValue.trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }

    private func alert(_ title: String, _ text: String, button: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        alert.window.level = .modalPanel + 100      // above our own floating panel
        return alert
    }
}
