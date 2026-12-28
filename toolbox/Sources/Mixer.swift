import AppKit
import CoreAudio
import Darwin

private func property(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
-> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T {
    var address = property(selector), size = UInt32(MemoryLayout<T>.size), value = initial
    _ = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
    return value
}

private func readText(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var address = property(selector), size = UInt32(MemoryLayout<CFString?>.size)
    var value: Unmanaged<CFString>?
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return "" }
    return value?.takeRetainedValue() as String? ?? ""
}

/// Takes one app's sound off the speakers and plays it back at another volume.
/// The tap is private to this process, so if Toolbox quits or crashes the app is simply heard normally again.
private final class AppTap {
    let processes: [AudioObjectID]
    private let gain = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var callback: AudioDeviceIOProcID?
    private var running = false

    init?(_ processes: [AudioObjectID], output: String, volume: Float) {
        self.processes = processes
        gain.pointee = volume
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.isPrivate = true
        description.muteBehavior = .muted
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { return nil }
        let setup: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Toolbox volume",
            kAudioAggregateDeviceUIDKey: "local.toolbox." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: output,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        guard AudioHardwareCreateAggregateDevice(setup as CFDictionary, &device) == noErr else { return nil }
        let gain = self.gain
        let status = AudioDeviceCreateIOProcIDWithBlock(&callback, device, nil) { _, input, _, output, _ in
            // Real time: no allocation, no locks. A headset's own microphone may come first, the tap is always last.
            let from = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let to = UnsafeMutableAudioBufferListPointer(output)
            guard let source = from.last, let samples = source.mData?.assumingMemoryBound(to: Float.self), source.mNumberChannels > 0
            else { return }
            let channels = Int(source.mNumberChannels)
            let frames = Int(source.mDataByteSize) / 4 / channels
            let volume = gain.pointee
            var done = 0        // channels already filled, when the device has one buffer per channel
            for buffer in to {
                guard let out = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let width = Int(buffer.mNumberChannels)
                guard width > 0 else { continue }
                let count = min(frames, Int(buffer.mDataByteSize) / 4 / width)
                for channel in 0..<width where done + channel < 2 {
                    let pick = min(done + channel, channels - 1)
                    for frame in 0..<count {
                        out[frame * width + channel] = max(-1, min(1, samples[frame * channels + pick] * volume))
                    }
                }
                done += width
            }
        }
        guard status == noErr else { return nil }
    }

    func set(_ volume: Float) { gain.pointee = volume }

    /// Runs only while the app plays, so a silent app costs nothing and does not keep the Mac awake.
    func run(_ on: Bool) {
        guard on != running, let callback else { return }
        running = on
        if on { AudioDeviceStart(device, callback) } else { AudioDeviceStop(device, callback) }
    }

    deinit {
        run(false)
        if let callback { AudioDeviceDestroyIOProcID(device, callback) }
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        gain.deallocate()
    }
}

struct SoundApp: Identifiable, Equatable {
    let id: String              // bundle identifier of the app itself, not of its helpers
    let name: String
    let icon: NSImage?
    var playing: Bool
}

@MainActor
final class Mixer: ObservableObject {
    @Published private(set) var apps: [SoundApp] = []
    @Published private(set) var volumes: [String: Double]
    @Published var denied = false

    private var taps: [String: AppTap] = [:]
    private var processes: [String: [AudioObjectID]] = [:]
    private var watched: Set<AudioObjectID> = []
    private var listening = false
    private var pending = false
    private static let key = "appVolumes"

    init() { volumes = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: Double] ?? [:] }

    /// Nothing at all runs until a volume has been changed once.
    func start() { if !volumes.isEmpty { listen(); refresh() } }

    // MARK: Permission ("System Audio Recording"). macOS has no public way to ask about it.

    private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW)
    private static let service = "kTCCServiceAudioCapture" as CFString

    private static var allowed: Bool {
        typealias Check = @convention(c) (CFString, CFDictionary?) -> Int
        guard let symbol = dlsym(tcc, "TCCAccessPreflight") else { return false }
        return unsafeBitCast(symbol, to: Check.self)(service, nil) == 0
    }

    private static func ask(_ done: @escaping (Bool) -> Void) {
        typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
        guard let symbol = dlsym(tcc, "TCCAccessRequest") else { return done(false) }
        unsafeBitCast(symbol, to: Request.self)(service, nil) { ok in DispatchQueue.main.async { done(ok) } }
    }

    private var asking = false

    // MARK: Volume

    func volume(_ app: String) -> Double { volumes[app] ?? 1 }

    func set(_ app: String, _ volume: Double) {
        let snapped = abs(volume - 1) < 0.03 ? 1 : volume
        volumes[app] = snapped == 1 ? nil : snapped
        UserDefaults.standard.set(volumes, forKey: Self.key)
        if let tap = taps[app], snapped != 1 { return tap.set(Float(snapped)) }
        listen()
        guard Self.allowed || snapped == 1 else {
            guard !asking else { return }
            asking = true
            return Self.ask { [weak self] ok in
                self?.asking = false
                self?.denied = !ok
                self?.refresh()
            }
        }
        refresh()
    }

    // MARK: Following what plays

    private func listen() {
        guard !listening else { return }
        listening = true
        for selector in [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = property(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    if selector == kAudioHardwarePropertyDefaultOutputDevice { self?.taps = [:] }
                    self?.refreshSoon()
                }
            }
        }
    }

    /// Apps start several audio processes at once; answer them together.
    private func refreshSoon() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.pending = false
            self?.refresh()
        }
    }

    private typealias Responsible = @convention(c) (pid_t) -> pid_t
    private static let responsible = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: Responsible.self) }

    func refresh() {
        var address = property(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &list) == noErr else { return }

        var found: [String: SoundApp] = [:], groups: [String: [AudioObjectID]] = [:]
        for object in list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) {
            let pid = read(object, kAudioProcessPropertyPID, pid_t(0))
            let owner = Self.responsible?(pid) ?? pid
            guard let app = NSRunningApplication(processIdentifier: owner) ?? NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular, let id = app.bundleIdentifier else { continue }
            let playing = read(object, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0
            groups[id, default: []].append(object)
            if found[id] == nil { found[id] = SoundApp(id: id, name: app.localizedName ?? id, icon: app.icon, playing: false) }
            if playing { found[id]?.playing = true }
            if listening, volumes[id] != nil, watched.insert(object).inserted {
                var running = property(kAudioProcessPropertyIsRunningOutput)
                AudioObjectAddPropertyListenerBlock(object, &running, .main) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.refreshSoon() }
                }
            }
        }
        watched.formIntersection(list)
        processes = groups.mapValues { $0.sorted() }
        let sorted = found.values.sorted { ($0.playing ? 0 : 1, $0.name.lowercased()) < ($1.playing ? 0 : 1, $1.name.lowercased()) }
        if sorted != apps { apps = sorted }
        apply()
    }

    private func apply() {
        let allowed = !volumes.isEmpty && Self.allowed
        for id in taps.keys where !allowed || volumes[id] == nil || processes[id] == nil { taps[id] = nil }
        guard allowed, let speaker = Audio.speaker() else { return }
        denied = false
        let output = readText(speaker, kAudioDevicePropertyDeviceUID)
        for (id, volume) in volumes {
            guard let objects = processes[id] else { continue }
            if taps[id]?.processes != objects {
                taps[id] = nil
                taps[id] = AppTap(objects, output: output, volume: Float(volume))
            }
            taps[id]?.run(apps.first { $0.id == id }?.playing == true)
        }
    }
}
