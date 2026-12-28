import AppKit
import AVFoundation
import CoreAudio
import Speech

/// Finds two claps. Works on 5 ms slices of loudness, so it costs almost nothing.
struct ClapDetector {
    private var floor: Float = 0.01
    private var time = 0.0
    private var loud = 0                // slices the current bang has lasted
    private var peak: Float = 0
    private var claps: [Double] = []
    private var lastLoud = -1.0

    /// Returns true once, when the second clap has been followed by a moment of quiet.
    mutating func feed(_ level: Float, _ slice: Double) -> Bool {
        time += slice
        let limit = max(0.05, floor * 8)
        if level > limit {
            loud += 1
            peak = max(peak, level)
        } else if loud > 0 {
            // A clap is over in a blink; speech and music are not.
            let short = Double(loud) * slice < 0.07
            let began = time - Double(loud) * slice
            if short { claps.append(began) } else { claps = [] }
            lastLoud = time
            loud = 0
            peak = 0
        }
        if loud == 0 { floor += (min(level, 0.1) - floor) * 0.01 }
        // One clap may ring twice.
        if claps.count >= 2, claps[claps.count - 1] - claps[claps.count - 2] < 0.1 { claps.removeLast() }
        claps.removeAll { time - $0 > 1.4 }
        guard claps.count >= 2, time - lastLoud > 0.35 else { return false }
        // Three or more is applause or a game, not a call.
        guard claps.count == 2 else { claps = []; return false }
        let gap = claps[1] - claps[0]
        claps = []
        return (0.15...0.75).contains(gap)
    }
}

/// Waits for "Cześć Xera" or two claps. The microphone stays open for that, which macOS shows with its orange dot.
/// Nothing is kept: only the first moments of something said are turned into text, on this Mac, and dropped.
@MainActor
final class WakeListener {
    /// Text spoken after the name, or an empty string.
    var called: (String) -> Void = { _ in }
    private(set) var isOn = false
    private var engine: AVAudioEngine?
    var hasStalled: Bool { isOn && engine?.isRunning != true }
    private let ear = Ear()
    private var checking = false
    /// Set only by checks.
    var trace: ((String) -> Void)?

    /// Lives on the audio thread.
    private final class Ear: @unchecked Sendable {
        private var claps = ClapDetector()
        private var floor: Float = 0.001
        private var recent: [AVAudioPCMBuffer] = []
        private var talk: [AVAudioPCMBuffer] = []
        private var talking = false, quiet = 0.0, length = 0.0
        var clapped: () -> Void = {}
        var heardBuffers = 0, speechBuffers = 0, loudest: Float = 0
        var summary: String { "buffers \(heardBuffers), with speech \(speechBuffers), loudest \(loudest), quiet level \(floor)" }
        var said: ([AVAudioPCMBuffer]) -> Void = { _ in }

        func hear(_ buffer: AVAudioPCMBuffer) {
            guard let samples = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength), rate = buffer.format.sampleRate, step = max(1, Int(rate * 0.005))
            var sum: Float = 0, hit = false
            var start = 0
            while start + step <= count {
                var peak: Float = 0
                for i in start..<(start + step) {
                    let value = abs(samples[i])
                    peak = max(peak, value)
                    sum += value * value
                }
                if claps.feed(peak, 0.005) { hit = true }
                start += step
            }
            if hit { clapped() }

            let level = sqrtf(sum / Float(max(1, count))), seconds = Double(count) / rate
            let speech = level > max(0.0012, floor * 2)
            // Follows the quiet moments: down at once, up slowly, so lasting noise does not count as one endless sentence.
            floor += (level - floor) * (level < floor ? 0.3 : 0.01)
            heardBuffers += 1
            loudest = max(loudest, level)
            if speech { speechBuffers += 1 }
            if talking {
                length += seconds
                quiet = speech ? 0 : quiet + seconds
                talk.append(buffer)
                if quiet > 0.6 {
                    if length > 0.9 { said(talk) }
                    talking = false
                    talk = []
                } else if length > 5 {
                    // Over music there is no pause to wait for. The last second stays, in case the name was cut.
                    said(talk)
                    talk = Array(talk.suffix(Int(1 / max(seconds, 0.01))))
                    length = 1
                }
            } else if speech {
                talking = true
                quiet = 0
                length = seconds
                talk = recent + [buffer]
            }
            recent.append(buffer)
            if recent.count > 4 { recent.removeFirst() }
        }
    }

    func start() {
        guard !isOn, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let engine = AVAudioEngine()
        // The Mac's own microphone: opening a headset's would drop its music to phone quality.
        if var device = Audio.builtInMicrophone(), let unit = engine.inputNode.audioUnit {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return }
        ear.clapped = {
            Task { @MainActor [weak self] in
                // Keys and the trackpad knock right next to the microphone.
                let kinds: [CGEventType] = [.keyDown, .keyUp, .leftMouseDown, .leftMouseUp]
                guard kinds.allSatisfy({ CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) > 1.8 }) else { return }
                self?.wake("")
            }
        }
        ear.said = { sound in Task { @MainActor [weak self] in await self?.check(sound) } }
        Self.tap(engine, format, ear)
        do { try engine.start() } catch { return }
        self.engine = engine
        isOn = true
    }

    private nonisolated static func tap(_ engine: AVAudioEngine, _ format: AVAudioFormat, _ ear: Ear) {
        engine.inputNode.installTap(onBus: 0, bufferSize: 4800, format: format) { buffer, _ in ear.hear(buffer) }
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        isOn = false
    }

    /// For checks: waits with the real microphone and tells how it was called.
    static func live(_ seconds: Double) async -> String {
        let listener = WakeListener(), begun = Date()
        var calls: [String] = []
        listener.called = { calls.append(String(format: "called at %.1f s", Date().timeIntervalSince(begun)) + ($0.isEmpty ? "" : ", with more words")) }
        listener.trace = { calls.append(String(format: "%.1f s ", Date().timeIntervalSince(begun)) + $0) }
        listener.start()
        let on = listener.isOn
        try? await Task.sleep(for: .seconds(seconds))
        calls.append(listener.ear.summary)
        listener.stop()
        return "listening: \(on)\n" + calls.joined(separator: "\n")
    }

    /// For checks: what the microphone delivers, as numbers.
    static func measure(_ seconds: Double) async -> String {
        final class Levels: @unchecked Sendable { var all: [Float] = [], shape = "" }
        let levels = Levels(), engine = AVAudioEngine()
        var lines = ["before: \(engine.inputNode.outputFormat(forBus: 0))"]
        if var device = Audio.builtInMicrophone(), let unit = engine.inputNode.audioUnit {
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size))
            lines.append("built-in device \(device), status \(status), muted \(Audio.isMuted(device, .input))")
        }
        let format = engine.inputNode.outputFormat(forBus: 0)
        lines.append("after: \(format), hardware: \(engine.inputNode.inputFormat(forBus: 0))")
        measureTap(engine, format) { buffer in
            guard let data = buffer.floatChannelData else { return }
            let count = Int(buffer.frameLength)
            levels.shape = "\(count) frames, \(buffer.format.channelCount) channels"
            var sum: Float = 0
            for i in 0..<count { sum += data[0][i] * data[0][i] }
            levels.all.append(sqrtf(sum / Float(max(1, count))))
        }
        do { try engine.start() } catch { return lines.joined(separator: "\n") + "\nstart failed: \(error)" }
        try? await Task.sleep(for: .seconds(seconds))
        engine.stop()
        lines.append("\(levels.shape), buffers \(levels.all.count)")
        lines.append(levels.all.map { String(format: "%.4f", $0) }.joined(separator: " "))
        return lines.joined(separator: "\n")
    }

    private nonisolated static func measureTap(_ engine: AVAudioEngine, _ format: AVAudioFormat, _ hear: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        engine.inputNode.installTap(onBus: 0, bufferSize: 4800, format: format) { buffer, _ in hear(buffer) }
    }

    private func wake(_ rest: String) { if isOn { called(rest) } }

    private func check(_ sound: [AVAudioPCMBuffer]) async {
        trace?("heard \(sound.count) buffers, busy \(checking)")
        guard isOn, !checking else { return }
        checking = true
        defer { checking = false }
        let locale = UserDefaults.standard.string(forKey: "dictation") ?? "pl-PL"
        guard let text = try? await Dictation.transcribe(sound, locale) else { trace?("recognition failed"); return }
        trace?("text: \(text)")
        if let rest = Self.afterName(text) {
            wake(rest)
        } else if Self.isGreeting(text), !Audio.othersUseSound(besidesMusic: text.contains(" ")) {
            wake("")
        }
    }

    private nonisolated static func plainWords(_ text: String) -> [String] {
        text.split(separator: " ").map { Understanding.plain(String($0)).filter(\.isLetter) }
    }

    private nonisolated static let greetings: Set<String> = ["czesc", "hej", "hejka", "hey", "ej", "siema", "siemka", "siemano", "halo", "yo", "witaj", "ok", "okej", "hi", "hello"]

    /// What follows "Xera", however the recognizer spelled it. Nil when she was not called.
    nonisolated static func afterName(_ text: String) -> String? {
        let words = text.split(separator: " ").map(String.init), plain = plainWords(text)
        for index in plain.indices {
            for length in [1, 2] where index + length <= plain.count {
                let heard = plain[index..<(index + length)].joined()
                let exact = ["xera", "ksera"].contains(heard)
                // Words that merely sound like her name count only right after a greeting.
                let greeted = index > 0 && greetings.contains(plain[index - 1])
                let close = heard.count >= 3 && ["xera", "ksera", "ksero", "sera", "hera", "kseria", "sara"].contains { distance($0, heard) <= 1 }
                guard exact && index < 3 || greeted && (exact || close) else { continue }
                return words.dropFirst(index + length).joined(separator: " ").trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
            }
        }
        return nil
    }

    /// "Cześć, co tam?" said to nobody in particular.
    nonisolated static func isGreeting(_ text: String) -> Bool {
        var words = plainWords(text)
        if words.first == "no" { words.removeFirst() }
        guard let first = words.first, words.count <= 5, greetings.subtracting(["ok", "okej", "ej", "yo"]).contains(first) else { return false }
        let rest = words.dropFirst().joined(separator: " ")
        return ["", "co tam", "co tam u ciebie", "co tam u ciebie slychac", "co u ciebie", "co u ciebie slychac", "co tam slychac", "co slychac", "jak tam", "jestes", "jestes tam", "slyszysz mnie", "whats up", "how are you"].contains(rest)
    }

    private nonisolated static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in a.indices {
            var corner = row[0]
            row[0] = i + 1
            for j in b.indices {
                let next = min(row[j] + 1, row[j + 1] + 1, corner + (a[i] == b[j] ? 0 : 1))
                corner = row[j + 1]
                row[j + 1] = next
            }
        }
        return row[b.count]
    }
}

extension Dictation {
    /// Recognizes a short piece of sound that is already here.
    static func transcribe(_ sound: [AVAudioPCMBuffer], _ locale: String) async throws -> String {
        guard let natural = sound.first?.format else { return "" }
        let transcriber = DictationTranscriber(locale: Locale(identifier: locale), preset: .progressiveLongDictation)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let converter = AVAudioConverter(from: natural, to: format) else { return "" }
        let context = AnalysisContext()
        context.contextualStrings[.general] = ["Xera", "Cześć Xera", "Hej Xera"]
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.setContext(context)
        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let reading = Task {
            var text = ""
            for try await result in transcriber.results where result.isFinal { text += String(result.text.characters) }
            return text
        }
        try await analyzer.start(inputSequence: stream)
        // A quiet voice from across the room is made as loud as a near one.
        var peak: Float = 0
        for buffer in sound { if let data = buffer.floatChannelData?[0] { for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(data[i])) } } }
        let gain = min(30, 0.5 / max(peak, 0.001))
        for buffer in sound { if let piece = converted(buffer, converter, format) { amplify(piece, gain); input.yield(AnalyzerInput(buffer: piece)) } }
        input.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await reading.value
    }

    private static func amplify(_ buffer: AVAudioPCMBuffer, _ gain: Float) {
        let count = Int(buffer.frameLength)
        if let data = buffer.floatChannelData?[0] {
            for i in 0..<count { data[i] = max(-1, min(1, data[i] * gain)) }
        } else if let data = buffer.int16ChannelData?[0] {
            for i in 0..<count { data[i] = Int16(max(-32767, min(32767, Float(data[i]) * gain))) }
        }
    }

    nonisolated static func converted(_ buffer: AVAudioPCMBuffer, _ converter: AVAudioConverter, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let room = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return nil }
        var given = false
        converter.convert(to: out, error: nil) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        return out.frameLength > 0 ? out : nil
    }
}
