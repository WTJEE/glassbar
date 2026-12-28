// Supertonic 3 speech on Core ML. The steps follow SupertonicTTS from soniqo/speech-swift (Apache License 2.0).
import AVFoundation
import CoreML
import os

/// Where the downloaded model, voice and engine live. Not part of the app or the repository.
let xeraFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Xera")

/// Turns text into 44.1 kHz sound. Not thread safe; `Speaker` calls it from one queue.
final class Synthesizer {
    static let rate = 44100.0
    private static let textLength = 128, channels = 144, chunk = 3072, shortest = 17
    private static let languages: Set<String> = ["en", "ko", "ja", "ar", "bg", "cs", "da", "de", "el", "es", "et", "fi", "fr", "hi", "hr", "hu",
                                                 "id", "it", "lt", "lv", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "tr", "uk", "vi"]

    private let duration, encoder, vector, vocoder: MLModel
    private let table: [Int32]
    private let styleText, styleDuration: MLShapedArray<Float>

    static var installed: Bool {
        FileManager.default.fileExists(atPath: xeraFolder.appendingPathComponent("voice/unicode_indexer.json").path)
    }

    init(voice: String) throws {
        let folder = xeraFolder.appendingPathComponent("voice")
        func model(_ name: String) throws -> MLModel {
            let compiled = folder.appendingPathComponent("compiled/\(name).mlmodelc")
            if !FileManager.default.fileExists(atPath: compiled.path) {
                try FileManager.default.createDirectory(at: compiled.deletingLastPathComponent(), withIntermediateDirectories: true)
                let fresh = try MLModel.compileModel(at: folder.appendingPathComponent("\(name).mlpackage"))
                try FileManager.default.moveItem(at: fresh, to: compiled)
            }
            let settings = MLModelConfiguration()
            settings.computeUnits = .cpuOnly
            return try MLModel(contentsOf: compiled, configuration: settings)
        }
        duration = try model("DurationPredictor")
        encoder = try model("TextEncoder")
        vector = try model("VectorEstimator")
        vocoder = try model("Vocoder")
        table = try JSONDecoder().decode([Int32].self, from: Data(contentsOf: folder.appendingPathComponent("unicode_indexer.json")))

        let style = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("voice_styles/\(voice).json"))) as? [String: Any]
        func numbers(_ key: String, _ shape: [Int]) throws -> MLShapedArray<Float> {
            func flat(_ value: Any) -> [Float] { (value as? [Any])?.flatMap(flat) ?? (value as? NSNumber).map { [$0.floatValue] } ?? [] }
            let values = ((style?[key] as? [String: Any])?["data"]).map(flat) ?? []
            guard values.count == shape.reduce(1, *) else { throw Problem("The voice file is damaged") }
            return MLShapedArray(scalars: values, shape: shape)
        }
        styleText = try numbers("style_ttl", [1, 50, 256])
        styleDuration = try numbers("style_dp", [1, 8, 16])
    }

    private func run(_ model: MLModel, _ output: String, _ inputs: [String: MLMultiArray]) throws -> MLMultiArray {
        let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs.mapValues { MLFeatureValue(multiArray: $0) }))
        guard let array = result.featureValue(for: output)?.multiArrayValue else { throw Problem("The voice model gave no \(output)") }
        return array
    }

    private func clean(_ text: String) -> String {
        let swaps: [Character: String] = ["–": "-", "—": "-", "‑": "-", "“": "\"", "”": "\"", "„": "\"", "‘": "'", "’": "'", "_": " ", "*": "", "#": "",
                                          "[": " ", "]": " ", "|": " ", "/": " ", "@": " at ", "\n": " ", "\t": " "]
        var out = text.filter { character in !character.unicodeScalars.contains { $0.properties.isEmojiPresentation } }.map { swaps[$0] ?? String($0) }.joined()
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        out = out.trimmingCharacters(in: .whitespaces)
        if let last = out.last, !".!?…,;:\")'".contains(last) { out += "." }
        return out.decomposedStringWithCompatibilityMapping
    }

    /// Halves anything too long for the model at the best place near its middle.
    private func pieces(_ text: String) -> [String] {
        let text = clean(text)
        guard text.unicodeScalars.count > Self.textLength - 11 else { return text.isEmpty ? [] : [text] }
        let all = Array(text), middle = all.count / 2
        for marks in [".!?…", ",;:", " "] {
            let cuts = all.indices.filter { marks.contains(all[$0]) && $0 > all.count / 5 && $0 < all.count * 4 / 5 }
            if let cut = cuts.min(by: { abs($0 - middle) < abs($1 - middle) }) {
                return pieces(String(all[...cut])) + pieces(String(all[(cut + 1)...]))
            }
        }
        return pieces(String(all[..<middle])) + pieces(String(all[middle...]))
    }

    func sound(_ text: String, language: String, steps: Int = 8, speed: Float = 1.08) throws -> [Float] {
        let code = Self.languages.contains(language) ? language : "en"
        return try pieces(text).flatMap { try piece("<\(code)>\($0)</\(code)>", steps, speed) + [Float](repeating: 0, count: Int(Self.rate * 0.12)) }
    }

    private func piece(_ text: String, _ steps: Int, _ speed: Float) throws -> [Float] {
        let scalars = text.unicodeScalars.prefix(Self.textLength)
        let padding = Self.textLength - scalars.count
        let ids = scalars.map { Int($0.value) < table.count ? table[Int($0.value)] : -1 } + [Int32](repeating: 0, count: padding)
        let textIDs = MLMultiArray(MLShapedArray<Int32>(scalars: ids, shape: [1, Self.textLength]))
        let textMask = MLMultiArray(MLShapedArray<Float>(scalars: scalars.map { _ in 1 } + [Float](repeating: 0, count: padding), shape: [1, 1, Self.textLength]))
        let style = MLMultiArray(styleText)

        let seconds = MLShapedArray<Float>(converting: try run(duration, "duration", ["text_ids": textIDs, "style_dp": MLMultiArray(styleDuration), "text_mask": textMask]))
            .scalars.first.map { $0 / speed } ?? 0
        guard seconds > 0, seconds.isFinite, seconds < 60 else { return [] }
        let meaning = try run(encoder, "text_emb", ["text_ids": textIDs, "style_ttl": style, "text_mask": textMask])

        let samples = Int(Double(seconds) * Self.rate)
        let filled = max(1, (samples + Self.chunk - 1) / Self.chunk), length = max(filled, Self.shortest)
        let mask = (0..<length).map { $0 < filled ? Float(1) : 0 }
        let noise = (0..<Self.channels).flatMap { _ in
            mask.map { $0 * sqrtf(-2 * logf(.random(in: Float.leastNormalMagnitude...1))) * cosf(2 * .pi * .random(in: 0...1)) }
        }
        var latent = MLMultiArray(MLShapedArray<Float>(scalars: noise, shape: [1, Self.channels, length]))
        let latentMask = MLMultiArray(MLShapedArray<Float>(scalars: mask, shape: [1, 1, length]))
        let total = MLMultiArray(MLShapedArray<Float>(scalars: [Float(steps)], shape: [1]))
        for step in 0..<steps {
            latent = try run(vector, "denoised_latent", [
                "noisy_latent": latent, "text_emb": meaning, "style_ttl": style, "latent_mask": latentMask, "text_mask": textMask,
                "current_step": MLMultiArray(MLShapedArray<Float>(scalars: [Float(step)], shape: [1])), "total_step": total,
            ])
        }
        let wave = MLShapedArray<Float>(converting: try run(vocoder, "wav", ["latent": latent])).scalars
        return Array(wave.prefix(min(samples, Self.chunk * filled)))
    }
}

/// The microphone and the speaker of one conversation, in one engine, so the Mac removes her own voice from what it hears
/// and you can talk over her. Other sound, like music, is turned down only a little while it runs.
@MainActor
final class Line {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private let relay = Relay()
    static let voiceFormat = AVAudioFormat(standardFormatWithSampleRate: Synthesizer.rate, channels: 1)!

    /// Hands the microphone's sound to whoever listens now, on the audio thread.
    final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private var sink: ((AVAudioPCMBuffer) -> Void)?
        func set(_ new: ((AVAudioPCMBuffer) -> Void)?) { lock.lock(); sink = new; lock.unlock() }
        func send(_ buffer: AVAudioPCMBuffer) { lock.lock(); let current = sink; lock.unlock(); current?(buffer) }
    }

    var format: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: engine.inputNode.outputFormat(forBus: 0).sampleRate, channels: 1)! }

    func start() throws {
        // Voice processing joins both ends, so both must exist before it is turned on.
        _ = engine.outputNode
        _ = engine.inputNode
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Self.voiceFormat)
        try engine.inputNode.setVoiceProcessingEnabled(true)
        engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        Self.tap(engine, relay)
        engine.prepare()
        try engine.start()
        player.play()
    }

    private nonisolated static func tap(_ engine: AVAudioEngine, _ relay: Relay) {
        let natural = engine.inputNode.outputFormat(forBus: 0)
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: natural.sampleRate, channels: 1) else { return }
        // The cleaned voice is the first channel; the others are the raw microphones.
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: natural) { buffer, _ in
            guard let source = buffer.floatChannelData?[0], let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength) else { return }
            out.frameLength = buffer.frameLength
            out.floatChannelData![0].update(from: source, count: Int(buffer.frameLength))
            relay.send(out)
        }
    }

    func listen(_ sink: ((AVAudioPCMBuffer) -> Void)?) { relay.set(sink) }

    /// For checks: sound from a file instead of the microphone.
    func pretend(_ buffer: AVAudioPCMBuffer) { relay.send(buffer) }

    func stop() {
        relay.set(nil)
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        try? engine.inputNode.setVoiceProcessingEnabled(false)
    }
}

/// Speaks sentences one after another, starting with the first while the next are still being made.
/// Falls back to the system voice when Supertonic is not there. Lets go of the model when it has been quiet for a while.
@MainActor
final class Speaker {
    private let queue = DispatchQueue(label: "local.toolbox.voice", qos: .userInitiated)
    private let system = Reader()
    private let box = Box()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var waiting = 0
    private var round = 0
    private var unload: DispatchWorkItem?
    /// When you stopped talking: the time until her first sound goes to the system log, without any words.
    var since: Date?
    /// During a conversation she speaks through its line.
    var line: Line?
    /// What she is saying now, to tell her own echo from your words.
    private(set) var saying = ""

    /// Touched only on `queue`.
    private final class Box { var synthesizer: Synthesizer? }

    static var voice: String { UserDefaults.standard.string(forKey: "voice") ?? "F1" }
    var isSpeaking: Bool { waiting > 0 || system.isSpeaking }

    func prepare() {
        guard Synthesizer.installed else { return }
        unload?.cancel()
        let name = Self.voice
        queue.async { [box] in if box.synthesizer == nil { box.synthesizer = try? Synthesizer(voice: name) } }
    }

    func say(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard Synthesizer.installed else { return system.read(text) }
        prepare()
        waiting += 1
        saying += " " + text
        let number = round, code = language(of: text)
        queue.async { [box] in
            let sound = (try? box.synthesizer?.sound(text, language: code)) ?? []
            Task { @MainActor in self.play(sound, number) }
        }
    }

    init() {
        // New headphones or another change of device stop the engine, and its "finished" never comes.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            let changed = note.object as? AVAudioEngine
            MainActor.assumeIsolated {
                guard let self, let engine = self.engine, engine === changed, !engine.isRunning else { return }
                _ = self.stop()
            }
        }
    }

    private func play(_ sound: [Float], _ number: Int) {
        guard number == round else { return }
        guard !sound.isEmpty, let format = AVAudioFormat(standardFormatWithSampleRate: Synthesizer.rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sound.count)) else { return finished(number) }
        buffer.frameLength = buffer.frameCapacity
        sound.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: sound.count) }
        if let line {
            if !line.player.isPlaying { line.player.play() }
            if let since { Logger(subsystem: "local.toolbox", category: "xera").notice("first sound after \(Int(Date().timeIntervalSince(since) * 1000)) ms") }
            since = nil
            line.player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in Task { @MainActor in self.finished(number) } }
            return
        }
        do {
            if engine == nil {
                let engine = AVAudioEngine(), player = AVAudioPlayerNode()
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                try engine.start()
                player.play()
                self.engine = engine
                self.player = player
            }
        } catch { return finished(number) }
        if let since { Logger(subsystem: "local.toolbox", category: "xera").notice("first sound after \(Int(Date().timeIntervalSince(since) * 1000)) ms") }
        since = nil
        player?.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            Task { @MainActor in self.finished(number) }
        }
    }

    private func finished(_ number: Int) {
        guard number == round else { return }
        waiting -= 1
        if waiting == 0 { rest() }
    }

    private func rest() {
        saying = ""
        line?.player.stop()
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        let work = DispatchWorkItem { [queue, box] in queue.async { box.synthesizer = nil } }
        unload?.cancel()
        unload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
    }

    /// True when it was speaking.
    func stop() -> Bool {
        let was = isSpeaking
        round += 1
        waiting = 0
        _ = system.stop()
        rest()
        return was
    }
}
