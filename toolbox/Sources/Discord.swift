import AppKit
import ApplicationServices

/// Reads and answers the conversation open in Discord through Accessibility, while you work in another window.
/// Every step is checked by reading it back, and nothing is sent unless `send` is called.
enum Discord {
    struct Chat {
        let place: String           // the window title: which conversation this is
        let text: String
    }

    /// What the last failed look saw, for checks.
    nonisolated(unsafe) static var debug = ""
    private static let identifier = "com.hnc.Discord"
    private static var app: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first { $0.activationPolicy == .regular }
    }

    static var isRunning: Bool { app != nil }

    private static func value<T>(_ element: AXUIElement, _ name: String) -> T? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result as? T
    }

    private struct Found {
        var messages: [AXUIElement] = []
        var box: AXUIElement?
        var title = ""
        var seen = 0
    }

    /// A window in full screen or on another desktop is missing from the list, but is still the main one.
    private static func windows(_ root: AXUIElement) -> [AXUIElement] {
        (value(root, kAXWindowsAttribute) ?? []) + [kAXMainWindowAttribute, kAXFocusedWindowAttribute].compactMap { value(root, $0) }
    }

    /// Older versions know the first name, newer ones the one screen readers use.
    private static func tree(_ pid: pid_t, on: Bool) {
        let root = AXUIElementCreateApplication(pid)
        if AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, on as CFBoolean) != .success {
            AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, on as CFBoolean)
        }
    }

    /// Chromium builds its accessibility tree only when asked, so the first look may come too early.
    private static func look(_ other: pid_t? = nil, stepInFront: Bool = true) async throws -> (pid_t, Found) {
        guard let pid = other ?? app?.processIdentifier else { throw Problem("Discord is not running") }
        guard AXIsProcessTrusted() else { throw Problem("Allow Accessibility for Toolbox first") }
        return try await Task.detached {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 2)
            tree(pid, on: true)
            var last = ""
            var previous: NSRunningApplication?
            defer { if let previous { Task { @MainActor in previous.activate() } } }
            for step in 0..<22 {
                // On another desktop Discord shows nothing until it has been looked at once.
                if step == 6 { guard stepInFront else { break }; previous = try await Discord.stepInFront(pid) }
                var found = Found()
                let windows = windows(root)
                for window in windows where found.box == nil || found.messages.isEmpty {
                    found = Found()
                    found.title = value(window, kAXTitleAttribute) ?? ""
                    walk(window, &found, 0)
                }
                if found.box != nil, !found.messages.isEmpty { return (pid, found) }
                last = "windows \(windows.count), elements \(found.seen), messages \(found.messages.count), box \(found.box != nil)"
                try await Task.sleep(for: .milliseconds(200))
            }
            debug = last
            tree(pid, on: false)
            throw Problem("Open a conversation in Discord first")
        }.value
    }

    private static func walk(_ element: AXUIElement, _ found: inout Found, _ depth: Int) {
        guard depth < 60, found.seen < 12000 else { return }
        found.seen += 1
        let role: String = value(element, kAXRoleAttribute) ?? ""
        if role == kAXTextAreaRole { found.box = element; return }       // the message box comes after the search field
        if value(element, kAXSubroleAttribute) == "AXDocumentArticle" { found.messages.append(element); return }
        let children: [AXUIElement] = value(element, kAXChildrenAttribute) ?? []
        for child in children { walk(child, &found, depth + 1) }
    }

    private static func words(_ element: AXUIElement, _ depth: Int = 0) -> [String] {
        if value(element, kAXRoleAttribute) == kAXStaticTextRole { return [value(element, kAXValueAttribute) ?? ""] }
        guard depth < 25 else { return [] }
        return (value(element, kAXChildrenAttribute) as [AXUIElement]? ?? []).flatMap { words($0, depth + 1) }
    }

    private static func content(_ box: AXUIElement) -> String {
        (value(box, kAXValueAttribute) as String? ?? "").replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Discord builds a costly tree while this is on.
    private static func done(_ pid: pid_t) {
        tree(pid, on: false)
    }

    /// Brings Discord forward, but never under somebody's typing. Returns the app to go back to.
    @MainActor
    private static func stepInFront(_ pid: pid_t) async throws -> NSRunningApplication? {
        for _ in 0..<40 where CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < 1.2 { try await Task.sleep(for: .milliseconds(150)) }
        guard CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) >= 1.2 else { throw Problem("You are typing, so I left Discord alone. Try again") }
        let previous = NSWorkspace.shared.frontmostApplication
        guard previous?.processIdentifier != pid else { return nil }
        NSRunningApplication(processIdentifier: pid)?.activate()
        for _ in 0..<30 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { try await Task.sleep(for: .milliseconds(50)) }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw Problem("Could not reach Discord") }
        return previous
    }

    static func read(stepInFront: Bool = true) async throws -> Chat {
        let (pid, found) = try await look(stepInFront: stepInFront)
        defer { done(pid) }
        let text = await Task.detached { found.messages.suffix(14).map { words($0).joined(separator: " ") }.joined(separator: "\n") }.value
        return Chat(place: found.title, text: text)
    }

    /// For checks: what was found, without any of the words.
    static func describe() async throws -> String {
        let (pid, found) = try await look()
        defer { done(pid) }
        return "elements \(found.seen), messages \(found.messages.count), message box \(found.box != nil), letters in the last message \(found.messages.last.map { words($0).joined().count } ?? 0)"
    }

    /// For checks on a page of our own.
    @MainActor
    static func probe(_ pid: pid_t, _ text: String) async -> String {
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "", start = Date()
        do {
            let (_, found) = try await look(pid)
            guard let box = found.box else { return "no box" }
            let inFront = try await deliver(text, box, pid)
            let title: String = windows(AXUIElementCreateApplication(pid)).first.flatMap { value($0, kAXTitleAttribute) } ?? ""
            return "\(title), came to the front: \(inFront), \(front) -> \(NSWorkspace.shared.frontmostApplication?.localizedName ?? ""), " + String(format: "%.2f s", Date().timeIntervalSince(start))
        } catch { return "failed: \(error.localizedDescription) \(debug)" }
    }

    /// Types the text into the message box of that same conversation and sends it.
    @MainActor
    static func send(_ text: String, to place: String) async throws {
        let (pid, found) = try await look()
        defer { done(pid) }
        guard let box = found.box else { throw Problem("No message box") }
        guard found.title == place else { throw Problem("Discord shows another conversation now, so I did not send it") }
        // An empty box reports its placeholder or nothing; anything you started writing must survive.
        let before = content(box)
        let hint: String = value(box, kAXPlaceholderValueAttribute) ?? value(box, kAXDescriptionAttribute) ?? ""
        guard before.isEmpty || before == hint.trimmingCharacters(in: .whitespacesAndNewlines) else { throw Problem("There is already text in the Discord message box") }

        try await deliver(text, box, pid)
    }

    /// Letters and Return go straight to the app, so it may stay behind other windows. Longer pieces arrive only in the front one.
    /// Returns whether it had to step in front after all.
    @MainActor @discardableResult
    private static func deliver(_ text: String, _ box: AXUIElement, _ pid: pid_t) async throws -> Bool {
        // A line break would send half of the message.
        let text = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let before = content(box)
        func wait(_ rounds: Int, _ ready: () -> Bool) async -> Bool {
            for _ in 0..<rounds {
                if ready() { return true }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return false
        }
        func type() async {
            AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            for letter in text {
                key(0, String(letter), pid)
                try? await Task.sleep(for: .milliseconds(3))
            }
        }
        await type()
        var previous: NSRunningApplication?, inFront = false
        defer { previous?.activate() }
        if !(await wait(25) { same(content(box), text) }) {
            guard content(box).isEmpty || content(box) == before else { throw Problem("Discord took only part of the text, check the message box") }
            previous = try await stepInFront(pid)
            inFront = true
            await type()
            guard await wait(25, { same(content(box), text) }) else { throw Problem("Discord did not take the text") }
        }
        key(36, nil, pid)
        if await wait(30, { !same(content(box), text) }) { return inFront }
        throw Problem("The text is in the message box but may not be sent, please check")
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        func plain(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        return plain(a) == plain(b)
    }

    private static func key(_ code: CGKeyCode, _ text: String?, _ pid: pid_t) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            event.flags = []
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.postToPid(pid)
        }
    }
}
