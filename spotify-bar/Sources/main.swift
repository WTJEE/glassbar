import AppKit
import SwiftUI
import ServiceManagement

// MARK: - Model

struct Track: Equatable {
    var id = ""
    var title = ""
    var artist = ""
    var album = ""
    var duration: Double = 0
    var artworkURL = ""
}

func clock(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    return String(format: "%d:%02d", s / 60, s % 60)
}

// MARK: - Spotify bridge

final class Spotify: ObservableObject {
    @Published var track: Track?
    @Published var position: Double = 0
    @Published var playing = false
    @Published var artwork: NSImage?
    @Published var denied = false

    private let bundleID = "com.spotify.client"
    private var loadedArtwork = ""

    private lazy var query = NSAppleScript(source: """
    tell application id "com.spotify.client"
        if player state is stopped then return {}
        set t to current track
        return {id of t, name of t, artist of t, album of t, duration of t, artwork url of t, player position, (player state is playing)}
    end tell
    """)

    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    func refresh() {
        // Never ask a closed Spotify anything: AppleScript would launch it.
        guard isRunning else { return clear() }
        var error: NSDictionary?
        guard let result = query?.executeAndReturnError(&error), error == nil else {
            denied = (error?[NSAppleScript.errorNumber] as? Int) == -1743
            return clear()
        }
        denied = false
        guard result.numberOfItems == 8 else { return clear() }
        func text(_ i: Int) -> String { result.atIndex(i)?.stringValue ?? "" }

        let new = Track(id: text(1), title: text(2), artist: text(3), album: text(4),
                        duration: (result.atIndex(5)?.doubleValue ?? 0) / 1000,
                        artworkURL: text(6))
        if new != track { track = new }
        position = result.atIndex(7)?.doubleValue ?? 0
        playing = result.atIndex(8)?.booleanValue ?? false
        loadArtwork(new.artworkURL)
    }

    private func clear() {
        track = nil
        artwork = nil
        loadedArtwork = ""
        playing = false
        position = 0
    }

    private func loadArtwork(_ string: String) {
        guard string != loadedArtwork else { return }
        loadedArtwork = string
        artwork = nil
        guard let url = URL(string: string) else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let image = NSImage(data: data) else { return }
            DispatchQueue.main.async {
                if self?.loadedArtwork == string { self?.artwork = image }
            }
        }.resume()
    }

    private func command(_ body: String) {
        guard isRunning else { return }
        NSAppleScript(source: "tell application id \"\(bundleID)\" to \(body)")?.executeAndReturnError(nil)
        refresh()
    }

    func playPause() { command("playpause") }
    func next() { command("next track") }
    func previous() { command("previous track") }
    func seek(_ seconds: Double) { command("set player position to \(Int(seconds))") }

    func open() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }
}

// MARK: - Menu bar rendering

/// Black and white Spotify mark: a solid disc with the three arcs cut out.
func drawLogo(in rect: NSRect) {
    let s = rect.width
    NSColor.black.setFill()
    NSBezierPath(ovalIn: rect).fill()

    let context = NSGraphicsContext.current!
    context.saveGraphicsState()
    context.compositingOperation = .destinationOut
    NSColor.black.setStroke()
    func arc(_ y: CGFloat, _ half: CGFloat, _ lift: CGFloat, _ width: CGFloat) {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: rect.midX - half * s, y: rect.minY + y * s))
        p.curve(to: NSPoint(x: rect.midX + half * s, y: rect.minY + (y - 0.06) * s),
                controlPoint1: NSPoint(x: rect.midX - half * 0.35 * s, y: rect.minY + (y + lift) * s),
                controlPoint2: NSPoint(x: rect.midX + half * 0.35 * s, y: rect.minY + (y + lift - 0.02) * s))
        p.lineWidth = width * s
        p.lineCapStyle = .round
        p.stroke()
    }
    arc(0.66, 0.31, 0.11, 0.105)
    arc(0.48, 0.26, 0.09, 0.088)
    arc(0.32, 0.21, 0.07, 0.072)
    context.restoreGraphicsState()
}

struct MenuBarRenderer {
    static let maxText: CGFloat = 108
    static let titleFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    static let detailFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)

    static func width(_ text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: titleFont]).width)
    }

    /// Title over artist and time. A template image, so macOS tints it to match the menu bar.
    static func image(title: String?, artist: String, time: String) -> NSImage {
        let height: CGFloat = 22
        let logo: CGFloat = 15

        let titleAttributes: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: NSColor.black]
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let detail: [NSAttributedString.Key: Any] =
            [.font: detailFont, .foregroundColor: NSColor.black.withAlphaComponent(0.6), .paragraphStyle: style]

        let name = (title ?? "") as NSString
        let full = width(title ?? "")
        let timeWidth = ceil((time as NSString).size(withAttributes: detail).width)
        let artistWidth = ceil((artist as NSString).size(withAttributes: detail).width)
        let shown = min(maxText, max(full, artistWidth + 6 + timeWidth))
        let total = title == nil ? logo + 4 : logo + 7 + shown + 2

        let image = NSImage(size: NSSize(width: total, height: height), flipped: false) { _ in
            drawLogo(in: NSRect(x: 2, y: (height - logo) / 2, width: logo, height: logo))
            guard title != nil else { return true }
            let x = logo + 8

            (time as NSString).draw(at: NSPoint(x: x + shown - timeWidth, y: 0), withAttributes: detail)
            (artist as NSString).draw(in: NSRect(x: x, y: 0, width: max(0, shown - timeWidth - 6), height: 11),
                                      withAttributes: detail)

            let context = NSGraphicsContext.current!
            context.saveGraphicsState()
            context.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
            NSBezierPath(rect: NSRect(x: x, y: 9, width: shown, height: 13)).addClip()
            name.draw(at: NSPoint(x: x, y: 9.5), withAttributes: titleAttributes)
            if full > shown {
                // Fade out a title that does not fit; the tooltip and panel have all of it.
                context.compositingOperation = .destinationIn
                NSGradient(colorsAndLocations: (.black, 0), (.black, 1 - 16 / shown), (NSColor.black.withAlphaComponent(0), 1))?
                    .draw(in: NSRect(x: x, y: 9, width: shown, height: 13), angle: 0)
            }
            context.cgContext.endTransparencyLayer()
            context.restoreGraphicsState()
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - Popover

struct ControlButton: View {
    let symbol: String
    var size: CGFloat = 16
    var filled = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(filled ? Color.black : Color.white)
                .frame(width: filled ? 46 : 34, height: filled ? 46 : 34)
                .background(Circle().fill(filled ? Color.white : Color.white.opacity(hover ? 0.14 : 0)))
                .scaleEffect(hover ? 1.06 : 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
    }
}

struct ProgressLine: View {
    let value: Double
    let total: Double
    let seek: (Double) -> Void
    @State private var drag: Double?
    @State private var hover = false

    var body: some View {
        let shown = drag ?? value
        let fraction = total > 0 ? min(1, max(0, shown / total)) : 0
        VStack(spacing: 5) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.18))
                    Capsule().fill(.white).frame(width: geo.size.width * fraction)
                }
                .frame(height: hover || drag != nil ? 7 : 4)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag = min(1, max(0, $0.location.x / geo.size.width)) * total }
                    .onEnded { _ in
                        if let drag { seek(drag) }
                        drag = nil
                    })
            }
            .frame(height: 12)
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.15), value: hover)

            HStack {
                Text(clock(shown))
                Spacer()
                Text("-" + clock(total - shown))
            }
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.6))
        }
    }
}

struct PlayerView: View {
    @ObservedObject var spotify: Spotify
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @AppStorage("iconOnly") private var iconOnly = false
    @AppStorage("island") private var island = true

    var body: some View {
        VStack(spacing: 14) {
            if let track = spotify.track {
                cover
                VStack(spacing: 3) {
                    Text(track.title).font(.system(size: 16, weight: .bold)).lineLimit(1)
                    Text(track.artist).font(.system(size: 13)).opacity(0.75).lineLimit(1)
                    Text(track.album).font(.system(size: 11)).opacity(0.45).lineLimit(1)
                }
                ProgressLine(value: spotify.position, total: track.duration, seek: spotify.seek)
                HStack(spacing: 22) {
                    ControlButton(symbol: "backward.fill", action: spotify.previous)
                    ControlButton(symbol: spotify.playing ? "pause.fill" : "play.fill",
                                  size: 19, filled: true, action: spotify.playPause)
                    ControlButton(symbol: "forward.fill", action: spotify.next)
                }
            } else {
                Text(spotify.denied ? "No access to Spotify" : "Nothing playing")
                    .font(.system(size: 15, weight: .semibold))
                if spotify.denied {
                    Text("Allow it in Settings → Privacy & Security → Automation")
                        .font(.system(size: 11)).opacity(0.6).multilineTextAlignment(.center)
                }
                Button("Open Spotify", action: spotify.open)
            }

            Toggle("Icon only in menu bar", isOn: $iconOnly)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .opacity(0.55)
                .frame(maxWidth: .infinity, alignment: .leading)

            if NSScreen.screens.contains(where: { $0.safeAreaInsets.top > 0 }) {
                Toggle("Show in the notch", isOn: $island)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .opacity(0.55)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, -8)
            }

            HStack {
                Toggle("Open at login", isOn: Binding(get: { atLogin }, set: { on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    } catch { NSSound.beep() }
                    atLogin = SMAppService.mainApp.status == .enabled
                }))
                .toggleStyle(.checkbox)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain)
            }
            .font(.system(size: 11))
            .opacity(0.55)
        }
        .foregroundStyle(.white)
        .padding(18)
        .frame(width: 280)
        .background(background)
        .environment(\.colorScheme, .dark)
        .animation(.easeInOut(duration: 0.35), value: spotify.track)
    }

    private var cover: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.08))
            if let art = spotify.artwork {
                Image(nsImage: art).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note").font(.system(size: 40)).opacity(0.3)
            }
        }
        .frame(width: 244, height: 244)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 8)
        .scaleEffect(spotify.playing ? 1 : 0.94)
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: spotify.playing)
    }

    private var background: some View {
        ZStack {
            Color(white: 0.07)
            if let art = spotify.artwork {
                Image(nsImage: art).resizable().scaledToFill()
                    .blur(radius: 50).opacity(0.55)
                Color.black.opacity(0.35)
            }
        }
        .clipped()
    }
}

// MARK: - Floating panel

final class PanelState: ObservableObject {
    @Published var shown = false
}

/// Room around the card for its shadow and the spring overshoot.
let panelMargin: CGFloat = 30

struct PanelView: View {
    let spotify: Spotify
    @ObservedObject var state: PanelState

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        PlayerView(spotify: spotify)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(0.12), lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 18, y: 10)
            .scaleEffect(state.shown ? 1 : 0.86, anchor: .top)
            .offset(y: state.shown ? 0 : -8)
            .opacity(state.shown ? 1 : 0)
            .padding(panelMargin)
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

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let spotify = Spotify()
    private let state = PanelState()
    private lazy var island = Island(spotify: spotify)
    private var panel: Panel!
    private var isOpen = false
    private var outsideClicks: Any?
    private var item: NSStatusItem!
    private var clockTimer: Timer?
    private var synced = Date.distantPast
    private var syncedPosition = 0.0
    private var drawn = ""
    private var iconOnly: Bool { UserDefaults.standard.bool(forKey: "iconOnly") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)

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
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(close),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(poll),
            name: .init("com.spotify.client.PlaybackStateChanged"), object: nil)

        island.opened = { [weak self] in self?.poll() }
        poll()
    }

    /// Asks Spotify itself. It announces every song change, pause and play, so this runs only then,
    /// while the panel is open, and now and then to catch seeking.
    @objc private func poll() {
        spotify.refresh()
        synced = Date()
        syncedPosition = spotify.position
        render()
        island.update()

        let needed = spotify.playing && (!iconOnly || isOpen || island.enabled)
        if needed && clockTimer == nil {
            let timer = Timer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
            timer.tolerance = 0.15
            RunLoop.main.add(timer, forMode: .common)
            clockTimer = timer
        } else if !needed {
            clockTimer?.invalidate()
            clockTimer = nil
        }
    }

    /// Between answers the clock simply runs on by itself.
    @objc private func tick() {
        let elapsed = Date().timeIntervalSince(synced)
        if isOpen || island.isExpanded || elapsed > 20 { return poll() }
        spotify.position = min(spotify.track?.duration ?? 0, syncedPosition + elapsed)
        render()
        island.moved()
    }

    private func render() {
        let track = iconOnly ? nil : spotify.track
        let time = track == nil ? "" : clock(spotify.position)
        let key = "\(track?.id ?? "")|\(time)|\(spotify.playing)|\(spotify.track?.id ?? "")"
        guard key != drawn else { return }
        drawn = key
        item.button?.image = MenuBarRenderer.image(title: track?.title, artist: track?.artist ?? "", time: time)
        item.button?.appearsDisabled = spotify.track != nil && !spotify.playing
        item.button?.toolTip = spotify.track.map { "\($0.title) · \($0.artist)" }
    }

    @objc private func toggle() {
        if isOpen { close() } else { open() }
    }

    private func open() {
        guard let button = item.button, let anchor = button.window else { return }
        isOpen = true
        poll()

        let host = FirstClickHostingView(rootView: PanelView(spotify: spotify, state: state))
        panel.contentView = host
        let size = host.fittingSize
        var x = anchor.frame.midX - size.width / 2
        if let screen = anchor.screen?.visibleFrame {
            x = min(max(x, screen.minX + 8 - panelMargin), screen.maxX - size.width - 8 + panelMargin)
        }
        let top = anchor.frame.minY - 6 + panelMargin
        panel.setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: true)
        panel.makeKeyAndOrderFront(nil)

        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.72)) { self.state.shown = true }
        }
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in self?.close()
        }
    }

    @objc private func close() {
        guard isOpen else { return }
        isOpen = false
        poll()      // "Icon only" may have been toggled
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        withAnimation(.easeIn(duration: 0.13)) { state.shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            guard !self.isOpen else { return }
            self.panel.orderOut(nil)
            self.panel.contentView = nil        // a hidden SwiftUI view still does all its layout work
        }
    }
}

// MARK: - Snapshot (renders both views to PNG, for checking the design)

@MainActor func snapshot(to folder: String) {
    let spotify = Spotify()
    spotify.track = Track(id: "demo", title: "A rather long example song title", artist: "Some Artist",
                          album: "Album", duration: 214, artworkURL: "")
    spotify.position = 83
    spotify.playing = true

    func write(_ image: CGImage?, _ name: String) {
        guard let image, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
    }

    let renderer = ImageRenderer(content: PlayerView(spotify: spotify))
    renderer.scale = 2
    write(renderer.cgImage, "popover.png")

    let island = Island(spotify: spotify)
    island.moved()
    island.notice = .init(symbol: nil, title: "A rather long example song title", detail: "Some Artist")
    for (mode, name) in [(Island.Mode.compact, "compact"), (.peek, "peek"), (.player, "player")] {
        island.mode = mode
        let view = ImageRenderer(content: IslandView(island: island).frame(width: 440, height: 190).background(.gray))
        view.scale = 2
        write(view.cgImage, "island-\(name).png")
    }

    let bar = MenuBarRenderer.image(title: "A rather long example song title", artist: "Some Artist",
                                    time: "1:23")
    let big = NSImage(size: NSSize(width: bar.size.width * 4 + 32, height: 120), flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        bar.draw(in: NSRect(x: 16, y: 16, width: bar.size.width * 4, height: 88))
        return true
    }
    write(big.cgImage(forProposedRect: nil, context: nil, hints: nil), "menubar.png")
}

let app = NSApplication.shared
if let flag = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > flag + 1 {
    MainActor.assumeIsolated { snapshot(to: CommandLine.arguments[flag + 1]) }
    exit(0)
}
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
