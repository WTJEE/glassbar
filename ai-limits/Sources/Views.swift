import SwiftUI
import ServiceManagement

// MARK: - Marks

/// Monochrome marks drawn in code; template images, so the menu bar tints them.
enum Mark {
    static let claude = make { s in
        let c = NSPoint(x: s / 2, y: s / 2)
        let lengths: [CGFloat] = [0.48, 0.40, 0.46, 0.38, 0.47, 0.42, 0.45, 0.39, 0.48, 0.41, 0.44]
        for (i, length) in lengths.enumerated() {
            let a = CGFloat(i) / CGFloat(lengths.count) * 2 * .pi + 0.2
            let p = NSBezierPath()
            p.move(to: NSPoint(x: c.x + cos(a) * s * 0.06, y: c.y + sin(a) * s * 0.06))
            p.line(to: NSPoint(x: c.x + cos(a) * s * length, y: c.y + sin(a) * s * length))
            p.lineWidth = s * 0.095
            p.lineCapStyle = .round
            p.stroke()
        }
    }

    static let codex = make { s in
        for i in 0..<6 {
            let t = NSAffineTransform()
            t.translateX(by: s / 2, yBy: s / 2)
            t.rotate(byDegrees: CGFloat(i) * 60)
            let p = NSBezierPath()
            p.move(to: NSPoint(x: -s * 0.20, y: s * 0.06))
            p.line(to: NSPoint(x: -s * 0.20, y: s * 0.29))
            p.curve(to: NSPoint(x: s * 0.19, y: s * 0.33),
                    controlPoint1: NSPoint(x: -s * 0.20, y: s * 0.49),
                    controlPoint2: NSPoint(x: s * 0.12, y: s * 0.50))
            p.lineWidth = s * 0.075
            p.lineCapStyle = .round
            t.transform(p).stroke()
        }
    }

    private static func make(_ draw: @escaping (CGFloat) -> Void) -> NSImage {
        let image = NSImage(size: NSSize(width: 15, height: 15), flipped: false) { rect in
            NSColor.black.setStroke()
            draw(rect.width)
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - Pieces

func countdown(_ date: Date, now: Date = Date()) -> String {
    let s = Int(date.timeIntervalSince(now))
    if s <= 0 { return "now" }
    let d = s / 86400, h = s % 86400 / 3600, m = s % 3600 / 60
    return d > 0 ? "\(d)d \(h)h" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
}

struct Meter: View {
    let window: Window
    let showUsed: Bool

    var body: some View {
        let value = min(100, max(0, showUsed ? window.used : 100 - window.used))
        let left = 100 - window.used
        let tint: Color = left < 10 ? .red : left < 30 ? .orange : .cyan
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(window.name).font(.system(size: 11.5, weight: .semibold)).opacity(0.8)
                Spacer(minLength: 4)
                Text("\(Int(value.rounded()))%").font(.system(size: 18, weight: .bold).monospacedDigit())
                    .contentTransition(.numericText())
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.14))
                    Capsule().fill(tint.gradient)
                        .frame(width: value > 0 ? max(5, geo.size.width * value / 100) : 0)
                }
            }
            .frame(height: 5)
            Text(window.resets.map { "Resets in \(countdown($0))" } ?? " ")
                .font(.system(size: 10.5)).opacity(0.5)
        }
        .animation(.spring(duration: 0.45), value: value)
    }
}

struct Meters: View {
    let usage: Usage
    let showUsed: Bool

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 18), GridItem(.flexible())], spacing: 10) {
            ForEach(usage.windows, id: \.name) { Meter(window: $0, showUsed: showUsed) }
        }
    }
}

struct Pill: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 9.5, weight: .semibold)).opacity(0.85)
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Capsule().fill(.white.opacity(0.12)))
    }
}

struct AccountCard: View {
    @ObservedObject var store: Store
    let app: DesktopApp
    let profile: Profile

    var body: some View {
        let key = store.key(app, profile)
        let active = store.open[app]?.contains(profile.id) == true
        // With two windows open, "Switch" still has to be there to close the other one.
        let only = active && store.open[app]?.count == 1
        let usage = store.usage[key]
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Circle().fill(active ? Color.green : Color.white.opacity(0.22)).frame(width: 7, height: 7)
                Text(profile.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                if let plan = usage?.plan, !plan.isEmpty { Pill(text: plan) }
                Spacer(minLength: 6)
                if only {
                    Text("Active").font(.system(size: 10.5, weight: .medium)).opacity(0.5)
                } else {
                    Button(store.open[app]?.isEmpty != false ? "Open" : active ? "Keep only" : "Switch") { store.switchTo(app, profile) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(store.switching != nil)
                }
            }
            if let usage { Meters(usage: usage, showUsed: store.showUsed) }
            if store.signedOut.contains(key) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Claude is waiting for you to sign in. Enter your email there, copy the link from the email, then:")
                        .font(.system(size: 10.5)).opacity(0.6).fixedSize(horizontal: false, vertical: true)
                    Button("Paste sign-in link") { store.finishSignIn(profile) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
            }
            if app == .claude && (!store.web.isConnected(profile) || store.errors[key] != nil) {
                Button("Sign in for limits") { store.connectClaude(profile) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.cyan)
            } else if let error = store.errors[key] {
                Text(error).font(.system(size: 10.5)).opacity(0.55).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(.white.opacity(active ? 0.10 : 0.05)))
        .overlay(shape.strokeBorder(.white.opacity(active ? 0.24 : 0.08), lineWidth: 1))
        .contentShape(shape)
        .contextMenu {
            Button("Rename…") { store.rename(app, profile) }
            if app == .claude { Button("Sign in for limits…") { store.connectClaude(profile) } }
            if !profile.id.isEmpty && !active {
                Button("Remove…", role: .destructive) { store.remove(app, profile) }
            }
        }
    }
}

struct AppSection: View {
    @ObservedObject var store: Store
    let app: DesktopApp

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 7) {
                Image(nsImage: app == .claude ? Mark.claude : Mark.codex).renderingMode(.template)
                Text(app.title).font(.system(size: 13, weight: .bold))
                Spacer()
                Button { store.add(app) } label: {
                    Image(systemName: "plus").font(.system(size: 11, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(.white.opacity(0.10)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Add a \(app.title) account")
            }
            .padding(.horizontal, 4)

            ForEach(store.profiles[app] ?? []) { AccountCard(store: store, app: app, profile: $0) }
        }
    }
}

// MARK: - Panel content

struct DashboardView: View {
    @ObservedObject var store: Store
    @AppStorage("syncChats") private var syncChats = true
    @State private var atLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(spacing: 12) {
            top
            // Scrolls only when the accounts do not fit on the screen.
            ViewThatFits(in: .vertical) {
                list
                ScrollView(showsIndicators: false) { list }
            }
            if let notice = store.notice {
                Text(notice).font(.system(size: 11)).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
            }
            footer
        }
        .padding(14)
        .frame(width: 320)
        .foregroundStyle(.white)
    }

    private var list: some View {
        VStack(spacing: 14) {
            ForEach(DesktopApp.allCases, id: \.self) { AppSection(store: store, app: $0) }
        }
    }

    private var top: some View {
        HStack {
            Text("AI Accounts").font(.system(size: 15, weight: .bold))
            Spacer()
            HStack(spacing: 2) {
                segment("Left", used: false)
                segment("Used", used: true)
            }
            .padding(2)
            .background(Capsule().fill(.white.opacity(0.09)))
        }
        .padding(.horizontal, 4)
    }

    private func segment(_ title: String, used: Bool) -> some View {
        Button { withAnimation(.spring(duration: 0.3)) { store.showUsed = used } } label: {
            Text(title).font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 11).padding(.vertical, 4)
                .background(Capsule().fill(.white.opacity(store.showUsed == used ? 0.22 : 0)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(store.busy ? "Refreshing…" : store.updated.map {
                    let minutes = Int(context.date.timeIntervalSince($0)) / 60
                    return minutes < 1 ? "Updated just now" : "Updated \(minutes) min ago"
                } ?? "")
                .font(.system(size: 11)).opacity(0.45)
            }
            Spacer()
            Button { store.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.glass)
            Menu {
                Toggle("Open at login", isOn: Binding(get: { atLogin }, set: { on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    } catch { NSSound.beep() }
                    atLogin = SMAppService.mainApp.status == .enabled
                }))
                Toggle("Sync Claude Code chats between accounts", isOn: $syncChats)
                Button("Quit") { NSApp.terminate(nil) }
            } label: { Image(systemName: "gearshape") }
                .menuStyle(.button)
                .buttonStyle(.glass)
                .menuIndicator(.hidden)
                .fixedSize()
        }
        .padding(.horizontal, 4)
    }
}
