import AppKit
import AVFoundation
import os
import Carbon.HIToolbox
import SwiftUI
import ServiceManagement

// MARK: - State

@MainActor
final class Model: ObservableObject {
    @Published var deafened = false
    @Published var search = ""
    @Published var status: String?

    let clipboard = Clipboard()
    let deafen = Deafen()
    var changed: () -> Void = {}
    var closePanel: () -> Void = {}
    private var capturing = false
    private var hud: NSPanel?
    private var hudNumber = 0

    func toggleDeafen() {
        if deafen.isOn {
            deafen.turnOff()
            flash("Undeafened", "headphones")
        } else if let problem = deafen.turnOn() {
            flash(problem, "exclamationmark.triangle.fill")
        } else {
            flash("Deafened: mic and sound off", "headphones.slash")
        }
        deafened = deafen.isOn
        updateWake()
        changed()
    }

    // MARK: Sound, icons, windows

    let mixer = Mixer()
    let hider = Hider()

    func toggleIcons() {
        guard Hider.available else { return flash("Not possible on this macOS", "menubar.rectangle") }
        guard !hider.chosen.isEmpty else { return flash("Pick icons to hide first, under Icons", "menubar.rectangle") }
        hider.set(!hider.on)
        flash(hider.on ? "Icons hidden" : "Icons shown", hider.on ? "eye.slash.fill" : "eye.fill")
    }

    func tile(_ place: Tiling.Place) {
        guard canControlApps() else { return }
        if !Tiling.move(place) { flash("This window cannot be moved", "macwindow") }
    }

    // MARK: Dictation

    @Published var dictating = false
    private let dictation = Dictation()
    private var preparing = false
    private var askedToType = false

    var dictationLocale: String { UserDefaults.standard.string(forKey: "dictation") ?? "pl-PL" }

    func toggleDictation() {
        guard !preparing else { return }
        closePanel()
        wake.stop()
        preparing = true
        Task {
            defer { preparing = false; updateWake() }
            do {
                if dictation.isOn {
                    let text = try await dictation.stop()
                    setDictating(false)
                    guard !text.isEmpty else { return flash("Heard nothing", "mic.slash.fill") }
                    let typed = AXIsProcessTrusted()
                    await Typing.insert(text)
                    flash(typed ? "Done" : "Text copied, press ⌘V", "checkmark.circle.fill")
                    return
                }
                guard !talking else { return flash("The assistant is listening", "waveform") }
                let locale = dictationLocale
                guard try await canListen(locale) else { return }
                if !askedToType { askedToType = true; _ = canControlApps() }     // so the text can be typed for you
                try await dictation.start(locale) { [weak self] text in
                    guard let self, self.dictating else { return }
                    self.flash(String(text.suffix(90)), "waveform", stays: true)
                }
                setDictating(true)
                flash("Listening… ⌃⌥D to finish", "mic.fill", stays: true)
            } catch {
                _ = try? await dictation.stop()
                setDictating(false)
                flash(error.localizedDescription, "exclamationmark.triangle.fill")
            }
        }
    }

    private func setDictating(_ on: Bool) {
        dictating = on
        updateWake()
        changed()
    }

    private func offerDownload(_ locale: String) -> Bool {
        let name = Locale(identifier: "en").localizedString(forIdentifier: locale) ?? locale
        let alert = NSAlert()
        alert.messageText = "Download \(name) for dictation?"
        alert.informativeText = "macOS gets the speech model from Apple once. After that dictation works offline."
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Asks for what listening needs. False when something is missing; the reason is on the screen by then.
    private func canListen(_ locale: String) async throws -> Bool {
        guard !deafen.isOn else { flash("Undeafen first, the mic is off", "headphones.slash"); return false }
        switch await Dictation.state(locale) {
        case .unsupported:
            flash("This language is not supported", "exclamationmark.triangle.fill")
            return false
        case .needsDownload:
            guard offerDownload(locale) else { return false }
            flash("Downloading the language…", "arrow.down.circle.fill", stays: true)
            try await Dictation.download(locale)
            flash("Ready, press the shortcut again", "checkmark.circle.fill")
            return false
        case .ready: break
        }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            flash("Allow the microphone for Toolbox", "mic.slash.fill")
            return false
        }
        return true
    }

    // MARK: Xera

    @Published var talking = false
    private let brain = Brain()         // Apple's small model, when Gemma is not installed
    private let xera = Xera()
    private let speaker = Speaker()
    private let wake = WakeListener()
    private var conversation: Task<Void, Never>?
    private var line: Line?
    private var heard = (text: "", at: Date())
    private var apps: [InstalledApp] = []
    private var pending: (text: String, chat: Discord.Chat, at: Date)?
    private var polish: Bool { dictationLocale.hasPrefix("pl") }

    var listensForName: Bool { UserDefaults.standard.object(forKey: "listensForName") as? Bool ?? false }

    func startUp() {
        Gemma.cleanUp()
        wake.called = { [weak self] rest in self?.talk(first: rest) }
        // Choosing the microphone sends this too, so only an engine that really stopped is started again.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { if self?.wake.hasStalled == true { self?.restartWake() } }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.restartWake() }
        }
        updateWake()
    }

    private func restartWake() {
        wake.stop()
        updateWake()
    }

    func shutDown() {
        xera.gemma.stop()
        wake.stop()
    }

    /// The name is listened for only when nothing else needs the microphone.
    func updateWake() {
        if listensForName, !talking, !dictating, !preparing, !deafen.isOn { wake.start() } else { wake.stop() }
    }

    func toggleAssistant() {
        closePanel()
        if talking {
            conversation?.cancel()
            _ = speaker.stop()
        } else {
            talk(first: "")
        }
    }

    /// Goes on until you stay silent, say goodbye or press the shortcut again.
    private func talk(first: String) {
        guard !talking else { return }
        guard !dictating, !preparing else { return flash("Finish dictating first", "mic.fill") }
        talking = true
        wake.stop()
        speaker.since = nil
        conversation = Task {
            do {
                if try await canListen(dictationLocale) {
                    changed()
                    let line = Line()
                    do {
                        try line.start()
                        self.line = line
                        speaker.line = line
                    } catch {
                        line.stop()
                    }
                    // Both load while she greets you.
                    speaker.prepare()
                    if Gemma.installed { Task { try? await xera.gemma.start() } }
                    var next: String? = first
                    if first.isEmpty {
                        flash("Xera", "waveform", stays: true)
                        say("Cześć! W czym mogę pomóc?", "Hi! How can I help?")
                        next = try await listen()?.text
                    }
                    while let text = next {
                        if isGoodbye(text) {
                            say("Jasne, do usłyszenia!", "Sure, talk to you later!")
                            break
                        }
                        // She thinks and answers while it keeps listening, so you can go on or cut in.
                        let work = Task { @MainActor [weak self] in
                            guard let self else { return }
                            do { try await self.handle(text, aloud: true) } catch is CancellationError {
                            } catch {
                                guard !Task.isCancelled else { return }
                                self.flash(error.localizedDescription, "exclamationmark.triangle.fill")
                                self.say("Nie udało się. Szczegóły masz na ekranie.", "That did not work. The details are on the screen.")
                            }
                        }
                        let result = try await listen(during: work)
                        if let result, result.continued {
                            // You were not done: both parts are one thing.
                            work.cancel()
                            _ = speaker.stop()
                            xera.memory.forget(question: text)
                            await work.value
                            next = text + " " + result.text
                        } else {
                            await work.value
                            next = result?.text
                        }
                    }
                    while speaker.isSpeaking { try await Task.sleep(for: .milliseconds(100)) }
                }
            } catch is CancellationError {
            } catch {
                flash(error.localizedDescription, "exclamationmark.triangle.fill")
            }
            if dictation.isOn { _ = try? await dictation.stop() }
            _ = speaker.stop()
            speaker.line = nil
            line?.stop()
            line = nil
            talking = false
            changed()
            updateWake()
        }
    }

    private func say(_ polishText: String, _ english: String) { speaker.say(polish ? polishText : english) }

    private func isGoodbye(_ text: String) -> Bool {
        let words = Understanding.plain(text).split { !$0.isLetter }.map(String.init)
        guard words.count <= 4 else { return false }
        return ["dzieki", "dziekuje", "to tyle", "to wszystko", "nic", "pa", "na razie", "thanks", "bye", "nothing"].contains { (" " + words.joined(separator: " ") + " ").contains(" \($0) ") }
    }

    /// An answer begun while you may still be talking. Nothing of it is heard or done until you have finished.
    private final class Guess {
        let text: String
        var task: Task<Xera.Reply, Error>?
        private var early: [String] = []
        private var sink: (@MainActor (String) -> Void)?

        init(_ text: String) { self.text = text }

        @MainActor func add(_ sentence: String) { if let sink { sink(sentence) } else { early.append(sentence) } }
        @MainActor func use(_ sink: @escaping @MainActor (String) -> Void) {
            early.forEach(sink)
            early = []
            self.sink = sink
        }

        static func plain(_ text: String) -> String { Understanding.plain(text).filter { $0.isLetter || $0.isNumber } }
    }
    private var guess: Guess?

    private func think(ahead text: String) {
        let text = Understanding.fixNames(text)
        guard Gemma.installed, pending == nil, guess?.text != text, case .chat(let question)? = Understanding.commands(text, apps).first,
              Understanding.commands(text, apps).count == 1, !ScreenReader.needed(text) else { return }
        guess?.task?.cancel()
        let new = Guess(text)
        guess = new
        new.task = Task { [xera] in try await xera.answer(question) { new.add($0) } }
    }

    /// Nil when nobody said anything. While `work` (her answer) runs, it already listens: words before she speaks,
    /// or three of your own words over her, end her answer; `continued` says your new words finish the last ones.
    private func listen(during work: Task<Void, Never>? = nil) async throws -> (text: String, continued: Bool)? {
        heard = ("", Date())
        guess?.task?.cancel()
        guess = nil
        if apps.isEmpty { apps = Understanding.installedApps() }
        let opened = Date()
        let note = Logger(subsystem: "local.toolbox", category: "xera")
        final class Flag { var done = false }
        let finished = Flag()
        if let work { Task { await work.value; finished.done = true } } else { finished.done = true }
        var continued = false
        func hearing() async throws {
            try await dictation.start(dictationLocale, line: line) { [weak self] text in
                guard let self, self.talking, text != self.heard.text else { return }
                self.heard = (text, Date())
                if !self.speaker.isSpeaking { self.flash(String(text.suffix(90)), "waveform", stays: true) }
            }
        }
        if line != nil {
            try await hearing()
            var cut = false
            while !finished.done || speaker.isSpeaking {
                try await Task.sleep(for: .milliseconds(40))
                let words = Understanding.plain(heard.text).split { !$0.isLetter }.map(String.init)
                guard !words.isEmpty else { continue }
                let hers = Set(Understanding.plain(speaker.saying).split { !$0.isLetter }.map(String.init))
                let yours = words.filter { !hers.contains($0) }
                if !speaker.isSpeaking, !finished.done, !yours.isEmpty, Date().timeIntervalSince(opened) < 8 {
                    // Still thinking and you go on: it was one sentence.
                    continued = true
                } else if speaker.isSpeaking, yours.count >= 3, yours.count * 2 > words.count {
                    continued = Date().timeIntervalSince(opened) < 4
                } else { continue }
                cut = true
                work?.cancel()
                _ = speaker.stop()
                note.notice("cut in, continued \(continued)")
                break
            }
            if !cut, !heard.text.isEmpty {
                // What it heard was her own voice: start clean.
                note.notice("echo, starting again")
                _ = try? await dictation.stop()
                heard = ("", Date())
                try await hearing()
            }
        } else {
            await work?.value
            // Opening the microphone interrupts playback, so it waits for her last word. Everything else is ready by then.
            try await dictation.start(dictationLocale, ready: { [speaker] in
                while speaker.isSpeaking { try await Task.sleep(for: .milliseconds(20)) }
            }) { [weak self] text in
                guard let self, self.talking, text != self.heard.text else { return }
                self.heard = (text, Date())
                self.flash(String(text.suffix(90)), "waveform", stays: true)
            }
        }
        heard.at = Date()
        var began: Date?
        flash("Listening…", "waveform", stays: true)
        while true {
            try await Task.sleep(for: .milliseconds(40))
            let still = Date().timeIntervalSince(heard.at), quiet = dictation.quiet
            if heard.text.isEmpty {
                if still > 10 { break }
                continue
            }
            if began == nil { began = Date() }
            let patience = Understanding.patience(heard.text, talked: Date().timeIntervalSince(began!), waiting: pending != nil)
            if quiet > 0.5, still > 0.3 { think(ahead: heard.text) }
            // Over music the microphone is never quiet, so unchanged text counts too.
            if quiet > patience && still > 0.2 || still > patience + 0.9 { break }
        }
        Logger(subsystem: "local.toolbox", category: "xera").notice("turn over, \(self.dictation.summary, privacy: .public), letters \(self.heard.text.count)")
        speaker.since = dictation.lastVoice
        let text = Understanding.fixNames(try await dictation.stop())
        hud?.orderOut(nil)
        return text.isEmpty ? nil : (text, continued)
    }

    func ask(_ text: String) {
        let text = Understanding.fixNames(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !text.isEmpty else { return }
        closePanel()
        Task {
            do { try await handle(text, aloud: false) } catch { flash(error.localizedDescription, "exclamationmark.triangle.fill") }
        }
    }

    private func handle(_ text: String, aloud: Bool) async throws {
        if try await answerPending(text, aloud: aloud) { return }
        apps = Understanding.installedApps()
        for command in Understanding.commands(text, apps) {
            try await perform(command, said: text, aloud: aloud)
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// A reply waits for "wyślij". Anything unclear never sends.
    private func answerPending(_ text: String, aloud: Bool) async throws -> Bool {
        guard let waiting = pending else { return false }
        pending = nil
        guard Date().timeIntervalSince(waiting.at) < 180 else { return false }
        let words = Understanding.plain(text).split { !$0.isLetter }.map(String.init)
        let short = words.count <= 4, refuses = words.contains { (polish ? ["nie", "anuluj", "zostaw", "stop"] : ["no", "cancel", "dont", "don", "stop"]).contains($0) }
        // "Wyślij mu, że..." is a new order, not a yes to this one.
        let yes: Set<String> = ["wyslij", "wysylaj", "send", "to", "it", "mu", "jej", "im", "teraz", "juz", "dobra", "okej", "ok", "tak", "no", "dawaj", "prosze", "xera", "ksera", "ksero"]
        if words.allSatisfy(yes.contains), words.contains(where: { ["wyslij", "wysylaj", "send"].contains($0) }) {
            flash("Sending…", "paperplane.fill", stays: true)
            try await Discord.send(waiting.text, to: waiting.chat.place)
            flash("Sent", "paperplane.fill")
            if aloud { say("Wysłane.", "Sent.") }
            return true
        }
        if short, words.contains(where: { ["tak", "no", "dawaj", "okej", "ok", "yes"].contains($0) }), !refuses {
            pending = waiting
            flash("Say “wyślij” to send it", "paperplane", stays: true)
            if aloud { say("Powiedz: wyślij.", "Say: send.") }
            return true
        }
        if short, refuses {
            flash("Not sent", "xmark.circle.fill")
            if aloud { say("Dobra, nie wysyłam.", "Okay, not sending it.") }
            return true
        }
        // "Zmień na..." and the like work on the same reply; another order starts afresh.
        guard words.first.map({ ["zmien", "popraw", "inaczej", "krocej", "dluzej", "dodaj", "change", "shorter", "longer", "add"].contains($0) }) == true else {
            flash("Not sent", "xmark.circle.fill")
            return false
        }
        try await draft(text, waiting.chat, previous: waiting.text, aloud: aloud)
        return true
    }

    private func draft(_ wish: String, _ chat: Discord.Chat, previous: String? = nil, aloud: Bool) async throws {
        flash("Writing…", "pencil", stays: true)
        xera.saw("Discord, rozmowa „\(chat.place)”:\n\(chat.text)")
        let message = Gemma.installed ? try await xera.reply(wish, chat: chat.text, previous: previous) : try await brain.reply(wish, chat: chat.text)
        xera.memory.add(wish, "Napisałam taką odpowiedź: \(message)")
        guard !message.isEmpty else { throw Problem("No reply came out") }
        try Task.checkCancellation()
        pending = (message, chat, Date())
        clipboard.copy(Clip(text: message))
        showCard(message, note: "\(chat.place). Say or type “wyślij” to send it. Also copied.")
        if aloud {
            speaker.say(message)
            say("Powiedz: wyślij, albo: zmień.", "Say: send, or: change.")
        }
    }

    private func perform(_ command: Command, said: String, aloud: Bool) async throws {
            func tell(_ polishText: String, _ english: String) { if aloud { say(polishText, english) } }
            switch command {
            case .open(let url):
                try await bringForward(url)
                flash("Opened \(url.deletingPathExtension().lastPathComponent)", "checkmark.circle.fill")
                tell("Już otwieram.", "Opening it.")
            case .quit(let name):
                let running = NSWorkspace.shared.runningApplications.filter {
                    $0.activationPolicy != .prohibited && $0.bundleURL?.deletingPathExtension().lastPathComponent == name
                }
                // A polite quit: the app may still ask about unsaved work.
                running.forEach { $0.terminate() }
                flash(running.isEmpty ? "\(name) is not running" : "Closing \(name)", running.isEmpty ? "questionmark.circle" : "xmark.circle.fill")
                running.isEmpty ? tell("To nie jest włączone.", "That is not running.") : tell("Zamykam.", "Closing it.")
            case .music(let order):
                guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").isEmpty else {
                    flash("Spotify is not running", "music.note")
                    return
                }
                var error: NSDictionary?
                NSAppleScript(source: "tell application id \"com.spotify.client\" to \(order)")?.executeAndReturnError(&error)
                flash(error == nil ? "Done" : "Allow Toolbox to control Spotify", "music.note")
            case .volume(let change):
                var error: NSDictionary?
                NSAppleScript(source: "set volume output volume ((output volume of (get volume settings)) + \(change))")?.executeAndReturnError(&error)
                flash(change > 0 ? "Louder" : "Quieter", "speaker.wave.2.fill")
            case .mute:
                NSAppleScript(source: "set volume output muted true")?.executeAndReturnError(nil)
                flash("Muted", "speaker.slash.fill")
            case .search(let query): searchWeb(query)
            case .translate(let given):
                guard let source = given.isEmpty ? selectedTextDirectly() : given else {
                    flash("Say or select what to translate", "translate")
                    return
                }
                showTranslation(source)
            case .reply(let request, let target):
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                // Unless another chat is in front, "odpisz mu" means Discord, wherever its window is.
                let otherChat = ["com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop",
                                 "com.facebook.archon", "com.apple.mail", "com.microsoft.teams2"].contains(front)
                if target.flatMap({ Bundle(url: $0)?.bundleIdentifier }) == "com.hnc.Discord" || (target == nil && !otherChat && Discord.isRunning) {
                    guard canControlApps() else { return }
                    flash("Reading the chat…", "text.bubble", stays: true)
                    return try await draft(request, Discord.read(), aloud: aloud)
                }
                guard canSeeScreen() else { return }
                if let target {
                    try await bringForward(target)
                    try await Task.sleep(for: .milliseconds(500))
                }
                guard let app = NSWorkspace.shared.frontmostApplication else { return }
                flash("Reading the chat…", "text.viewfinder", stays: true)
                let chat = try await readWindow(of: app)
                let message = Gemma.installed ? try await xera.reply(request, chat: chat) : try await brain.reply(request, chat: chat)
                try Task.checkCancellation()
                // Never into another window, if you switched meanwhile. And never sent: that is up to you.
                let same = NSWorkspace.shared.frontmostApplication == app && canControlApps()
                if same { await Typing.insert(message) } else { clipboard.copy(Clip(text: message)) }
                flash(same ? "Written, check it and press Return" : "Reply copied, press ⌘V", "pencil")
            case .write(let request):
                flash("Writing…", "pencil", stays: true)
                let message = Gemma.installed ? try await xera.message(request) : try await brain.write(request, about: selectedTextDirectly())
                let typed = canControlApps()
                await Typing.insert(message)
                flash(typed ? "Written, check it before you send" : "Message copied, press ⌘V", "pencil")
            case .remind(let minutes, let about):
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(minutes) * 60) { [weak self] in
                    NSSound(named: "Glass")?.play()
                    self?.showCard(about, note: "Your reminder. Click to close.")
                }
                flash("Reminder in \(minutes) min", "timer")
                tell("Przypomnę ci.", "I will remind you.")
            case .readChat(let wish):
                guard canControlApps() else { return }
                guard Gemma.installed else { throw Problem("Reading chats needs Gemma") }
                flash("Reading the chat…", "text.bubble", stays: true)
                let chat = try await Discord.read()
                xera.saw("Discord, rozmowa „\(chat.place)”:\n\(chat.text)")
                let text = try await xera.explain(wish, chat: chat.text)
                xera.memory.add(wish, text)
                try Task.checkCancellation()
                showCard(text, note: "From the open Discord conversation. Click to close.")
                if aloud { speaker.say(text) }
            case .window(let close, let name):
                guard canControlApps() else { return }
                let target = name.flatMap { name in NSWorkspace.shared.runningApplications.first { $0.bundleURL?.deletingPathExtension().lastPathComponent == name } }
                    ?? NSWorkspace.shared.frontmostApplication
                guard let target, pressWindowButton(of: target, close ? kAXCloseButtonAttribute : kAXMinimizeButtonAttribute) else {
                    flash("No window to \(close ? "close" : "hide")", "macwindow")
                    return tell("Nie widzę tego okna.", "I can't see that window.")
                }
                flash(close ? "Window closed" : "Window hidden", "macwindow")
                tell("Zrobione.", "Done.")
            case .remember(let fact):
                xera.memory.remember(fact)
                flash("Remembered", "brain")
                tell("Zapamiętane.", "I will remember that.")
            case .forget:
                xera.memory.forget()
                flash("Forgotten", "brain")
                tell("Zapomniałam wszystko.", "I forgot everything.")
            case .chat(let question):
                flash("Thinking…", "sparkles", stays: true)
                guard Gemma.installed else {
                    let reply = try await brain.answer(question)
                    try Task.checkCancellation()
                    showCard(reply, note: "From the model on this Mac, it can be wrong. Click to close.")
                    if aloud { speaker.say(reply) }
                    return
                }
                let speak: @MainActor (String) -> Void = { [weak self] sentence in if aloud, self?.talking == true { self?.speaker.say(sentence) } }
                let reply: Xera.Reply
                if aloud, let guess, let task = guess.task, Guess.plain(guess.text) == Guess.plain(said) {
                    guess.use(speak)
                    reply = try await task.value
                } else {
                    guess?.task?.cancel()
                    let seen = ScreenReader.needed(question) ? await ScreenReader.read(for: question) : nil
                if let seen { xera.saw(seen) }
                    reply = try await xera.answer(question, screen: seen, sentence: speak)
                }
                guess = nil
                try Task.checkCancellation()
                if case .talk(let text) = reply { xera.memory.add(question, text) }
                switch reply {
                case .talk(let text): showCard(text, note: "Xera can be wrong. Click to close.")
                case .order("look", _):
                    flash("Looking…", "eye", stays: true)
                    let seen = await ScreenReader.read(for: question)
                    if let seen { xera.saw(seen) }
                    guard let seen else {
                        flash("Nothing to read on the screen", "eye.slash")
                        return tell("Nic tu nie widzę. Otwórz to okno i zapytaj jeszcze raz.", "I can't see it. Open that window and ask again.")
                    }
                    let again = try await xera.answer(question, screen: seen, sentence: speak)
                    if case .talk(let text) = again {
                        xera.memory.add(question, text)
                        showCard(text, note: "Xera can be wrong. Click to close.")
                    } else if case .order(let verb, let rest) = again, verb != "look", let order = order(verb, rest, said) {
                        try await perform(order, said: said, aloud: aloud)
                    }
                case .order(let verb, let rest):
                    guard let order = order(verb, rest, said) else {
                        flash("Say it another way", "questionmark.circle")
                        return tell("Nie jestem pewna, o co chodzi. Powiedz inaczej?", "I am not sure what you mean. Say it another way?")
                    }
                    try await perform(order, said: said, aloud: aloud)
                }
            }
    }

    /// The model only suggests. Apps are opened and closed when you named them yourself.
    private func order(_ verb: String, _ rest: String, _ said: String) -> Command? {
        switch verb {
        case "open": Understanding.app(in: said, apps).map { .open($0.url) }
        case "quit": Understanding.app(in: said, apps).map { .quit($0.name) }
        // Her version says who gets what, with what she knows from the chat.
        case "reply": .reply(rest.count > 6 ? rest : said, in: Understanding.app(in: said, apps)?.url)
        case "music": ["play": "play", "pause": "pause", "next": "next track", "previous": "previous track"][rest].map { .music($0) }
        case "volume": ["up": .volume(15), "down": .volume(-15), "off": .mute][rest]
        case "search": rest.isEmpty ? nil : .search(rest)
        case "remember": rest.isEmpty ? nil : .remember(rest)
        default: nil
        }
    }

    /// Discord runs from its own updater folder, so opening the copy in Applications could start a second one.
    private func bringForward(_ url: URL) async throws {
        let id = Bundle(url: url)?.bundleIdentifier
        let running = id.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first { $0.activationPolicy == .regular } }
        try await NSWorkspace.shared.openApplication(at: running?.bundleURL ?? url, configuration: .init())
        for _ in 0..<25 where id != nil && NSWorkspace.shared.frontmostApplication?.bundleIdentifier != id {
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func searchWeb(_ text: String) {
        var link = URLComponents(string: "https://www.google.com/search")!
        link.queryItems = [URLQueryItem(name: "q", value: text)]
        if let url = link.url { NSWorkspace.shared.open(url) }
    }

    // MARK: Actions on selected text

    private let textMenu = TextMenu()
    private let reader = Reader()

    func textActions() {
        closePanel()
        if reader.stop() { return }
        guard canControlApps() else { return }
        Task {
            guard let text = await Typing.selection() else { return flash("Select some text first", "text.cursor") }
            @MainActor func replace(_ new: String) {
                guard new != text else { return flash("Nothing to change", "checkmark.circle.fill") }
                Task { await Typing.insert(new) }
            }
            let words = text.split { $0.isWhitespace }.count
            textMenu.show("\(words) words, \(text.count) characters", [
                [("Translate", "translate", { [self] in showTranslation(text) }),
                 ("Fix spelling", "checkmark.seal", { replace(fixSpelling(text)) }),
                 ("Read aloud", "speaker.wave.2", { [self] in reader.read(text) }),
                 ("Search the web", "magnifyingglass", { [self] in searchWeb(text) })],
                [("UPPERCASE", "textformat.size.larger", { replace(text.localizedUppercase) }),
                 ("lowercase", "textformat.size.smaller", { replace(text.localizedLowercase) })],
                [("Ask Claude to explain", "sparkles", { askClaude("Explain this simply, in the language I usually write in:", text) }),
                 ("Ask Claude to rewrite", "sparkles", { askClaude("Rewrite this so it reads better. Keep its language and meaning:", text) }),
                 ("Ask Claude for a reply", "sparkles", { askClaude("Write a short, friendly reply to this message, in its language:", text) })],
            ])
        }
    }

    private func showTranslation(_ text: String) {
        Task {
            do {
                switch try await translate(text) {
                case .done(let result):
                    clipboard.copy(Clip(text: result))
                    clipboard.poll()
                    showCard(result)
                case .needsLanguages: needLanguages()
                }
            } catch { flash(error.localizedDescription, "exclamationmark.triangle.fill") }
        }
    }

    private func needLanguages() {
        flash("Download the languages first, under Translation Languages", "arrow.down.circle.fill")
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension")!)
    }

    private func canSeeScreen() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        CGRequestScreenCaptureAccess()
        askForScreenAccess()
        return false
    }

    func translateScreen() {
        guard !capturing else { return }
        closePanel()
        guard canSeeScreen() else { return }
        capturing = true
        Task {
            defer { capturing = false }
            do {
                guard let text = try await captureText() else { return }
                guard !text.isEmpty else { return flash("No text found", "text.magnifyingglass") }
                showTranslation(text)
            } catch {
                flash(error.localizedDescription, "exclamationmark.triangle.fill")
            }
        }
    }

    // MARK: Recording

    @Published var recording = false
    private var recorder: Process?

    func toggleRecording() {
        if let recorder { return recorder.interrupt() }
        guard !capturing else { return }
        closePanel()
        guard canSeeScreen() else { return }
        capturing = true
        RegionPicker.pick { [weak self] area in
            guard let self else { return }
            guard let area else { self.capturing = false; return }
            let format = DateFormatter()
            format.dateFormat = "yyyy-MM-dd HH.mm.ss"
            do {
                let movie = try outputURL("Recording " + format.string(from: Date()), "mov")
                self.recorder = try startRecording(area, to: movie) {
                    Task { @MainActor in await self.finishRecording(movie) }
                }
                self.recording = true
                self.changed()
            } catch {
                self.capturing = false
                self.flash("Could not start recording", "exclamationmark.triangle.fill")
            }
        }
    }

    private func finishRecording(_ movie: URL) async {
        recorder = nil
        recording = false
        changed()
        defer { capturing = false }
        guard fileSize(movie) > 0 else { return flash("Nothing was recorded", "exclamationmark.triangle.fill") }
        flash("Making the GIF…", "hourglass", stays: true)
        let gif = movie.deletingPathExtension().appendingPathExtension("gif")
        do {
            try await makeGIF(from: movie, to: gif)
            copyFiles([gif])
            flash("GIF copied, \(readable(fileSize(gif)))", "checkmark.circle.fill")
        } catch {
            flash(error.localizedDescription, "exclamationmark.triangle.fill")
        }
    }

    // MARK: Compression

    func chooseFiles() {
        closePanel()
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.image, .movie]
        picker.allowsMultipleSelection = true
        picker.prompt = "Compress"
        NSApp.activate()
        if picker.runModal() == .OK { compressFiles(picker.urls) }
    }

    func compressFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        flash("Compressing…", "hourglass", stays: true)
        Task {
            var done: [URL] = [], problem: String?, before: Int64 = 0
            for url in urls {
                do {
                    done.append(try await compress(url))
                    before += fileSize(url)
                } catch { problem = error.localizedDescription }
            }
            guard !done.isEmpty else { return flash(problem ?? "Nothing to compress", "exclamationmark.triangle.fill") }
            copyFiles(done)
            flash("\(readable(before)) → \(readable(done.map(fileSize).reduce(0, +))), copied", "checkmark.circle.fill")
        }
    }

    private func copyFiles(_ urls: [URL]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls as [NSURL])
    }

    // MARK: Grab text

    func grabText() {
        guard !capturing else { return }
        closePanel()
        guard canSeeScreen() else { return }
        capturing = true
        Task {
            defer { capturing = false }
            do {
                guard let text = try await captureText() else { return }
                if text.isEmpty {
                    flash("No text found", "text.magnifyingglass")
                } else {
                    clipboard.copy(Clip(text: text))
                    clipboard.poll()
                    flash("Text copied", "doc.on.clipboard.fill")
                }
            } catch {
                flash("Could not read the screen", "exclamationmark.triangle.fill")
            }
        }
    }

    /// macOS applies the permission only to a fresh launch, so offer that right here.
    private func askForScreenAccess() {
        let alert = NSAlert()
        alert.messageText = "Toolbox needs Screen Recording"
        alert.informativeText = "1. Open Settings and turn on Toolbox.\n2. Come back and click Relaunch."
        alert.addButton(withTitle: "Relaunch")
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        while true {
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "sleep 1; exec /usr/bin/open \"$0\"", Bundle.main.bundlePath]
                if (try? process.run()) != nil { NSApp.terminate(nil) }
                return
            case .alertSecondButtonReturn:
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            default:
                return
            }
        }
    }

    private var sampler: NSColorSampler?

    func pickColor() {
        guard sampler == nil else { return }
        closePanel()
        let picker = NSColorSampler()
        sampler = picker
        picker.show { [weak self] color in
            MainActor.assumeIsolated {
                self?.sampler = nil
                guard let color, let text = hex(color) else { return }
                self?.clipboard.copy(Clip(text: text))
                self?.clipboard.poll()
                self?.flash("\(text) copied", "eyedropper")
            }
        }
    }

    func switchSpeaker() {
        if let name = Audio.nextSpeaker() {
            deafen.hold()
            flash(name, "hifispeaker.fill")
        } else {
            flash("No other sound output", "hifispeaker.fill")
        }
    }

    private var card: NSPanel?

    /// The translation, until it is clicked or a minute has passed.
    private func showCard(_ text: String, note: String = "Copied. Click to close.") {
        hud?.orderOut(nil)
        card?.orderOut(nil)
        let view = FirstClickHostingView(rootView:
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .vertical) {
                    Text(text)
                    ScrollView { Text(text) }
                }
                .font(.system(size: 14)).frame(maxHeight: 340, alignment: .topLeading)
                Text(note).font(.system(size: 10.5)).opacity(0.5)
            }
            .foregroundStyle(.white)
            .padding(18)
            .frame(width: 420, alignment: .leading)
            .glassEffect(.regular.tint(.black.opacity(0.5)), in: .rect(cornerRadius: 22))
            .contentShape(Rectangle())
            .onTapGesture { [weak self] in self?.card?.orderOut(nil); self?.card = nil }
            .padding(20))
        let size = view.fittingSize
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let panel = NSPanel(contentRect: NSRect(x: screen.midX - size.width / 2, y: screen.minY + 80, width: size.width, height: size.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.orderFrontRegardless()
        card = panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            if self?.card === panel { self?.card?.orderOut(nil); self?.card = nil }
        }
    }

    /// A short glass notice in the middle of the screen.
    func flash(_ text: String, _ symbol: String, stays: Bool = false) {
        hud?.orderOut(nil)
        let view = NSHostingView(rootView:
            Label(text, systemImage: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22).padding(.vertical, 14)
                .glassEffect(.regular.tint(.black.opacity(0.45)), in: .capsule)
                .padding(20))
        let size = view.fittingSize
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let panel = NSPanel(contentRect: NSRect(x: screen.midX - size.width / 2, y: screen.minY + 110,
                                                width: size.width, height: size.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.orderFrontRegardless()
        hud = panel
        hudNumber += 1
        let number = hudNumber
        if stays { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            if self.hudNumber == number { self.hud?.orderOut(nil) }
        }
    }
}

// MARK: - Views

struct ToolButton: View {
    let title: String
    let symbol: String
    let shortcut: String
    var tint: Color = .white
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 19, weight: .semibold)).foregroundStyle(tint)
                    .frame(height: 22)
                Text(title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                Text(shortcut).font(.system(size: 10)).opacity(0.45)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .background(shape.fill(.white.opacity(hover ? 0.13 : 0.06)))
            .overlay(shape.strokeBorder(.white.opacity(0.10), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
    }
}

struct ClipRow: View {
    let clip: Clip
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        Button(action: action) {
            Group {
                if let text = clip.text {
                    Text(text.prefix(200).trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(size: 11.5)).lineLimit(2).multilineTextAlignment(.leading)
                } else if let data = clip.image, let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 54)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(shape.fill(.white.opacity(hover ? 0.14 : 0.05)))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

private struct AppRow<Trailing: View>: View {
    let icon: NSImage?
    let name: String
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 9) {
            if let icon { Image(nsImage: icon).resizable().frame(width: 20, height: 20) }
            Text(name).font(.system(size: 12)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.06)))
    }
}

private struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 11)).opacity(0.5).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
    }
}

struct VolumeList: View {
    @ObservedObject var mixer: Mixer

    var body: some View {
        VStack(spacing: 5) {
            if mixer.apps.isEmpty { Hint("Apps that play sound show up here.") }
            ForEach(mixer.apps.prefix(9)) { app in
                let volume = mixer.volume(app.id)
                AppRow(icon: app.icon, name: app.name) {
                    Slider(value: Binding(get: { mixer.volume(app.id) }, set: { mixer.set(app.id, $0) }), in: 0...1.5)
                        .controlSize(.mini).frame(width: 110)
                    Button("\(Int((volume * 100).rounded()))%") { mixer.set(app.id, 1) }
                        .buttonStyle(.plain).font(.system(size: 11).monospacedDigit())
                        .frame(width: 36, alignment: .trailing).opacity(volume == 1 ? 0.45 : 1)
                        .help("Back to 100%")
                }
                .opacity(app.playing || volume != 1 ? 1 : 0.6)
            }
            if mixer.denied {
                Button("Allow System Audio Recording for Toolbox in Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
                .font(.system(size: 11))
            }
        }
        .onAppear { mixer.refresh() }
    }
}

struct IconList: View {
    @ObservedObject var hider: Hider

    var body: some View {
        VStack(spacing: 5) {
            if !Hider.available {
                Hint("This macOS does not allow hiding icons.")
            } else {
                ForEach(hider.apps.prefix(10)) { app in
                    let hidden = hider.chosen.contains(app.id) || (hider.on && app.alwaysHidden)
                    Button { hider.toggle(app.id) } label: {
                        AppRow(icon: app.icon, name: app.name) {
                            Image(systemName: hidden ? "eye.slash" : "eye").font(.system(size: 12)).opacity(hidden ? 1 : 0.4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Hint(hider.failed ? "macOS refused to hide icons."
                     : "Click an app to hide its icon, ⌃⌥B shows all. Apps outside Applications are hidden too, macOS gives no choice there.")
            }
        }
        .onAppear { hider.refresh() }
    }
}

struct WindowHelp: View {
    var body: some View {
        VStack(spacing: 5) {
            ForEach([("⌃⌥←  ⌃⌥→", "Left or right half, again for ⅔ and ⅓"), ("⌃⌥↑", "Fill the screen"), ("⌃⌥↓", "Back to how it was"),
                     ("⌃⌥ U I J K", "Corners")], id: \.0) { keys, text in
                HStack {
                    Text(keys).font(.system(size: 12, weight: .semibold)).frame(width: 92, alignment: .leading)
                    Text(text).font(.system(size: 11.5)).opacity(0.7)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.06)))
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    @ObservedObject var clipboard: Clipboard
    @ObservedObject var hider: Hider
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @State private var question = ""
    @AppStorage("tab") private var tab = "Clipboard"
    @AppStorage("dictation") private var dictation = "pl-PL"
    @AppStorage("voice") private var voice = "F1"
    @AppStorage("listensForName") private var listensForName = false

    private var found: [Clip] {
        model.search.isEmpty ? clipboard.clips
            : clipboard.clips.filter { $0.text?.localizedCaseInsensitiveContains(model.search) == true }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").font(.system(size: 13, weight: .semibold)).opacity(0.7)
                TextField("Ask Xera, or tell her what to do", text: $question)
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .onSubmit { model.ask(question); question = "" }
                Button(action: model.toggleAssistant) {
                    Label("⌃⌥Space", systemImage: "waveform").font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.plain).opacity(0.7).help("Talk to it")
            }
            .padding(.horizontal, 13).padding(.vertical, 10)
            .background(Capsule().fill(.white.opacity(0.10)))

            HStack(spacing: 7) {
                ToolButton(title: "Grab text", symbol: "text.viewfinder", shortcut: "⌃⌥T", action: model.grabText)
                ToolButton(title: "Translate", symbol: "translate", shortcut: "⌃⌥E", action: model.translateScreen)
                ToolButton(title: model.recording ? "Stop" : "Record", symbol: model.recording ? "stop.circle.fill" : "record.circle",
                           shortcut: "⌃⌥G", tint: model.recording ? .red : .white, action: model.toggleRecording)
                ToolButton(title: "Shrink", symbol: "arrow.down.right.and.arrow.up.left", shortcut: "or drop", action: model.chooseFiles)
            }
            HStack(spacing: 7) {
                ToolButton(title: "Pick color", symbol: "eyedropper", shortcut: "⌃⌥C", action: model.pickColor)
                ToolButton(title: "Sound output", symbol: "hifispeaker.fill", shortcut: "⌃⌥S", action: model.switchSpeaker)
                ToolButton(title: model.deafened ? "Undeafen" : "Deafen",
                           symbol: model.deafened ? "headphones.slash" : "headphones", shortcut: "⌃⌥M",
                           tint: model.deafened ? .red : .white, action: model.toggleDeafen)
            }

            HStack(spacing: 7) {
                ToolButton(title: model.dictating ? "Finish" : "Dictate", symbol: "mic.fill", shortcut: "⌃⌥D",
                           tint: model.dictating ? .red : .white, action: model.toggleDictation)
                ToolButton(title: "Text actions", symbol: "text.cursor", shortcut: "⌃⌥A", action: model.textActions)
                ToolButton(title: hider.on ? "Show icons" : "Hide icons", symbol: hider.on ? "eye.slash" : "eye",
                           shortcut: "⌃⌥B", action: model.toggleIcons)
            }

            HStack(spacing: 4) {
                ForEach(["Clipboard", "Volume", "Icons", "Windows"], id: \.self) { name in
                    Button { tab = name } label: {
                        Text(name).font(.system(size: 11.5, weight: .semibold))
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                            .background(Capsule().fill(.white.opacity(tab == name ? 0.18 : 0)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain).opacity(tab == name ? 1 : 0.6)
                }
            }
            .padding(3)
            .background(Capsule().fill(.white.opacity(0.06)))

            switch tab {
            case "Volume": VolumeList(mixer: model.mixer)
            case "Icons": IconList(hider: hider)
            case "Windows": WindowHelp()
            default: clipboardList
            }

            HStack {
                Picker("Dictation", selection: $dictation) {
                    Text("Polski").tag("pl-PL")
                    Text("English").tag("en-US")
                }
                .fixedSize()
                Spacer()
                Picker("Voice", selection: $voice) {
                    ForEach(1...5, id: \.self) { Text("Her \($0)").tag("F\($0)") }
                    ForEach(1...5, id: \.self) { Text("Him \($0)").tag("M\($0)") }
                }
                .fixedSize()
            }
            .controlSize(.small).font(.system(size: 11)).opacity(0.7).padding(.horizontal, 4)

            Toggle("Listen for “Cześć Xera” or two claps", isOn: $listensForName)
                .toggleStyle(.checkbox).font(.system(size: 11)).opacity(0.7)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
                .onChange(of: listensForName) { model.updateWake() }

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
            .font(.system(size: 11)).opacity(0.55)
            .padding(.horizontal, 4)
        }
        .padding(14)
        .frame(width: 330)
        .foregroundStyle(.white)
    }

    @ViewBuilder private var clipboardList: some View {
            HStack {
                Text("Clipboard").font(.system(size: 13, weight: .bold))
                Text("⌃⌥V").font(.system(size: 10)).opacity(0.45)
                Spacer()
                if !clipboard.clips.isEmpty {
                    Button("Clear") { clipboard.clips = [] }
                        .buttonStyle(.plain).font(.system(size: 11)).opacity(0.6)
                }
            }
            .padding(.horizontal, 4).padding(.top, 2)

            TextField("Search", text: $model.search)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(Capsule().fill(.white.opacity(0.08)))
                .onSubmit { if let first = found.first { pick(first) } }

            if found.isEmpty {
                Text(clipboard.clips.isEmpty ? "Copy something and it shows up here." : "Nothing matches.")
                    .font(.system(size: 11.5)).opacity(0.45)
                    .frame(maxWidth: .infinity).padding(.vertical, 18)
            } else {
                // Takes the height it needs, up to what fits, then scrolls.
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollView(showsIndicators: false) { rows }
                }
                .frame(maxHeight: 360)
            }
    }

    private var rows: some View {
        VStack(spacing: 5) {
            ForEach(found) { clip in ClipRow(clip: clip) { pick(clip) } }
        }
    }

    private func pick(_ clip: Clip) {
        clipboard.copy(clip)
        model.closePanel()
        model.flash("Copied. Paste with ⌘V", "doc.on.clipboard.fill")
    }
}

// MARK: - Floating panel

final class PanelState: ObservableObject {
    @Published var shown = false
}

let panelMargin: CGFloat = 30

struct PanelView: View {
    let model: Model
    @ObservedObject var state: PanelState

    var body: some View {
        ContentView(model: model, clipboard: model.clipboard, hider: model.hider)
            .fixedSize(horizontal: true, vertical: false)
            .glassEffect(.regular.tint(.black.opacity(0.35)), in: .rect(cornerRadius: 24))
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
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSDraggingDestination {
    private let model = Model()
    private let state = PanelState()
    private var item: NSStatusItem!
    private var panel: Panel!
    private var isOpen = false
    private var outsideClicks: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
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

        NSApp.mainMenu = editMenu()     // without it, ⌘V does nothing in the search field
        model.changed = { [weak self] in self?.render() }
        model.closePanel = { [weak self] in self?.close() }
        // Files dropped on the icon get compressed.
        item.button?.window?.registerForDraggedTypes([.fileURL])
        item.button?.window?.delegate = self
        model.deafen.recover()
        model.mixer.start()
        model.hider.start()
        model.startUp()
        render()

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model.clipboard.poll()
                self?.model.deafen.hold()
            }
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)

        let taken = [
            HotKeys.register(kVK_ANSI_T) { [weak self] in self?.model.grabText() },
            HotKeys.register(kVK_ANSI_M) { [weak self] in self?.model.toggleDeafen() },
            HotKeys.register(kVK_ANSI_E) { [weak self] in self?.model.translateScreen() },
            HotKeys.register(kVK_ANSI_G) { [weak self] in self?.model.toggleRecording() },
            HotKeys.register(kVK_Space) { [weak self] in self?.model.toggleAssistant() },
            HotKeys.register(kVK_ANSI_D) { [weak self] in self?.model.toggleDictation() },
            HotKeys.register(kVK_ANSI_A) { [weak self] in self?.model.textActions() },
            HotKeys.register(kVK_ANSI_B) { [weak self] in self?.model.toggleIcons() },
            HotKeys.register(kVK_LeftArrow) { [weak self] in self?.model.tile(.left) },
            HotKeys.register(kVK_RightArrow) { [weak self] in self?.model.tile(.right) },
            HotKeys.register(kVK_UpArrow) { [weak self] in self?.model.tile(.full) },
            HotKeys.register(kVK_DownArrow) { [weak self] in self?.model.tile(.back) },
            HotKeys.register(kVK_ANSI_U) { [weak self] in self?.model.tile(.topLeft) },
            HotKeys.register(kVK_ANSI_I) { [weak self] in self?.model.tile(.topRight) },
            HotKeys.register(kVK_ANSI_J) { [weak self] in self?.model.tile(.bottomLeft) },
            HotKeys.register(kVK_ANSI_K) { [weak self] in self?.model.tile(.bottomRight) },
            HotKeys.register(kVK_ANSI_C) { [weak self] in self?.model.pickColor() },
            HotKeys.register(kVK_ANSI_S) { [weak self] in self?.model.switchSpeaker() },
            HotKeys.register(kVK_ANSI_V) { [weak self] in
                UserDefaults.standard.set("Clipboard", forKey: "tab")
                self?.toggle()
            },
        ].contains(false)
        if taken { model.flash("A shortcut is already used by another app", "keyboard") }
    }

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        model.compressFiles(urls)
        return !urls.isEmpty
    }

    /// Quitting must not leave the microphone and sound silently dead.
    func applicationWillTerminate(_ notification: Notification) {
        model.deafen.turnOff()
        model.shutDown()
    }

    private func render() {
        let name = model.recording ? "stop.circle.fill" : model.dictating || model.talking ? "mic.fill" : model.deafened ? "headphones.slash" : "wrench.and.screwdriver.fill"
        var image = NSImage(systemSymbolName: name, accessibilityDescription: "Toolbox")
        if model.deafened || model.recording || model.dictating || model.talking {
            image = image?.withSymbolConfiguration(.init(paletteColors: [.systemRed]))
            image?.isTemplate = false
        }
        item.button?.image = image
    }

    @objc private func toggle() {
        if model.recording { return model.toggleRecording() }
        if isOpen { close() } else { open() }
    }

    private func open() {
        guard let button = item.button, let anchor = button.window, let screen = anchor.screen else { return }
        isOpen = true
        model.search = ""
        model.clipboard.poll()
        let host = FirstClickHostingView(rootView: PanelView(model: model, state: state))
        host.sizingOptions = []
        panel.contentView = host
        let width = 330 + panelMargin * 2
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
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        withAnimation(.easeIn(duration: 0.13)) { state.shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            guard !self.isOpen else { return }
            self.panel.orderOut(nil)
            self.panel.contentView = nil        // a hidden SwiftUI view still does all its layout work
        }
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
}

// MARK: - Checks: `--check out.png` renders the panel, reads its text back and lists microphones

@MainActor func check(_ path: String) {
    let model = Model()
    model.clipboard.clips = [Clip(text: "Zażółć gęślą jaźń"), Clip(text: "https://example.com/a/long/link"),
                             Clip(text: "The quick brown fox jumps over the lazy dog")]
    let renderer = ImageRenderer(content: ContentView(model: model, clipboard: model.clipboard, hider: model.hider)
        .background(Color(white: 0.12)))
    renderer.scale = 2
    guard let image = renderer.cgImage else { return }
    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
        .write(to: URL(fileURLWithPath: path))
    print("--- OCR of the rendered panel ---")
    print((try? recognizeText(image)) ?? "OCR failed")
    print("red =", hex(.init(srgbRed: 1, green: 0, blue: 0.5, alpha: 1)) ?? "nil")
    print("--- audio (read only) ---")
    for device in Audio.microphones() { print("mic \(device): muted = \(Audio.isMuted(device, .input))") }
    if let speaker = Audio.speaker() { print("speaker \(Audio.name(speaker)): muted = \(Audio.isMuted(speaker, .output))") }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    if let flag = CommandLine.arguments.firstIndex(of: "--check"), CommandLine.arguments.count > flag + 1 {
        check(CommandLine.arguments[flag + 1])
        exit(0)
    }
    // `--test-media movie image` converts copies and translates a sentence; everything it writes is removed again.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-media"), CommandLine.arguments.count > flag + 2 {
        let movie = URL(fileURLWithPath: CommandLine.arguments[flag + 1]), picture = URL(fileURLWithPath: CommandLine.arguments[flag + 2])
        Task {
            for text in ["Dzień dobry, czemu mam stale 60 klatek?", "The frame rate is locked."] {
                do { print("translate:", try await translate(text)) } catch { print("translate failed:", error.localizedDescription) }
            }
            for url in [movie, picture] {
                do {
                    let result = try await compress(url)
                    print("compress:", readable(fileSize(url)), "->", readable(fileSize(result)), result.pathExtension)
                    try? FileManager.default.removeItem(at: result)
                } catch { print("compress failed:", error.localizedDescription) }
            }
            do {
                let gif = try outputURL("test", "gif")
                try await makeGIF(from: movie, to: gif)
                print("gif:", readable(fileSize(gif)), "frames", CGImageSourceCreateWithURL(gif as CFURL, nil).map(CGImageSourceGetCount) ?? 0)
                try? FileManager.default.removeItem(at: gif)
            } catch { print("gif failed:", error.localizedDescription) }
            exit(0)
        }
        app.run()
    }
    // `--test-words speech.wav en-US` checks recognition, spelling and what the volume list sees.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-words"), CommandLine.arguments.count > flag + 2 {
        let file = URL(fileURLWithPath: CommandLine.arguments[flag + 1]), locale = CommandLine.arguments[flag + 2]
        Task {
            for text in ["Nie wiem czemu to nie dziala, prosze zrobic to jutro.", "I realy dont know wich one is beter."] {
                print("spelling:", fixSpelling(text))
            }
            print("polish dictation:", await Dictation.state("pl-PL"), "english:", await Dictation.state("en-US"))
            do { print("heard:", try await Dictation.transcribe(file, locale)) } catch { print("dictation failed:", error.localizedDescription) }
            let mixer = Mixer()
            mixer.refresh()
            print("sound apps:", mixer.apps.map { $0.name + ($0.playing ? " (playing)" : "") })
            exit(0)
        }
        app.run()
    }
    // `--test-ask "text" "text"` prints what the assistant would do, and its words, without doing any of it.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-ask") {
        Task {
            let apps = Understanding.installedApps(), brain = Brain()
            for text in CommandLine.arguments[(flag + 1)...] {
                for command in Understanding.commands(text, apps) {
                    let start = Date()
                    print("•", text, "->", command)
                    do {
                        if case .chat(let question) = command { print("   ", try await brain.answer(question)) }
                        if case .reply(let request, _) = command {
                            print("   ", try await brain.reply(request, chat: """
                            Leon — Heute um 22:41
                            hey, ich hab gesehen ihr macht nen minecraft client
                            Leon — Heute um 22:42
                            sucht ihr noch entwickler? ich kann java und hab schon 2 jahre mods gemacht
                            """))
                        }
                        if case .write(let request) = command { print("   ", try await brain.write(request, about: nil)) }
                    } catch { print("    failed:", error.localizedDescription) }
                    print("   ", String(format: "%.1f s", Date().timeIntervalSince(start)))
                }
            }
            exit(0)
        }
        app.run()
    }
    // `--test-xera "text" ...` talks to Gemma: prints answers, time to the first sentence and memory. Acts on nothing.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-xera") {
        Task {
            let xera = Xera(memory: Memory(temporary: true)), begun = Date()
            do {
                try await xera.gemma.start()
                print("ready after", String(format: "%.2f s", Date().timeIntervalSince(begun)))
                for text in CommandLine.arguments[(flag + 1)...] {
                    let start = Date()
                    var first: Double?
                    print("•", text)
                    if text.hasPrefix("odpisz") {
                        for other in ["Tom: yo are you guys hiring devs?\nTom: i can do java", "Bartek: siema, szukacie jeszcze kogoś do klienta?\nBartek: ogarniam jave"] {
                            print("    ", try await xera.reply(text, chat: other))
                        }
                        print("   ", try await xera.reply(text, chat: """
                        Leon: hey, ich hab gesehen ihr macht nen minecraft client
                        Leon: sucht ihr noch entwickler? ich kann java und hab schon 2 jahre mods gemacht
                        """))
                    } else {
                        let reply = try await xera.answer(text) { _ in if first == nil { first = Date().timeIntervalSince(start) } }
                        if case .talk(let answer) = reply { xera.memory.add(text, answer) }
                        print("   ", reply)
                    }
                    print("    first sentence", first.map { String(format: "%.2f s", $0) } ?? "-", "all", String(format: "%.2f s", Date().timeIntervalSince(start)))
                }
                if let pid = xera.gemma.processID {
                    let ps = Process()
                    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
                    ps.arguments = ["-o", "rss=", "-p", "\(pid)"]
                    try ps.run()
                    ps.waitUntilExit()
                    let footprint = Process()
                    footprint.executableURL = URL(fileURLWithPath: "/usr/bin/footprint")
                    footprint.arguments = ["\(pid)"]
                    let pipe = Pipe()
                    footprint.standardOutput = pipe
                    footprint.standardError = FileHandle.nullDevice
                    try footprint.run()
                    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    print(text.components(separatedBy: "\n").filter { $0.contains("Footprint") || $0.contains("mapped file") }.joined(separator: "\n"))
                }
            } catch { print("failed:", error.localizedDescription) }
            xera.gemma.stop()
            exit(0)
        }
        app.run()
    }
    // `--test-wake file.wav ...` runs recordings through the recognizer that waits for the name.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-wake") {
        Task {
            for path in CommandLine.arguments[(flag + 1)...] {
                do {
                    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
                    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
                    try file.read(into: buffer)
                    let start = Date(), text = try await Dictation.transcribe([buffer], "pl-PL")
                    print("\(text) -> \(WakeListener.afterName(text).map { "called, then “\($0)”" } ?? (WakeListener.isGreeting(text) ? "greeting" : "not called"))", String(format: "%.2f s", Date().timeIntervalSince(start)))
                } catch { print("failed:", error.localizedDescription) }
            }
            var claps = ClapDetector()
            func fires(_ bangs: [Double], length: Double, seconds: Double = 3) -> Bool {
                var fired = false
                for slice in 0..<Int(seconds / 0.005) {
                    let now = Double(slice) * 0.005
                    if claps.feed(bangs.contains { now >= $0 && now < $0 + length } ? 0.6 : 0.005, 0.005) { fired = true }
                }
                return fired
            }
            print("two claps:", fires([1, 1.4], length: 0.02), " one:", fires([1], length: 0.02), " three:", fires([1, 1.3, 1.6], length: 0.02),
                  " two long sounds:", fires([1, 1.5], length: 0.3))
            exit(0)
        }
        app.run()
    }
    // `--test-discord out.txt` writes what can be seen of the open conversation: counts only, no words. Start it with `open`,
    // so macOS checks Toolbox's own permission.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-discord"), CommandLine.arguments.count > flag + 1 {
        Task {
            let start = Date(), front = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
            var text: String
            do { text = try await Discord.describe() } catch { text = "failed: " + error.localizedDescription + " [" + Discord.debug + "]" }
            text += String(format: ", %.2f s", Date().timeIntervalSince(start)) + ", in front: \(front) -> \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "")"
            text += ", microphone allowed: \(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized), accessibility: \(AXIsProcessTrusted()), screen: \(CGPreflightScreenCaptureAccess())"
            try? text.write(toFile: CommandLine.arguments[flag + 1], atomically: true, encoding: .utf8)
            exit(0)
        }
        app.run()
    }
    // `--test-mic out.txt` opens the microphone like the wake listener for six seconds and writes loudness only, no sound.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-mic"), CommandLine.arguments.count > flag + 1 {
        Task {
            let text = CommandLine.arguments.contains("live") ? await WakeListener.live(14) : await WakeListener.measure(6)
            try? text.write(toFile: CommandLine.arguments[flag + 1], atomically: true, encoding: .utf8)
            exit(0)
        }
        app.run()
    }
    // `--test-send pid out.txt text` writes to a test page in the background.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-send"), CommandLine.arguments.count > flag + 3, let pid = pid_t(CommandLine.arguments[flag + 1]) {
        Task {
            try? await Discord.probe(pid, CommandLine.arguments[flag + 3]).write(toFile: CommandLine.arguments[flag + 2], atomically: true, encoding: .utf8)
            exit(0)
        }
        app.run()
    }
    // `--test-line out.txt` opens the conversation line for five seconds: formats and loudness, no sound kept.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-line"), CommandLine.arguments.count > flag + 1 {
        Task { @MainActor in
            final class Count: @unchecked Sendable { var buffers = 0, loudest: Float = 0, shape = "" }
            let line = Line(), count = Count()
            var text = "input before \(line.engine.inputNode.outputFormat(forBus: 0))\n"
            do { try line.start() } catch { text += "start failed: \(error)\n" }
            text += "format \(line.format), running \(line.engine.isRunning)\n"
            line.listen { buffer in
                count.buffers += 1
                count.shape = "\(buffer.format)"
                if let data = buffer.floatChannelData?[0] { for i in 0..<Int(buffer.frameLength) { count.loudest = max(count.loudest, abs(data[i])) } }
            }
            try? await Task.sleep(for: .seconds(5))
            text += "buffers \(count.buffers), loudest \(count.loudest), \(count.shape)\n"
            line.stop()
            try? text.write(toFile: CommandLine.arguments[flag + 1], atomically: true, encoding: .utf8)
            exit(0)
        }
        app.run()
    }
    // `--test-flow a.wav b.wav ...` sends recordings through the conversation's recognizer, then asks Xera with what is on screen,
    // without bringing any window forward and without remembering anything.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-flow") {
        Task { @MainActor in
            let xera = Xera(memory: Memory(temporary: true)), dictation = Dictation(), line = Line()
            for path in CommandLine.arguments[(flag + 1)...] {
                do {
                    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
                    let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
                    let whole = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
                    try file.read(into: whole)
                    let converter = AVAudioConverter(from: file.processingFormat, to: mono)!
                    let sound = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(Double(file.length) * 48000 / file.processingFormat.sampleRate) + 100)!
                    var given = false
                    converter.convert(to: sound, error: nil) { _, status in
                        if given { status.pointee = .endOfStream; return nil }
                        given = true; status.pointee = .haveData; return whole
                    }
                    try await dictation.start("pl-PL", line: line) { _ in }
                    var start = 0
                    while start < Int(sound.frameLength) {
                        let count = min(2048, Int(sound.frameLength) - start)
                        let piece = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 2048)!
                        piece.frameLength = AVAudioFrameCount(count)
                        piece.floatChannelData![0].update(from: sound.floatChannelData![0] + start, count: count)
                        line.pretend(piece)
                        start += count
                        try await Task.sleep(for: .milliseconds(4))
                    }
                    let ended = Date()
                    let text = Understanding.fixNames(try await dictation.stop())
                    print("•", text, String(format: "(recognized %.2f s after the end)", Date().timeIntervalSince(ended)))
                    let begun = Date()
                    let commands = Understanding.commands(text, Understanding.installedApps())
                    print("   ", commands.map { "\($0)".prefix(60) })
                    guard case .chat(let question)? = commands.first else { continue }
                    var screen: String? = nil
                    if ScreenReader.needed(question) {
                        let read = Date()
                        screen = await ScreenReader.read(for: question, stepInFront: false)
                        print("    screen:", screen.map { "\($0.prefix(40).split(separator: "\n").first ?? "") \($0.count) letters" } ?? "none", String(format: "%.2f s", Date().timeIntervalSince(read)))
                    }
                    var first: Double?
                    var reply = try await xera.answer(question, screen: screen) { _ in if first == nil { first = Date().timeIntervalSince(begun) } }
                    if case .order("look", _) = reply {
                        print("    asked to look")
                        screen = await ScreenReader.read(for: question, stepInFront: false)
                        reply = try await xera.answer(question, screen: screen) { _ in if first == nil { first = Date().timeIntervalSince(begun) } }
                    }
                    print("   ", "\(reply)".prefix(400), first.map { String(format: "first sentence %.2f s", $0) } ?? "")
                } catch { print("failed:", error.localizedDescription) }
            }
            xera.gemma.stop()
            exit(0)
        }
        app.run()
    }
    // `--test-chat` reads the open Discord conversation without bringing it forward, explains it and drafts a reply. Sends nothing.
    if CommandLine.arguments.contains("--test-chat"), let out = CommandLine.arguments.last {
        Task { @MainActor in
            let xera = Xera(memory: Memory(temporary: true))
            var lines: [String] = []
            do {
                var start = Date()
                let chat = try await Discord.read(stepInFront: false)
                lines.append(String(format: "read %.2f s, %d letters", Date().timeIntervalSince(start), chat.text.count))
                start = Date()
                lines.append("explained: " + (try await xera.explain("co ziomek napisał, o co mu chodzi", chat: chat.text)))
                lines.append(String(format: "  %.2f s", Date().timeIntervalSince(start)))
                start = Date()
                lines.append("draft: " + (try await xera.reply("odpisz mu że spoko", chat: chat.text)))
                lines.append(String(format: "  %.2f s", Date().timeIntervalSince(start)))
            } catch { lines.append("failed: \(error.localizedDescription) \(Discord.debug)") }
            xera.gemma.stop()
            try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            exit(0)
        }
        app.run()
    }
    // `--test-scene "turn" ...` plays turns of a conversation about a made-up Discord chat. Sends nothing.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-scene") {
        Task { @MainActor in
            let xera = Xera(memory: Memory(temporary: true))
            let chat = """
            Mati: ktoś gra dziś w cs?
            Nico: yo guys
            Nico: is the video editor out yet? i saw something about it in announcements
            Kacper: chyba jeszcze nie
            """
            xera.saw("Discord, rozmowa „general”:\n" + chat)
            for text in CommandLine.arguments[(flag + 1)...] {
                let start = Date()
                do {
                    let rules = Understanding.commands(text, Understanding.installedApps())
                    var line = "• \(text)\n    rules: \(rules.map { "\($0)".prefix(50) })"
                    if case .reply(let wish, _)? = rules.first {
                        let message = try await xera.reply(wish, chat: chat)
                        xera.memory.add(wish, "Napisałam taką odpowiedź: \(message)")
                        line += "\n    draft: \(message)"
                    } else if case .chat(let question)? = rules.first {
                        let reply = try await xera.answer(question) { _ in }
                        switch reply {
                        case .talk(let said):
                            xera.memory.add(question, said)
                            line += "\n    says: \(said)"
                        case .order(let verb, let rest):
                            line += "\n    order: \(verb) \(rest)"
                            if verb == "reply" {
                                let message = try await xera.reply(rest.count > 6 ? rest : question, chat: chat)
                                xera.memory.add(question, "Napisałam taką odpowiedź: \(message)")
                                line += "\n    draft: \(message)"
                            }
                        }
                    }
                    print(line + String(format: "  (%.1f s)", Date().timeIntervalSince(start)))
                } catch { print("failed:", error.localizedDescription) }
            }
            xera.gemma.stop()
            exit(0)
        }
        app.run()
    }
    // `--test-voice out.wav F1 "text"` writes the spoken text to a file and says how long it took.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-voice"), CommandLine.arguments.count > flag + 3 {
        do {
            var start = Date()
            let voice = try Synthesizer(voice: CommandLine.arguments[flag + 2])
            print("load", String(format: "%.2f s", Date().timeIntervalSince(start)))
            for round in 1...2 {
                start = Date()
                let text = CommandLine.arguments[flag + 3], sound = try voice.sound(text, language: language(of: text))
                print("round \(round): made", String(format: "%.2f s in %.2f s", Double(sound.count) / Synthesizer.rate, Date().timeIntervalSince(start)))
                let format = AVAudioFormat(standardFormatWithSampleRate: Synthesizer.rate, channels: 1)!
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sound.count))!
                buffer.frameLength = buffer.frameCapacity
                for i in sound.indices { buffer.floatChannelData![0][i] = sound[i] }
                try AVAudioFile(forWriting: URL(fileURLWithPath: CommandLine.arguments[flag + 1]), settings: format.settings).write(from: buffer)
            }
        } catch { print("voice failed:", error.localizedDescription) }
        exit(0)
    }
    // `--test-hide com.some.app` hides that app's icon for three seconds.
    if let flag = CommandLine.arguments.firstIndex(of: "--test-hide"), CommandLine.arguments.count > flag + 1 {
        let keep = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)).subtracting([CommandLine.arguments[flag + 1]])
        print("available:", MenuBarHidingAvailable())
        MenuBarHidingBegin((0..<64).map { NSNumber(value: $0) }, keep.sorted()) { hold in
            print("hidden:", hold != nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if let hold { MenuBarHidingEnd(hold) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
            }
        }
        app.run()
    }
    // `--test-deafen` switches deafen on and straight off again, printing what the devices report.
    if CommandLine.arguments.contains("--test-deafen") {
        let deafen = Deafen()
        func report(_ step: String) {
            print(step, "mics:", Audio.microphones().map { Audio.isMuted($0, .input) },
                  "speaker:", Audio.speaker().map { Audio.isMuted($0, .output) } as Any)
        }
        report("before")
        print("problem:", deafen.turnOn() ?? "none")
        report("on    ")
        deafen.turnOff()
        report("off   ")
        exit(0)
    }
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
