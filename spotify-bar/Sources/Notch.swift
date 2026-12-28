import AppKit
import IOKit.ps
import SwiftUI

/// The notch turns into a small island: a thin progress line under it while music plays, a player under the pointer,
/// and a short notice on a new song or when the charger is plugged in or out.
/// While idle it covers nothing beside the notch, animates nothing and redraws about once per 1% of the song.
final class Island: ObservableObject {
    enum Mode: Equatable {
        case compact, peek, player
    }

    struct Notice: Equatable {
        var symbol: String?         // nil shows the cover
        var title: String
        var detail: String
    }

    @Published var mode = Mode.compact
    @Published var notice: Notice?
    @Published var notch = CGSize(width: 185, height: 32)

    /// Moves in steps, so the line under the notch is not redrawn for changes nobody can see.
    @Published private(set) var progress = 0.0
    static let line: CGFloat = 4
    let spotify: Spotify
    private var panel: NSPanel?
    private var screen: NSScreen?
    private var lastTrack: Track?
    private var lastPower: String?
    private var change = 0
    private var power: CFRunLoopSource?

    var enabled: Bool { UserDefaults.standard.object(forKey: "island") as? Bool ?? true }
    var isExpanded: Bool { mode == .player }
    /// Set by the app: asks Spotify for the exact position.
    var opened: () -> Void = {}

    init(spotify: Spotify) {
        self.spotify = spotify
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) {
            [weak self] _ in self?.rebuild()
        }
        lastPower = Self.powerSource()
        let me = Unmanaged.passUnretained(self).toOpaque()
        power = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            Unmanaged<Island>.fromOpaque(context).takeUnretainedValue().powerChanged()
        }, me)?.takeRetainedValue()
        if let power { CFRunLoopAddSource(CFRunLoopGetMain(), power, .defaultMode) }
    }

    func size(_ mode: Mode) -> CGSize {
        switch mode {
        case .compact: CGSize(width: notch.width, height: notch.height + Self.line)
        case .peek: CGSize(width: notch.width + 150, height: notch.height + 46)
        case .player: CGSize(width: 400, height: notch.height + 128)
        }
    }

    func moved() {
        guard let total = spotify.track?.duration, total > 0 else { return }
        let step = (spotify.position / total * 100).rounded() / 100
        if step != progress { progress = min(1, step) }
    }

    private func rebuild() {
        panel?.orderOut(nil)
        panel = nil
        update()
    }

    /// Called whenever the song or the settings change.
    func update() {
        moved()
        if let track = spotify.track, track != lastTrack {
            let first = lastTrack == nil
            lastTrack = track
            if !first && spotify.playing { show(Notice(symbol: nil, title: track.title, detail: track.artist)) }
        }
        let wanted = enabled && (notice != nil || mode != .compact || (spotify.track != nil && spotify.playing))
        if !wanted {
            panel?.orderOut(nil)
            panel?.contentView = nil
            panel = nil
        } else if panel == nil {
            build()
        }
    }

    private func build() {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }),
              let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else { return }
        self.screen = screen
        notch = CGSize(width: right.minX - left.maxX, height: screen.safeAreaInsets.top)
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .init(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let host = FirstClickHostingView(rootView: IslandView(island: self))
        host.sizingOptions = []
        panel.contentView = host
        self.panel = panel
        place(size(mode))
        panel.orderFrontRegardless()
    }

    private func place(_ size: CGSize) {
        guard let panel, let screen else { return }
        // Room for the spring to overshoot.
        let grown = mode == .compact ? size : CGSize(width: size.width + 40, height: size.height + 24)
        panel.setFrame(NSRect(x: screen.frame.midX - grown.width / 2, y: screen.frame.maxY - grown.height,
                              width: grown.width, height: grown.height), display: true)
    }

    private func go(_ new: Mode) {
        guard new != mode else { return }
        change += 1
        let number = change
        if new != .compact, let panel, let screen {
            let room = CGSize(width: 440, height: notch.height + 152)
            panel.setFrame(NSRect(x: screen.frame.midX - room.width / 2, y: screen.frame.maxY - room.height,
                                  width: room.width, height: room.height), display: true)
        }
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.78)) { self.mode = new }
        }
        // The window shrinks back once the shape has, so it never covers the menu bar longer than needed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard self.change == number else { return }
            self.place(self.size(self.mode))
            if self.mode == .compact { self.notice = nil }
            self.update()
        }
    }

    /// Notices must not drop onto a full screen game or video. macOS has no public way to ask.
    private static var inFullScreen: Bool {
        typealias Connection = @convention(c) () -> Int32
        typealias Active = @convention(c) (Int32) -> UInt64
        typealias Kind = @convention(c) (Int32, UInt64) -> Int32
        let all = UnsafeMutableRawPointer(bitPattern: -2)
        guard let connection = dlsym(all, "CGSMainConnectionID"), let active = dlsym(all, "CGSGetActiveSpace"),
              let kind = dlsym(all, "CGSSpaceGetType") else { return false }
        let me = unsafeBitCast(connection, to: Connection.self)()
        return unsafeBitCast(kind, to: Kind.self)(me, unsafeBitCast(active, to: Active.self)(me)) == 4
    }

    private var hovering = false

    func hover(_ inside: Bool) {
        guard inside != hovering else { return }
        hovering = inside
        // A pointer just passing by on its way to a menu should not open it.
        DispatchQueue.main.asyncAfter(deadline: .now() + (inside ? 0.12 : 0.2)) {
            guard self.hovering == inside else { return }
            if inside, self.spotify.track != nil {
                self.opened()
                self.go(.player)
            } else if !inside {
                self.go(.compact)
            }
        }
    }

    func show(_ notice: Notice) {
        guard enabled, mode != .player, !Self.inFullScreen else { return }
        self.notice = notice
        update()
        go(.peek)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            if self.notice == notice, self.mode == .peek { self.go(.compact) }
        }
    }

    // MARK: Charger

    private static func powerSource() -> String? {
        let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        return IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
    }

    private func powerChanged() {
        let now = Self.powerSource()
        guard now != lastPower else { return }
        lastPower = now
        let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
        let level = sources.compactMap {
            (IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any])?[kIOPSCurrentCapacityKey] as? Int
        }.first
        let plugged = now == kIOPSACPowerValue
        show(Notice(symbol: plugged ? "bolt.fill" : "battery.75percent", title: plugged ? "Charger connected" : "On battery",
                    detail: level.map { "\($0)%" } ?? ""))
    }
}

/// Square on top, where it meets the edge of the screen, with the notch's outward curves.
struct IslandShape: Shape {
    var radius: CGFloat
    var flare: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(radius, flare) }
        set { radius = newValue.first; flare = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.height / 2)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX - flare, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY + flare), control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.maxY), control: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY - r), control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + flare))
        p.addQuadCurve(to: CGPoint(x: rect.maxX + flare, y: rect.minY), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

struct IslandView: View {
    @ObservedObject var island: Island

    var body: some View {
        let size = island.size(island.mode)
        let shape = IslandShape(radius: island.mode == .compact ? 11 : 24, flare: island.mode == .compact ? 0 : 6)
        ZStack(alignment: .top) {
            shape.fill(.black)
            switch island.mode {
            case .compact: compact.transition(.opacity)
            case .peek: IslandPeek(island: island, spotify: island.spotify).transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
            case .player: IslandPlayer(spotify: island.spotify, top: island.notch.height).transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(shape)
        .onHover(perform: island.hover)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private var compact: some View {
        Capsule().fill(.white.opacity(0.22))
            .overlay(alignment: .leading) {
                GeometryReader { room in Capsule().fill(.white).frame(width: max(2, room.size.width * island.progress)) }
            }
            .frame(height: 2)
            .padding(.horizontal, 14)
            .padding(.top, island.notch.height)
    }
}

private struct Cover: View {
    @ObservedObject var spotify: Spotify
    let side: CGFloat
    let radius: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius).fill(.white.opacity(0.12))
            if let art = spotify.artwork {
                Image(nsImage: art).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note").font(.system(size: side * 0.45)).opacity(0.5)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: radius))
    }

}

private struct IslandPeek: View {
    @ObservedObject var island: Island
    let spotify: Spotify

    var body: some View {
        HStack(spacing: 10) {
            if let symbol = island.notice?.symbol {
                Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(.green).frame(width: 30)
            } else {
                Cover(spotify: spotify, side: 30, radius: 7)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(island.notice?.title ?? "").font(.system(size: 12.5, weight: .semibold))
                Text(island.notice?.detail ?? "").font(.system(size: 11)).opacity(0.6)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, island.notch.height + 4)
    }
}

private struct IslandPlayer: View {
    @ObservedObject var spotify: Spotify
    let top: CGFloat

    var body: some View {
        HStack(spacing: 16) {
            Cover(spotify: spotify, side: 96, radius: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(spotify.track?.title ?? "").font(.system(size: 14, weight: .bold))
                Text(spotify.track?.artist ?? "").font(.system(size: 11.5)).opacity(0.6)
                ProgressLine(value: spotify.position, total: spotify.track?.duration ?? 0, seek: spotify.seek)
                HStack(spacing: 14) {
                    ControlButton(symbol: "backward.fill", size: 13, action: spotify.previous)
                    ControlButton(symbol: spotify.playing ? "pause.fill" : "play.fill", size: 18, action: spotify.playPause)
                    ControlButton(symbol: "forward.fill", size: 13, action: spotify.next)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, -10)
            }
            .lineLimit(1)
        }
        .padding(.horizontal, 22)
        .padding(.top, top + 6)
    }
}
