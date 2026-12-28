import AppKit
import Carbon.HIToolbox
import CoreAudio
import Vision

// MARK: - Global shortcuts (Carbon hot keys need no Accessibility permission)

@MainActor
enum HotKeys {
    private static var actions: [UInt32: () -> Void] = [:]

    static func register(_ key: Int, _ action: @escaping () -> Void) -> Bool {
        if actions.isEmpty {
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                MainActor.assumeIsolated { HotKeys.actions[id.id]?() }
                return noErr
            }, 1, &event, nil, nil)
        }
        let id = UInt32(actions.count + 1)
        actions[id] = action
        var reference: EventHotKeyRef?
        return RegisterEventHotKey(UInt32(key), UInt32(controlKey | optionKey),
                                   EventHotKeyID(signature: OSType(0x544F4F4C), id: id),
                                   GetApplicationEventTarget(), 0, &reference) == noErr
    }
}

// MARK: - Text from screen

/// `columns` keeps only text starting in that part of the width, to leave out side bars.
func recognizeText(_ image: CGImage, columns: ClosedRange<CGFloat> = 0...1) throws -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["en-US", "pl-PL", "de-DE"]
    request.automaticallyDetectsLanguage = true
    request.usesLanguageCorrection = true
    try VNImageRequestHandler(cgImage: image).perform([request])
    return (request.results ?? []).filter { columns.contains($0.boundingBox.minX) }.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
}

/// Lets you drag over part of the screen and returns the text found there, or nil if you pressed Esc.
func captureText() async throws -> String? {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("toolbox-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: file) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-i", "-x", file.path]
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        process.terminationHandler = { _ in done.resume() }
        do { try process.run() } catch { done.resume(throwing: error) }
    }
    guard let image = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    else { return nil }
    return try recognizeText(image)
}

/// The text in an app's front window, read without any click or key press.
func readWindow(of app: NSRunningApplication) async throws -> String {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    guard let window = windows.first(where: {
        $0[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier && $0[kCGWindowLayer as String] as? Int == 0
            && (($0[kCGWindowBounds as String] as? [String: CGFloat])?["Height"] ?? 0) > 200
    }), let number = window[kCGWindowNumber as String] as? Int else { throw Problem("No open \(app.localizedName ?? "app") window") }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("toolbox-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: file) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l", "\(number)", file.path]
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        process.terminationHandler = { _ in done.resume() }
        do { try process.run() } catch { done.resume(throwing: error) }
    }
    guard let image = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw Problem("Could not read the window") }
    // Discord: servers and channels on the left, members on the right.
    return try recognizeText(image, columns: app.bundleIdentifier == "com.hnc.Discord" ? 0.2...0.8 : 0...1)
}

func hex(_ color: NSColor) -> String? {
    guard let c = color.usingColorSpace(.sRGB) else { return nil }
    func byte(_ v: CGFloat) -> Int { Int((min(1, max(0, v)) * 255).rounded()) }
    return String(format: "#%02X%02X%02X", byte(c.redComponent), byte(c.greenComponent), byte(c.blueComponent))
}

// MARK: - Clipboard history (memory only, gone when you quit)

struct Clip: Identifiable, Equatable {
    let id = UUID()
    var text: String?
    var image: Data?
}

@MainActor
final class Clipboard: ObservableObject {
    @Published var clips: [Clip] = []
    private var seen = NSPasteboard.general.changeCount
    private let limit = 40

    func poll() {
        let board = NSPasteboard.general
        guard board.changeCount != seen else { return }
        seen = board.changeCount

        // Password managers mark what must not be remembered.
        let secret = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                      "org.nspasteboard.AutoGeneratedType"]
        if board.types?.contains(where: { secret.contains($0.rawValue) }) == true { return }

        if let text = board.string(forType: .string) {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            add(Clip(text: text))
        } else if let data = board.data(forType: .png) ?? board.data(forType: .tiff), data.count < 8_000_000 {
            add(Clip(image: data))
        }
    }

    private func add(_ clip: Clip) {
        clips.removeAll { $0.text == clip.text && $0.image == clip.image }
        clips.insert(clip, at: 0)
        if clips.count > limit { clips.removeLast(clips.count - limit) }
    }

    func copy(_ clip: Clip) {
        let board = NSPasteboard.general
        board.clearContents()
        if let text = clip.text {
            board.setString(text, forType: .string)
        } else if let data = clip.image, let image = NSImage(data: data) {
            board.writeObjects([image])
        }
    }
}

// MARK: - Audio devices

enum Audio {
    enum Side: String {
        case input, output
        var scope: AudioObjectPropertyScope { self == .input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput }
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope,
                                _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain)
    -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    /// Whether another app plays sound or listens: a call, a video. Music players do not count when `besidesMusic`.
    static func othersUseSound(besidesMusic: Bool) -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var list = address(kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr, size > 0 else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &processes) == noErr else { return false }
        func number(_ process: AudioObjectID, _ property: AudioObjectPropertySelector) -> UInt32 {
            var property = address(property, kAudioObjectPropertyScopeGlobal), value: UInt32 = 0, size: UInt32 = 4
            return AudioObjectGetPropertyData(process, &property, 0, nil, &size, &value) == noErr ? value : 0
        }
        return processes.contains {
            let pid = pid_t(number($0, kAudioProcessPropertyPID))
            guard pid != getpid(), let name = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                  !besidesMusic || !["com.spotify.client", "com.apple.Music"].contains(name) else { return false }
            return (number($0, kAudioProcessPropertyIsRunningInput) != 0 || number($0, kAudioProcessPropertyIsRunningOutput) != 0)
        }
    }

    static func builtInMicrophone() -> AudioDeviceID? {
        microphones().first {
            var kind = address(kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal), value: UInt32 = 0, size: UInt32 = 4
            return AudioObjectGetPropertyData($0, &kind, 0, nil, &size, &value) == noErr && value == kAudioDeviceTransportTypeBuiltIn
        }
    }

    static func microphones() -> [AudioDeviceID] {
        var list = address(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &devices) == noErr else { return [] }
        return devices.filter {
            var streams = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
            var length: UInt32 = 0
            return AudioObjectGetPropertyDataSize($0, &streams, 0, nil, &length) == noErr && length > 0
        }
    }

    /// Where sound is playing right now.
    static func speaker() -> AudioDeviceID? {
        var property = address(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal)
        var device: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &device)
        return status == noErr && device != 0 ? device : nil
    }

    /// Switches sound to the next speaker or headphones and returns the name, or nil if there is only one.
    static func nextSpeaker() -> String? {
        var list = address(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &devices) == noErr else { return nil }
        devices = devices.filter {
            var property = address(kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyScopeOutput)
            var can: UInt32 = 0
            var length: UInt32 = 4
            return AudioObjectGetPropertyData($0, &property, 0, nil, &length, &can) == noErr && can != 0
        }
        guard devices.count > 1 else { return nil }
        let current = devices.firstIndex { $0 == speaker() } ?? -1
        var next = devices[(current + 1) % devices.count]
        var property = address(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal)
        guard AudioObjectSetPropertyData(system, &property, 0, nil, 4, &next) == noErr else { return nil }
        return name(next)
    }

    static func name(_ device: AudioDeviceID) -> String {
        var property = address(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr, let value else { return "Unknown" }
        return value.takeRetainedValue() as String
    }

    private static func settable(_ device: AudioDeviceID, _ property: inout AudioObjectPropertyAddress) -> Bool {
        var can: DarwinBoolean = false
        return AudioObjectHasProperty(device, &property)
            && AudioObjectIsPropertySettable(device, &property, &can) == noErr && can.boolValue
    }

    private static func volumes(_ device: AudioDeviceID, _ side: Side) -> [(AudioObjectPropertyAddress, Float32)] {
        (UInt32(0)...2).compactMap { channel in
            var property = address(kAudioDevicePropertyVolumeScalar, side.scope, channel)
            guard settable(device, &property) else { return nil }
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr else { return nil }
            return (property, value)
        }
    }

    static func isMuted(_ device: AudioDeviceID, _ side: Side) -> Bool {
        var mute = address(kAudioDevicePropertyMute, side.scope)
        if settable(device, &mute) {
            var value: UInt32 = 0
            var size: UInt32 = 4
            return AudioObjectGetPropertyData(device, &mute, 0, nil, &size, &value) == noErr && value != 0
        }
        let levels = volumes(device, side)
        return !levels.isEmpty && levels.allSatisfy { $0.1 == 0 }
    }

    /// Uses the device's mute switch; devices without one get their volume turned to zero.
    /// Returns whether the device really ended up in the wanted state.
    @discardableResult
    static func set(_ device: AudioDeviceID, _ side: Side, muted: Bool) -> Bool {
        var mute = address(kAudioDevicePropertyMute, side.scope)
        if settable(device, &mute) {
            var value: UInt32 = muted ? 1 : 0
            AudioObjectSetPropertyData(device, &mute, 0, nil, 4, &value)
        } else {
            for (property, current) in volumes(device, side) {
                var property = property
                let key = "volume.\(side.rawValue).\(device).\(property.mElement)"
                if muted && current > 0 { UserDefaults.standard.set(current, forKey: key) }
                var value: Float32 = muted ? 0 : UserDefaults.standard.object(forKey: key) as? Float ?? 0.4
                AudioObjectSetPropertyData(device, &property, 0, nil, 4, &value)
            }
        }
        return isMuted(device, side) == muted
    }
}

// MARK: - Deafen: nobody hears you and you hear nobody

@MainActor
final class Deafen {
    private let flag = "deafened"       // survives a crash, so the next launch can undo it
    private var outputs: Set<AudioDeviceID> = []
    private(set) var isOn = false

    /// Returns what could not be silenced, or nil when all went well.
    func turnOn() -> String? {
        let microphones = Audio.microphones()
        let failed = microphones.contains { !Audio.set($0, .input, muted: true) }
        let silenced = silenceSpeaker()
        if failed || !silenced {
            isOn = true
            turnOff()
            return failed ? "This microphone cannot be muted" : "This sound output cannot be muted"
        }
        isOn = true
        UserDefaults.standard.set(true, forKey: flag)
        return nil
    }

    func turnOff() {
        guard isOn else { return }
        isOn = false
        Audio.microphones().forEach { Audio.set($0, .input, muted: false) }
        outputs.forEach { Audio.set($0, .output, muted: false) }
        outputs = []
        UserDefaults.standard.set(false, forKey: flag)
    }

    /// Devices plugged in meanwhile get silenced too.
    func hold() {
        guard isOn else { return }
        for device in Audio.microphones() where !Audio.isMuted(device, .input) { Audio.set(device, .input, muted: true) }
        _ = silenceSpeaker()
    }

    /// Toolbox was killed while deafened: give the sound back.
    func recover() {
        guard UserDefaults.standard.bool(forKey: flag) else { return }
        isOn = true
        if let speaker = Audio.speaker() { outputs.insert(speaker) }
        turnOff()
    }

    /// Output that was already muted is left alone, now and when turning deafen off.
    private func silenceSpeaker() -> Bool {
        guard let speaker = Audio.speaker(), !Audio.isMuted(speaker, .output) else { return true }
        outputs.insert(speaker)
        return Audio.set(speaker, .output, muted: true)
    }
}
