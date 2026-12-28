import AppKit
import SwiftUI
import ServiceManagement

// MARK: - State

@MainActor
final class Monitor: ObservableObject {
    @Published var cores: [CoreLoad] = []
    @Published var memory = Memory()
    @Published var history: [Double] = []
    @Published var temperature: Double?
    @Published var fans: [(rpm: Double, max: Double)] = []
    @Published var apps: [AppLoad] = []
    @Published var load: [Double] = [0, 0, 0]

    private let cpu = CPU()
    private let processes = Processes()
    private lazy var thermometer = Thermometer()
    private lazy var fanReader = Fans()
    private var loadingApps = false
    private var appsRead = Date.distantPast

    var user: Double { cores.isEmpty ? 0 : cores.map(\.user).reduce(0, +) / Double(cores.count) }
    var system: Double { cores.isEmpty ? 0 : cores.map(\.system).reduce(0, +) / Double(cores.count) }
    var total: Double { user + system }

    /// The cheap part runs all the time; sensors and the app list only while the panel is open.
    func tick(detailed: Bool) {
        cores = cpu.sample()
        memory = Memory.sample()
        history = (history + [total]).suffix(90)
        guard detailed else { return }
        temperature = thermometer.sample()
        fans = fanReader.sample()
        getloadavg(&load, 3)
        guard !loadingApps, Date().timeIntervalSince(appsRead) > 1.5 || apps.isEmpty else { return }
        loadingApps = true
        appsRead = Date()
        Task {
            let processes = processes
            apps = await Task.detached { processes.sample() }.value
            loadingApps = false
        }
    }
}

// MARK: - Views

func gigabytes(_ bytes: Double) -> String {
    let gb = bytes / 1_073_741_824
    return gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", bytes / 1_048_576)
}

func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

let userColor = Color(red: 0.25, green: 0.62, blue: 1), systemColor = Color(red: 1, green: 0.36, blue: 0.36)

struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 9) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(.white.opacity(0.06)))
            .overlay(shape.strokeBorder(.white.opacity(0.09), lineWidth: 1))
    }
}

struct Ring: View {
    let user: Double, system: Double

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.12), lineWidth: 9)
            Circle().trim(from: 0, to: min(1, user + system)).stroke(userColor, style: .init(lineWidth: 9, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Circle().trim(from: 0, to: min(1, system)).stroke(systemColor, style: .init(lineWidth: 9, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(percent(user + system)).font(.system(size: 18, weight: .bold).monospacedDigit())
        }
        .frame(width: 82, height: 82)
        .padding(5)
    }
}

struct History: View {
    let values: [Double]

    var body: some View {
        Canvas { context, size in
            guard values.count > 1 else { return }
            let step = size.width / 89
            let start = size.width - CGFloat(values.count - 1) * step
            var line = Path()
            for (i, value) in values.enumerated() {
                let point = CGPoint(x: start + CGFloat(i) * step, y: size.height - 1 - (size.height - 2) * min(1, value))
                if i == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            var area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: start, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .linearGradient(Gradient(colors: [userColor.opacity(0.45), userColor.opacity(0.05)]),
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            context.stroke(line, with: .color(userColor), lineWidth: 1.5)
        }
        .frame(height: 40)
    }
}

struct Cores: View {
    let cores: [CoreLoad]

    var body: some View {
        let colors: [Color] = [.indigo, .orange, .teal]
        let groups = CPU.groups
        VStack(alignment: .leading, spacing: 6) {
            Canvas { context, size in
                guard !cores.isEmpty else { return }
                let width = (size.width - 3 * CGFloat(cores.count - 1)) / CGFloat(cores.count)
                for (i, core) in cores.enumerated() {
                    let x = CGFloat(i) * (width + 3), height = max(1.5, size.height * core.total)
                    context.fill(Path(roundedRect: CGRect(x: x, y: 0, width: width, height: size.height), cornerRadius: 3),
                                 with: .color(.white.opacity(0.07)))
                    context.fill(Path(roundedRect: CGRect(x: x, y: size.height - height, width: width, height: height),
                                      cornerRadius: min(3, height / 2)), with: .color(colors[group(of: i) % 3]))
                }
            }
            .frame(height: 30)
            HStack(spacing: 12) {
                ForEach(groups.indices, id: \.self) { i in
                    let first = groups[..<i].map(\.count).reduce(0, +)
                    let own = cores.dropFirst(first).prefix(groups[i].count).map(\.total)
                    HStack(spacing: 4) {
                        Circle().fill(colors[i % 3]).frame(width: 6, height: 6)
                        Text("\(groups[i].name) \(percent(own.reduce(0, +) / Double(max(1, own.count))))")
                    }
                }
            }
            .font(.system(size: 10.5).monospacedDigit()).opacity(0.7)
        }
    }

    private func group(of core: Int) -> Int {
        var end = 0
        for (i, group) in CPU.groups.enumerated() {
            end += group.count
            if core < end { return i }
        }
        return 0
    }
}

struct Fact: View {
    let symbol: String, value: String, label: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 12)).opacity(0.6).frame(width: 16)
            Text(value).font(.system(size: 12.5, weight: .semibold).monospacedDigit())
            Text(label).font(.system(size: 10.5)).opacity(0.45)
        }
    }
}

struct MemoryView: View {
    let memory: Memory

    var body: some View {
        let parts: [(String, Double, Color)] = [("Apps", memory.apps, userColor), ("Wired", memory.wired, .orange),
                                                ("Compressed", memory.compressed, .purple)]
        HStack(alignment: .firstTextBaseline) {
            Text("Memory").font(.system(size: 12.5, weight: .bold))
            if memory.pressure > 1 {
                Text(memory.pressure >= 4 ? "Critical" : "Under pressure").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(memory.pressure >= 4 ? .red : .orange)
            }
            Spacer()
            Text("\(gigabytes(memory.used)) of \(gigabytes(memory.total))")
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
        }
        GeometryReader { geo in
            HStack(spacing: 1.5) {
                ForEach(parts, id: \.0) { part in
                    Rectangle().fill(part.2).frame(width: max(0, geo.size.width * part.1 / memory.total))
                }
                Spacer(minLength: 0)
            }
            .background(.white.opacity(0.12))
            .clipShape(Capsule())
        }
        .frame(height: 8)
        HStack(spacing: 7) {
            ForEach(parts, id: \.0) { part in
                HStack(spacing: 4) {
                    Circle().fill(part.2).frame(width: 6, height: 6)
                    Text("\(part.0) \(gigabytes(part.1))").lineLimit(1).fixedSize()
                }
            }
        }
        .font(.system(size: 9.5).monospacedDigit()).opacity(0.7)
        if memory.swap > 0 { Text("Swap \(gigabytes(memory.swap))").font(.system(size: 10)).opacity(0.45) }
    }
}

struct ContentView: View {
    @ObservedObject var monitor: Monitor
    @AppStorage("sortByMemory") private var byMemory = false
    @State private var atLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(spacing: 10) {
            ViewThatFits(in: .vertical) {
                cards
                ScrollView(showsIndicators: false) { cards }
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
            .font(.system(size: 11)).opacity(0.55).padding(.horizontal, 4)
        }
        .padding(14)
        .frame(width: 320)
        .foregroundStyle(.white)
    }

    private var cards: some View {
        VStack(spacing: 10) {
            Card {
                HStack(spacing: 16) {
                    Ring(user: monitor.user, system: monitor.system)
                    VStack(alignment: .leading, spacing: 7) {
                        if let t = monitor.temperature { Fact(symbol: "thermometer.medium", value: "\(Int(t.rounded()))°C", label: "CPU") }
                        if let rpm = monitor.fans.map(\.rpm).max() {
                            Fact(symbol: "fan", value: rpm < 1 ? "Off" : "\(Int(rpm)) RPM", label: monitor.fans.count > 1 ? "Fans" : "Fan")
                        }
                        Fact(symbol: "clock", value: uptime, label: "Uptime")
                        Fact(symbol: "gauge.with.needle", value: String(format: "%.1f", monitor.load[0]), label: "Load, 1 min")
                    }
                }
                HStack(spacing: 12) {
                    legend("User \(percent(monitor.user))", userColor)
                    legend("System \(percent(monitor.system))", systemColor)
                }
                History(values: monitor.history)
                Cores(cores: monitor.cores)
            }
            Card { MemoryView(memory: monitor.memory) }
            Card {
                HStack {
                    Text("Top apps").font(.system(size: 12.5, weight: .bold))
                    Spacer()
                    sort("CPU", memory: false)
                    sort("RAM", memory: true)
                }
                ForEach(monitor.apps.sorted { byMemory ? $0.memory > $1.memory : $0.cpu > $1.cpu }.prefix(7)) { app in
                    HStack(spacing: 7) {
                        Image(nsImage: icon(app)).resizable().frame(width: 16, height: 16)
                        Text(app.name).lineLimit(1)
                        Spacer(minLength: 6)
                        Text(String(format: "%.1f%%", app.cpu)).opacity(byMemory ? 0.5 : 1).frame(width: 52, alignment: .trailing)
                        Text(gigabytes(app.memory)).opacity(byMemory ? 1 : 0.5).frame(width: 58, alignment: .trailing)
                    }
                    .font(.system(size: 11.5).monospacedDigit())
                }
            }
        }
    }

    private var uptime: String {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &boot, &size, nil, 0)
        let hours = (Int(Date().timeIntervalSince1970) - boot.tv_sec) / 3600
        return hours >= 24 ? "\(hours / 24)d \(hours % 24)h" : "\(hours)h"
    }

    private func icon(_ app: AppLoad) -> NSImage {
        app.id.hasSuffix(".app") ? NSWorkspace.shared.icon(forFile: app.id)
            : NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: nil)!
                .withSymbolConfiguration(.init(paletteColors: [.gray])) ?? NSImage()
    }

    private func legend(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
        }
        .font(.system(size: 10.5).monospacedDigit()).opacity(0.75)
    }

    private func sort(_ title: String, memory: Bool) -> some View {
        Button { byMemory = memory } label: {
            Text(title).font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(.white.opacity(byMemory == memory ? 0.22 : 0.06)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Floating panel

final class PanelState: ObservableObject {
    @Published var shown = false
}

let panelMargin: CGFloat = 30

struct PanelView: View {
    let monitor: Monitor
    @ObservedObject var state: PanelState

    var body: some View {
        ContentView(monitor: monitor)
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
    private let monitor = Monitor()
    private let state = PanelState()
    private var item: NSStatusItem!
    private var panel: Panel!
    private var isOpen = false
    private var outsideClicks: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)

        panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.onEscape = { [weak self] in self?.close() }

        tick()
        schedule(every: 3)
    }

    private var timer: Timer?
    private var drawn = ""

    private func schedule(every seconds: TimeInterval) {
        timer?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        timer.tolerance = seconds / 5       // lets macOS batch the wake-up with others
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        monitor.tick(detailed: isOpen)
        let memory = monitor.memory.used / monitor.memory.total
        let text = percent(monitor.total) + percent(memory)
        guard text != drawn else { return }
        drawn = text
        item.button?.image = menuImage(cpu: monitor.total, memory: memory)
    }

    @objc private func toggle() {
        if isOpen { close() } else { open() }
    }

    private func open() {
        guard let button = item.button, let anchor = button.window, let screen = anchor.screen else { return }
        isOpen = true
        monitor.tick(detailed: true)
        schedule(every: 2)
        let host = FirstClickHostingView(rootView: PanelView(monitor: monitor, state: state))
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
    }

    private func close() {
        guard isOpen else { return }
        isOpen = false
        schedule(every: 3)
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

/// Two short lines, so it takes about as much room as a single icon.
func menuImage(cpu: Double, memory: Double) -> NSImage {
    let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 8, weight: .semibold),
                                                .foregroundColor: NSColor.black.withAlphaComponent(0.6)]
    let value: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold),
                                                .foregroundColor: NSColor.black]
    let image = NSImage(size: NSSize(width: 46, height: 22), flipped: false) { _ in
        for (name, number, y) in [("CPU", cpu, CGFloat(11)), ("RAM", memory, CGFloat(0))] {
            (name as NSString).draw(at: NSPoint(x: 0, y: y + 0.5), withAttributes: label)
            let text = percent(number) as NSString
            text.draw(at: NSPoint(x: 46 - text.size(withAttributes: value).width, y: y - 0.5), withAttributes: value)
        }
        return true
    }
    image.isTemplate = true
    return image
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    // `--check out.png` prints real readings and renders the panel with them.
    if let flag = CommandLine.arguments.firstIndex(of: "--check"), CommandLine.arguments.count > flag + 1 {
        let monitor = Monitor()
        for _ in 0..<5 {
            monitor.tick(detailed: true)
            RunLoop.main.run(until: Date().addingTimeInterval(1))
        }
        print("cpu user \(percent(monitor.user)) system \(percent(monitor.system)), cores \(monitor.cores.count), groups \(CPU.groups)")
        print("temperature \(monitor.temperature.map { String(format: "%.1f", $0) } ?? "none"), fans \(monitor.fans)")
        print("memory \(gigabytes(monitor.memory.used)) of \(gigabytes(monitor.memory.total)), swap \(gigabytes(monitor.memory.swap)), pressure \(monitor.memory.pressure)")
        for a in monitor.apps.sorted(by: { $0.cpu > $1.cpu }).prefix(6) { print(" ", a.name, a.cpu, gigabytes(a.memory)) }
        let renderer = ImageRenderer(content: ContentView(monitor: monitor).background(Color(white: 0.12)))
        renderer.scale = 2
        if let image = renderer.cgImage {
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
        }
        exit(0)
    }
    // `--test-apps` prints the busiest apps and how long one reading takes.
    if CommandLine.arguments.contains("--test-apps") {
        let processes = Processes()
        _ = processes.sample()
        for _ in 0..<3 {
            Thread.sleep(forTimeInterval: 2)
            let begun = Date(), apps = processes.sample()
            print(String(format: "read in %.1f ms", Date().timeIntervalSince(begun) * 1000))
            for a in apps.sorted(by: { $0.cpu > $1.cpu }).prefix(6) { print("  " + a.name.padding(toLength: 28, withPad: " ", startingAt: 0) + String(format: "%6.1f%%", a.cpu)) }
        }
        for a in processes.sample().sorted(by: { $0.memory > $1.memory }).prefix(8) { print("  \(a.name)  \(gigabytes(a.memory))") }
        exit(0)
    }
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
