import AppKit
import SwiftUI

// MARK: - Floating glass panel

final class PanelState: ObservableObject {
    @Published var shown = false
}

let panelMargin: CGFloat = 30

struct PanelView: View {
    let store: Store
    @ObservedObject var state: PanelState

    var body: some View {
        DashboardView(store: store)
            .fixedSize(horizontal: true, vertical: false)
            .glassEffect(.regular.tint(.black.opacity(0.35)), in: .rect(cornerRadius: 26))
            .scaleEffect(state.shown ? 1 : 0.88, anchor: .top)
            .offset(y: state.shown ? 0 : -8)
            .opacity(state.shown ? 1 : 0)
            .padding(panelMargin)
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

final class Panel: NSPanel {
    var onEscape: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onEscape() }
}

final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = Store()
    private let state = PanelState()
    private var item: NSStatusItem!
    private var panel: Panel!
    private var isOpen = false
    private var outsideClicks: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)

        // Fixed, screen-tall window: the card can grow without the window having to resize.
        panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                      backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.onEscape = { [weak self] in self?.close() }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) {
            [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                if window?.styleMask.contains(.titled) == true && window?.level == .normal { self?.close() }
            }
        }

        NSApp.mainMenu = editMenu()     // without it, ⌘V does nothing in the sign-in window
        store.changed = { [weak self] in self?.render() }
        render()
        store.refresh()
        let timer = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.refresh() }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Kept narrow so it never collides with app menus: only accounts with known limits show up.
    private func render() {
        let attributes: [NSAttributedString.Key: Any] =
            [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.black]
        let parts: [(NSImage, String)] = DesktopApp.allCases.compactMap { app in
            // The tightest limit is the one that matters.
            guard let worst = store.current(app)?.windows.map(\.used).max() else { return nil }
            let value = Int((store.showUsed ? worst : 100 - worst).rounded())
            return (app == .claude ? Mark.claude : Mark.codex, "\(value)%")
        }
        guard !parts.isEmpty else {
            let symbol = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent", accessibilityDescription: "AI Accounts")
            symbol?.isTemplate = true
            item.button?.image = symbol
            return
        }
        let widths = parts.map { ceil(($0.1 as NSString).size(withAttributes: attributes).width) }
        let total = widths.reduce(0) { $0 + 13 + 3 + $1 } + CGFloat(parts.count - 1) * 7
        let image = NSImage(size: NSSize(width: total, height: 22), flipped: false) { _ in
            var x: CGFloat = 0
            for (i, (mark, text)) in parts.enumerated() {
                mark.draw(in: NSRect(x: x, y: 4.5, width: 13, height: 13))
                x += 16
                let size = (text as NSString).size(withAttributes: attributes)
                (text as NSString).draw(at: NSPoint(x: x, y: (22 - size.height) / 2), withAttributes: attributes)
                x += widths[i] + 7
            }
            return true
        }
        image.isTemplate = true
        item.button?.image = image
    }

    @objc private func toggle() {
        if isOpen { close() } else { open() }
    }

    private func open() {
        guard let button = item.button, let anchor = button.window, let screen = anchor.screen else { return }
        isOpen = true
        store.detect()
        let host = FirstClickHostingView(rootView: PanelView(store: store, state: state))
        host.sizingOptions = []
        panel.contentView = host
        let width = 320 + panelMargin * 2
        let visible = screen.visibleFrame
        var x = anchor.frame.midX - width / 2
        x = min(max(x, visible.minX + 8 - panelMargin), visible.maxX - width - 8 + panelMargin)
        let top = anchor.frame.minY - 6 + panelMargin
        panel.setFrame(NSRect(x: x, y: visible.minY, width: width, height: top - visible.minY), display: true)
        panel.makeKeyAndOrderFront(nil)

        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.72)) { self.state.shown = true }
        }
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in MainActor.assumeIsolated { self?.close() }
        }
        if store.updated.map({ Date().timeIntervalSince($0) > 30 }) ?? true { store.refresh() }
    }

    private func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                                     ("Paste", #selector(NSText.paste(_:)), "v"),
                                     ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        let item = NSMenuItem()
        item.submenu = edit
        let menu = NSMenu()
        menu.addItem(item)
        return menu
    }

    private func close() {
        guard isOpen else { return }
        isOpen = false
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        store.notice = nil
        withAnimation(.easeIn(duration: 0.13)) { state.shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            guard !self.isOpen else { return }
            self.panel.orderOut(nil)
            self.panel.contentView = nil        // a hidden SwiftUI view still does all its layout work
        }
    }
}

// MARK: - Snapshot (renders the panel with made-up accounts, for checking the layout)

@MainActor func snapshot(to path: String) {
    let store = Store(live: false)
    let reset = Date().addingTimeInterval(4 * 3600 + 3500)
    let usage = Usage(windows: [Window(name: "Session", used: 12, resets: reset),
                                Window(name: "Weekly", used: 74, resets: reset.addingTimeInterval(4 * 86400))],
                      plan: "Team")
    store.profiles[.chatGPT] = [Profile(id: "", name: "Main"), Profile(id: "w", name: "Work")]
    store.open = [.chatGPT: [""], .claude: [""]]
    store.usage = ["chatGPT/": usage, "chatGPT/w": usage]
    store.updated = Date()
    let renderer = ImageRenderer(content: DashboardView(store: store).background(Color(white: 0.12)))
    renderer.scale = 2
    if let image = renderer.cgImage {
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path))
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    // `--sync-chats <account>` does what a switch does to the chat list. The account must be closed.
    if let flag = CommandLine.arguments.firstIndex(of: "--sync-chats"), CommandLine.arguments.count > flag + 1 {
        let store = Store()
        let all = store.profiles[.claude] ?? []
        guard let target = all.first(where: { $0.name == CommandLine.arguments[flag + 1] }),
              store.open[.claude]?.contains(target.id) != true else {
            print("No such account, or it is open")
            exit(1)
        }
        do {
            print("chats copied:", try ChatSync.bringUpToDate(target, from: all.filter { $0.id != target.id }))
            exit(0)
        } catch {
            print("failed:", error.localizedDescription)
            exit(1)
        }
    }
    // `--status` prints which accounts have a window open. Read only.
    if CommandLine.arguments.contains("--status") {
        let store = Store()
        for one in DesktopApp.allCases {
            let names = (store.profiles[one] ?? []).filter { store.open[one]?.contains($0.id) == true }.map(\.name)
            print("\(one.title): \(names)")
        }
        exit(0)
    }
    if let flag = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > flag + 1 {
        snapshot(to: CommandLine.arguments[flag + 1])
        exit(0)
    }
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
