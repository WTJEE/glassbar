import AppKit
import ApplicationServices

// MARK: - Accessibility helpers

/// Moving windows, reading the selected text and pressing ⌘V in other apps all need this permission.
@MainActor
func canControlApps() -> Bool {
    if AXIsProcessTrusted() { return true }
    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    return false
}

private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

private func element(_ value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

func selectedTextDirectly() -> String? {
    guard let app = NSWorkspace.shared.frontmostApplication,
          let focused = element(attribute(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute))
    else { return nil }
    let text = attribute(focused, kAXSelectedTextAttribute) as? String
    return text?.isEmpty == false ? text : nil
}

// MARK: - Window tiling

@MainActor
enum Tiling {
    enum Place { case left, right, full, back, topLeft, topRight, bottomLeft, bottomRight }

    private static var last: (window: AXUIElement, place: Place, step: Int)?
    private static var original: (window: AXUIElement, frame: CGRect)?

    /// Returns false when there is nothing to move.
    static func move(_ place: Place) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1)
        guard let window = element(attribute(root, kAXFocusedWindowAttribute)), let now = frame(window) else { return false }

        // Accessibility counts from the top left of the first screen, AppKit from its bottom left.
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let center = CGPoint(x: now.midX, y: top - now.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main else { return false }
        let v = screen.visibleFrame
        let area = CGRect(x: v.minX, y: top - v.maxY, width: v.width, height: v.height)

        // The same shortcut again goes 1/2, 2/3, 1/3.
        let same = last.map { CFEqual($0.window, window) && $0.place == place } ?? false
        let step = same ? (last!.step + 1) % 3 : 0
        let part = area.width * [1 / 2, 2 / 3, 1 / 3][step]
        if original.map({ !CFEqual($0.window, window) }) ?? true { original = (window, now) }

        let half = CGSize(width: area.width / 2, height: area.height / 2)
        var goal: CGRect
        switch place {
        case .left: goal = CGRect(x: area.minX, y: area.minY, width: part, height: area.height)
        case .right: goal = CGRect(x: area.maxX - part, y: area.minY, width: part, height: area.height)
        case .full: goal = area
        case .topLeft: goal = CGRect(origin: area.origin, size: half)
        case .topRight: goal = CGRect(origin: CGPoint(x: area.midX, y: area.minY), size: half)
        case .bottomLeft: goal = CGRect(origin: CGPoint(x: area.minX, y: area.midY), size: half)
        case .bottomRight: goal = CGRect(origin: CGPoint(x: area.midX, y: area.midY), size: half)
        case .back: goal = original!.frame
        }
        goal = goal.integral
        set(window, goal)
        // Some apps refuse to grow before they have moved, or snap to their own sizes.
        if let got = frame(window), got != goal { set(window, goal) }
        last = (window, place, step)
        if place == .back { original = nil; last = nil }
        return true
    }

    private static func frame(_ window: AXUIElement) -> CGRect? {
        guard let p = attribute(window, kAXPositionAttribute), let s = attribute(window, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &point)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    private static func set(_ window: AXUIElement, _ frame: CGRect) {
        var point = frame.origin, size = frame.size
        if let value = AXValueCreate(.cgPoint, &point) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) }
        if let value = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) }
    }
}

// MARK: - Hiding other apps' menu bar icons

struct BarApp: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: NSImage?
    /// macOS 27 hides these whenever anything is hidden, whatever is asked: they run outside /Applications.
    let alwaysHidden: Bool
}

/// macOS 27 draws the whole menu bar itself and hides icons per app, from a list of the ones to keep.
@MainActor
final class Hider: ObservableObject {
    @Published private(set) var apps: [BarApp] = []
    @Published private(set) var chosen: Set<String>
    @Published private(set) var on = false
    @Published private(set) var failed = false

    static let available = MenuBarHidingAvailable()
    private var hold: Any?
    private var request = 0
    private var paused = false
    private var observer: NSObjectProtocol?
    private var clicks: Any?

    init() { chosen = Set(UserDefaults.standard.stringArray(forKey: "hiddenIcons") ?? []) }

    func start() {
        if UserDefaults.standard.bool(forKey: "hidingIcons"), !chosen.isEmpty { set(true) }
    }

    func toggle(_ app: String) {
        if chosen.remove(app) == nil { chosen.insert(app) }
        UserDefaults.standard.set(chosen.sorted(), forKey: "hiddenIcons")
        set(!chosen.isEmpty)
    }

    func set(_ wanted: Bool) {
        on = wanted && !chosen.isEmpty
        paused = false
        UserDefaults.standard.set(on, forKey: "hidingIcons")
        apply()
        if on, observer == nil {
            // An app that starts now is not on the list of icons to keep yet.
            observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
            clicks = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                MainActor.assumeIsolated { self?.clicked(NSEvent.mouseLocation) }
            }
        } else if !on {
            if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
            if let clicks { NSEvent.removeMonitor(clicks) }
            observer = nil
            clicks = nil
        }
    }

    private func apply() {
        request += 1
        let number = request
        guard on, !paused else { return release() }
        let keep = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
            + [Bundle.main.bundleIdentifier ?? ""]).subtracting(chosen)
        MenuBarHidingBegin((0..<64).map { NSNumber(value: $0) }, keep.sorted()) { [weak self] new in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard number == self.request else { if let new { MenuBarHidingEnd(new) }; return }
                self.failed = new == nil
                let old = self.hold
                self.hold = new
                if let old { MenuBarHidingEnd(old) }
                if new == nil { self.on = false }
            }
        }
    }

    private func release() {
        if let hold { MenuBarHidingEnd(hold) }
        hold = nil
    }

    /// While icons are hidden macOS ignores clicks on the clock, so Notification Center would not open.
    /// Show everything, repeat the click, and hide again after the next click somewhere else.
    private func clicked(_ point: NSPoint) {
        if paused {
            request += 1
            let number = request
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard number == self.request, self.on else { return }
                self.paused = false
                self.apply()
            }
            return
        }
        guard hold != nil, AXIsProcessTrusted(),
              let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }),
              point.y > screen.visibleFrame.maxY, point.x > screen.frame.maxX - 125 else { return }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let place = CGPoint(x: point.x, y: top - point.y)
        request += 1
        release()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: place, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            // Our own click must not count as the next one.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.paused = true }
        }
    }

    /// Apps that have an icon, when Accessibility lets us see it; otherwise every app that might.
    func refresh() {
        let trusted = AXIsProcessTrusted()
        var found: [BarApp] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier, let path = app.bundleURL?.path, id != Bundle.main.bundleIdentifier,
                  app.activationPolicy != .prohibited, !id.hasPrefix("com.apple."), !path.contains(".app/"),
                  !found.contains(where: { $0.id == id }) else { continue }
            if trusted, !chosen.contains(id) {
                let root = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(root, 0.15)
                guard let bar = element(attribute(root, "AXExtrasMenuBar")),
                      (attribute(bar, kAXChildrenAttribute) as? [AXUIElement])?.isEmpty == false else { continue }
            }
            found.append(BarApp(id: id, name: app.localizedName ?? id, icon: app.icon,
                                alwaysHidden: !path.hasPrefix("/Applications/") && !path.hasPrefix("/System/Applications/")))
        }
        found.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if found != apps { apps = found }
    }
}

/// What Xera sees: the Discord conversation, the window you work in, or the whole screen, as text.
@MainActor
enum ScreenReader {
    private static func words(_ text: String) -> Set<String> { Set(Understanding.plain(text).split { !$0.isLetter }.map(String.init)) }

    /// Whether a question is about something on the screen.
    static func needed(_ text: String) -> Bool {
        let said = words(text), plain = Understanding.plain(text)
        let always: Set<String> = ["ekran", "ekranie", "ekranu", "widzisz", "widac", "dzieje", "napisal", "napisala", "napisali", "pisze", "wiadomosc", "wiadomosci",
                                   "czat", "czacie", "chat", "discord", "discorda", "discordzie", "okno", "oknie", "okienku", "przeczytaj", "screen", "message", "wrote",
                                   "blad", "bledzie", "bledu", "error", "komunikat", "kod", "kodzie", "strona", "stronie", "artykul", "tabelka", "wykres", "zadanie", "zadaniu"]
        if !said.isDisjoint(with: always) { return true }
        // "Wytłumacz mi to", "co to znaczy", "pomóż mi z tym": pointing at something without naming it.
        let pointing: Set<String> = ["to", "tym", "tego", "tu", "tutaj", "ten", "ta", "tej", "this", "here", "it"]
        let asking = ["wytlumacz", "wyjasnij", "przetlumacz", "pomoz", "popraw", "sprawdz", "streszcz", "co sadzisz", "o co chodzi", "co znaczy", "co to", "jak to",
                      "czemu to", "dlaczego to", "explain", "translate", "what does", "help me"]
        return !said.isDisjoint(with: pointing) && asking.contains { plain.contains($0) }
    }

    static func read(for text: String, stepInFront: Bool = true) async -> String? {
        let plain = Understanding.plain(text), front = NSWorkspace.shared.frontmostApplication
        let aboutChat = ["napisal", "odpisal", "wiadomosc", "czat", "mu ", "jej "].contains { plain.contains($0) }
        if Discord.isRunning, AXIsProcessTrusted(), plain.contains("discord") || front?.bundleIdentifier == "com.hnc.Discord" || aboutChat && !plain.contains("ekran"),
           let chat = try? await Discord.read(stepInFront: stepInFront) {
            return "Discord, rozmowa „\(chat.place)”:\n\(chat.text)"
        }
        guard CGPreflightScreenCaptureAccess() else { return nil }
        // "Co się dzieje na ekranie" means all of it; otherwise the window you work in.
        if ["ekran", "dzieje", "screen"].contains(where: { plain.contains($0) }) || front == nil || front?.processIdentifier == getpid() {
            return (try? await readDisplay()).map { "Cały ekran:\n\($0)" }
        }
        guard let front, let text = try? await readWindow(of: front) else { return (try? await readDisplay()).map { "Cały ekran:\n\($0)" } }
        return "Okno \(front.localizedName ?? "aplikacji"):\n\(text)"
    }

    /// The main display, read like a page.
    private static func readDisplay() async throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("toolbox-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-m", file.path]
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch { done.resume(throwing: error) }
        }
        guard let image = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw Problem("Could not read the screen") }
        return try recognizeText(image)
    }
}

/// Presses the red or yellow button of the app's current window, so the app may still ask about unsaved work.
@MainActor
func pressWindowButton(of app: NSRunningApplication, _ button: String) -> Bool {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
        var window: CFTypeRef?, control: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, name as CFString, &window) == .success, let window,
              AXUIElementCopyAttributeValue(window as! AXUIElement, button as CFString, &control) == .success, let control else { continue }
        if AXUIElementPerformAction(control as! AXUIElement, kAXPressAction as CFString) == .success { return true }
    }
    return false
}
