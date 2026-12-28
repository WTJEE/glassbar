import AppKit
import AVFoundation
import Carbon.HIToolbox
import NaturalLanguage
import Speech

// MARK: - Talking to the app in front

@MainActor
enum Typing {
    private static func press(_ key: Int) async {
        // The shortcut that brought us here may still be held down.
        for _ in 0..<40 where !CGEventSource.flagsState(.combinedSessionState).isDisjoint(with: [.maskControl, .maskAlternate, .maskShift]) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
    }

    /// Puts the text where the cursor is. It stays on the clipboard too.
    static func insert(_ text: String) async {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        if AXIsProcessTrusted() { await press(kVK_ANSI_V) }
    }

    static func selection() async -> String? {
        if let text = selectedTextDirectly() { return text }
        // Discord, Claude and other web based apps answer only to ⌘C. Put the old text back afterwards.
        let board = NSPasteboard.general
        let before = board.changeCount, old = board.string(forType: .string)
        await press(kVK_ANSI_C)
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(25))
            guard board.changeCount != before else { continue }
            let text = board.string(forType: .string)
            if let old {
                board.clearContents()
                board.setString(old, forType: .string)
            }
            return text?.isEmpty == false ? text : nil
        }
        return nil
    }
}

// MARK: - Actions on selected text

func language(of text: String) -> String {
    let recognizer = NLLanguageRecognizer()
    recognizer.languageHints = [.polish: 0.4, .english: 0.3, .german: 0.2]
    recognizer.processString(text)
    return recognizer.dominantLanguage?.rawValue ?? "en"
}

/// Replaces every misspelled word with macOS's first suggestion.
@MainActor
func fixSpelling(_ text: String) -> String {
    let checker = NSSpellChecker.shared
    let wanted = language(of: text)
    let code = checker.availableLanguages.first { $0 == wanted } ?? checker.availableLanguages.first { $0.hasPrefix(wanted) } ?? "en"
    var result = text as NSString
    var from = 0
    while from < result.length {
        let bad = checker.checkSpelling(of: result as String, startingAt: from, language: code, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
        guard bad.length > 0 else { break }
        let word = result.substring(with: bad)
        let fixed = checker.correction(forWordRange: bad, in: result as String, language: code, inSpellDocumentWithTag: 0)
            ?? checker.guesses(forWordRange: bad, in: result as String, language: code, inSpellDocumentWithTag: 0)?.first ?? word
        result = result.replacingCharacters(in: bad, with: fixed) as NSString
        from = bad.location + (fixed as NSString).length
    }
    return result as String
}

@MainActor
final class Reader {
    private let voice = AVSpeechSynthesizer()
    var isSpeaking: Bool { voice.isSpeaking }

    /// Returns true when it was already reading and has been stopped.
    func stop() -> Bool { voice.isSpeaking && voice.stopSpeaking(at: .immediate) }

    func read(_ text: String) {
        let speech = AVSpeechUtterance(string: text)
        let code = language(of: text)
        speech.voice = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(code) }
            .max { $0.quality.rawValue < $1.quality.rawValue }
        voice.speak(speech)
    }
}

/// A plain native menu next to the pointer.
@MainActor
final class TextMenu: NSObject {
    private var actions: [() -> Void] = []

    func show(_ title: String, _ sections: [[(name: String, symbol: String, run: () -> Void)]]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: title))
        actions = []
        for (index, section) in sections.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for entry in section {
                let number = actions.count + 1
                let item = NSMenuItem(title: entry.name, action: #selector(run), keyEquivalent: number < 10 ? "\(number)" : "")
                item.keyEquivalentModifierMask = []
                item.image = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil)
                item.target = self
                item.tag = actions.count
                menu.addItem(item)
                actions.append(entry.run)
            }
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func run(_ item: NSMenuItem) { actions[item.tag]() }
}

/// Opens a new chat in the Claude app with the question filled in. Nothing is sent until you press Return there.
@MainActor
func askClaude(_ request: String, _ text: String) {
    var link = URLComponents(string: "claude://claude.ai/new")!
    link.queryItems = [URLQueryItem(name: "q", value: request + "\n\n" + text)]
    if let url = link.url { NSWorkspace.shared.open(url) }
}

// MARK: - Dictation, on this Mac

@MainActor
final class Dictation {
    enum State {
        case ready, needsDownload, unsupported
    }

    private var analyzer: SpeechAnalyzer?
    private var engine: AVAudioEngine?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var reading: Task<String, Error>?
    private var line: Line?
    var isOn: Bool { analyzer != nil }
    private let ear = Ear()
    /// Since the last sound loud enough to be a voice.
    var quiet: TimeInterval { Date().timeIntervalSince(ear.lastVoice) }

    var lastVoice: Date { ear.lastVoice }
    var summary: String { "engine running \(engine?.isRunning == true), buffers \(ear.buffers), loudest \(ear.loudest), quiet level \(ear.floor)" }

    private final class Ear: @unchecked Sendable {
        var lastVoice = Date()
        private(set) var floor: Float = 0.001, buffers = 0, loudest: Float = 0

        func hear(_ buffer: AVAudioPCMBuffer) {
            buffers += 1
            guard let data = buffer.floatChannelData?[0] else { return }
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
            let level = sqrtf(sum / Float(max(1, buffer.frameLength)))
            loudest = max(loudest, level)
            if level > max(0.0012, floor * 2.2) { lastVoice = Date() }
            floor += (level - floor) * (level < floor ? 0.3 : 0.01)
        }
    }

    private static func transcriber(_ locale: String) -> DictationTranscriber {
        DictationTranscriber(locale: Locale(identifier: locale), preset: .progressiveLongDictation)
    }

    static func state(_ locale: String) async -> State {
        // The inventory calls a language "not installed" until this app has used it once, even when macOS has it.
        let there = await DictationTranscriber.installedLocales.map { $0.identifier(.bcp47) }
        if there.contains(locale) { return .ready }
        return switch await AssetInventory.status(forModules: [transcriber(locale)]) {
        case .installed: .ready
        case .unsupported: .unsupported
        default: .needsDownload
        }
    }

    static func download(_ locale: String) async throws {
        try await AssetInventory.assetInstallationRequest(supporting: [transcriber(locale)])?.downloadAndInstall()
    }

    /// `heard` gets the text so far every time it grows.
    private static func collect(_ transcriber: DictationTranscriber, _ heard: @escaping @MainActor (String) -> Void) -> Task<String, Error> {
        Task {
            var sure = ""
            for try await result in transcriber.results {
                let piece = String(result.text.characters)
                if result.isFinal { sure += piece }
                heard(result.isFinal ? sure : sure + piece)
            }
            return sure.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// `ready` is waited for after the recognizer is prepared and before the microphone opens.
    func start(_ locale: String, line: Line? = nil, ready: @MainActor () async throws -> Void = {}, heard: @escaping @MainActor (String) -> Void) async throws {
        let transcriber = Self.transcriber(locale)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw Problem("Dictation is not available") }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        reading = Self.collect(transcriber, heard)
        do {
            try await analyzer.start(inputSequence: stream)
            try await ready()
        } catch {
            input.finish()
            await analyzer.cancelAndFinishNow()
            throw error
        }
        if let line {
            let natural = line.format
            guard natural.sampleRate > 0, let converter = AVAudioConverter(from: natural, to: format) else {
                input.finish()
                await analyzer.cancelAndFinishNow()
                throw Problem("No microphone")
            }
            converter.downmix = true
            ear.lastVoice = Date()
            let ear = ear
            line.listen { buffer in Self.feed(buffer, natural, converter, format, input, ear) }
            self.line = line
            self.analyzer = analyzer
            self.input = input
            return
        }
        let engine = AVAudioEngine()
        let natural = engine.inputNode.outputFormat(forBus: 0)
        guard natural.sampleRate > 0, let converter = AVAudioConverter(from: natural, to: format) else {
            input.finish()
            await analyzer.cancelAndFinishNow()
            throw Problem("No microphone")
        }
        ear.lastVoice = Date()
        Self.tap(engine, natural, converter, format, input, ear)
        do { try engine.start() } catch {
            input.finish()
            await analyzer.cancelAndFinishNow()
            throw error
        }
        self.analyzer = analyzer
        self.engine = engine
        self.input = input
    }

    /// Called on the audio thread, so it must not belong to the main actor.
    private nonisolated static func tap(_ engine: AVAudioEngine, _ natural: AVAudioFormat, _ converter: AVAudioConverter,
                                        _ format: AVAudioFormat, _ input: AsyncStream<AnalyzerInput>.Continuation, _ ear: Ear) {
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: natural) { buffer, _ in feed(buffer, natural, converter, format, input, ear) }
    }

    private nonisolated static func feed(_ buffer: AVAudioPCMBuffer, _ natural: AVAudioFormat, _ converter: AVAudioConverter,
                                         _ format: AVAudioFormat, _ input: AsyncStream<AnalyzerInput>.Continuation, _ ear: Ear) {
            ear.hear(buffer)
            let room = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / natural.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return }
            var given = false
            converter.convert(to: out, error: nil) { _, status in
                status.pointee = given ? .noDataNow : .haveData
                given = true
                return given && status.pointee == .haveData ? buffer : nil
            }
            if out.frameLength > 0 { input.yield(AnalyzerInput(buffer: out)) }
    }

    func stop() async throws -> String {
        guard let analyzer else { return "" }
        self.analyzer = nil
        line?.listen(nil)
        line = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        input?.finish()
        input = nil
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let text = try await reading?.value ?? ""
        reading = nil
        return text
    }

    /// For checking recognition without a microphone.
    static func transcribe(_ file: URL, _ locale: String) async throws -> String {
        let transcriber = transcriber(locale)
        let task = collect(transcriber) { _ in }
        let analyzer = try await SpeechAnalyzer(inputAudioFile: AVAudioFile(forReading: file), modules: [transcriber], finishAfterFile: true)
        defer { _ = analyzer }
        return try await task.value
    }
}
