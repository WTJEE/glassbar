import AppKit
import AVFoundation
import ImageIO
import NaturalLanguage
import Translation
import UniformTypeIdentifiers

/// Everything Toolbox produces goes here. Movies needs no extra folder permission.
func outputURL(_ name: String, _ type: String) throws -> URL {
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Toolbox")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var url = folder.appendingPathComponent("\(name).\(type)")
    var number = 2
    while FileManager.default.fileExists(atPath: url.path) {
        url = folder.appendingPathComponent("\(name) \(number).\(type)")
        number += 1
    }
    return url
}

func fileSize(_ url: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
}

func readable(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// MARK: - Translation (Apple's, on this Mac)

enum TranslationResult {
    case done(String)
    case needsLanguages
}

/// Polish becomes English, everything else becomes Polish.
func translate(_ text: String) async throws -> TranslationResult {
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(text)
    guard let found = recognizer.dominantLanguage else { throw Problem("Could not tell the language") }
    return try await translate(text, from: Locale.Language(identifier: found.rawValue),
                               to: Locale.Language(identifier: found == .polish ? "en" : "pl"))
}

func translate(_ text: String, from source: Locale.Language, to target: Locale.Language) async throws -> TranslationResult {
    switch await LanguageAvailability().status(from: source, to: target) {
    case .installed:
        return .done(try await TranslationSession(installedSource: source, target: target).translate(text).targetText)
    case .supported:
        return .needsLanguages
    default:
        throw Problem("This language is not supported")
    }
}

// MARK: - Recording

/// Dim overlay to drag a rectangle on. Returns it in global screen points, origin at the top left.
@MainActor
final class RegionPicker: NSView {
    private static var windows: [NSWindow] = []
    private static var finish: ((CGRect?) -> Void)?
    private var start: NSPoint?
    private var area = NSRect.zero

    private final class Overlay: NSPanel {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { MainActor.assumeIsolated { RegionPicker.end(nil) } }
    }

    static func pick(_ done: @escaping (CGRect?) -> Void) {
        end(nil)
        finish = done
        windows = NSScreen.screens.map { screen in
            let window = Overlay(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = .screenSaver
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.contentView = RegionPicker(frame: NSRect(origin: .zero, size: screen.frame.size))
            window.makeKeyAndOrderFront(nil)
            return window
        }
    }

    private static func end(_ area: CGRect?) {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        let done = finish
        finish = nil
        done?(area)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill()
        bounds.fill()
        guard area.width > 0 else { return }
        NSColor.clear.setFill()
        area.fill(using: .copy)
        NSColor.white.setStroke()
        NSBezierPath(rect: area.insetBy(dx: -0.5, dy: -0.5)).stroke()
    }

    override func mouseDown(with event: NSEvent) { start = convert(event.locationInWindow, from: nil) }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let now = convert(event.locationInWindow, from: nil)
        area = NSRect(x: min(start.x, now.x), y: min(start.y, now.y), width: abs(now.x - start.x), height: abs(now.y - start.y))
            .intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let window, area.width > 20, area.height > 20 else { return Self.end(nil) }
        let global = window.convertToScreen(area)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        Self.end(CGRect(x: global.minX, y: top - global.maxY, width: global.width, height: global.height).integral)
    }
}

/// Records with macOS's own tool, which writes the movie when it is interrupted.
func startRecording(_ area: CGRect, to url: URL, ended: @escaping () -> Void) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-v", "-x", "-V", "30",        // at most 30 seconds
                         "-R", "\(Int(area.minX)),\(Int(area.minY)),\(Int(area.width)),\(Int(area.height))", url.path]
    process.terminationHandler = { _ in ended() }
    try process.run()
    return process
}

func makeGIF(from movie: URL, to url: URL) async throws {
    let asset = AVURLAsset(url: movie)
    let seconds = try await asset.load(.duration).seconds
    guard seconds > 0 else { throw Problem("The recording is empty") }
    let rate = 15.0
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 800, height: 800)
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 60)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 60)

    let count = max(1, Int(seconds * rate))
    guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, count, nil)
    else { throw Problem("Could not write the GIF") }
    CGImageDestinationSetProperties(file, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
    let frame = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 1 / rate]] as CFDictionary
    var last: CGImage?
    for i in 0..<count {
        // The very last moment may have no frame of its own; repeat the previous one.
        if let image = try? await generator.image(at: CMTime(seconds: Double(i) / rate, preferredTimescale: 600)).image { last = image }
        if let last { CGImageDestinationAddImage(file, last, frame) }
    }
    guard last != nil, CGImageDestinationFinalize(file) else { throw Problem("Could not write the GIF") }
}

// MARK: - Compression. The original is never touched.

let discordLimit: Int64 = 10_000_000

func compress(_ source: URL) async throws -> URL {
    let type = UTType(filenameExtension: source.pathExtension) ?? .data
    let name = source.deletingPathExtension().lastPathComponent + " small"
    let result: URL
    if type.conforms(to: .image) {
        result = try compressImage(source, name)
    } else if type.conforms(to: .movie) {
        result = try await compressMovie(source, name)
    } else {
        throw Problem("Only images and videos")
    }
    if fileSize(result) >= fileSize(source) {
        try? FileManager.default.removeItem(at: result)
        throw Problem("\(source.lastPathComponent) is already small")
    }
    return result
}

private func compressImage(_ source: URL, _ name: String) throws -> URL {
    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                   kCGImageSourceThumbnailMaxPixelSize: 2048] as [CFString: Any]
    guard let file = CGImageSourceCreateWithURL(source as CFURL, nil) else { throw Problem("Could not read the image") }
    guard CGImageSourceGetCount(file) == 1 else { throw Problem("Animated images are not supported") }
    guard let image = CGImageSourceCreateThumbnailAtIndex(file, 0, options as CFDictionary) else { throw Problem("Could not read the image") }
    // JPEG has no transparency, so only images that use it stay PNG.
    let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) || !hasClearPixels(image)
    let url = try outputURL(name, opaque ? "jpg" : "png")
    let type = opaque ? UTType.jpeg : UTType.png
    guard let out = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw Problem("Could not write the image") }
    CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw Problem("Could not write the image") }
    return url
}

private func hasClearPixels(_ image: CGImage) -> Bool {
    let side = 256
    var alpha = [UInt8](repeating: 0, count: side * side)
    let context = CGContext(data: &alpha, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
    context?.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
    return alpha.contains { $0 < 250 }
}

/// Largest picture that fits Discord's free upload limit; the smallest one if none does.
private func compressMovie(_ source: URL, _ name: String) async throws -> URL {
    let asset = AVURLAsset(url: source)
    var best: URL?
    for preset in [AVAssetExportPreset1920x1080, AVAssetExportPreset1280x720, AVAssetExportPreset960x540,
                   AVAssetExportPreset640x480, AVAssetExportPresetLowQuality] {
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
        export.shouldOptimizeForNetworkUse = true
        let smallest = preset == AVAssetExportPresetLowQuality
        // Skip sizes that clearly will not fit rather than encoding them for nothing.
        if !smallest, let guess = try? await export.estimatedOutputFileLengthInBytes, guess > discordLimit * 3 / 2 { continue }
        let url = try outputURL(name, "mp4")
        do { try await export.export(to: url, as: .mp4) } catch {
            try? FileManager.default.removeItem(at: url)
            continue
        }
        if let best { try? FileManager.default.removeItem(at: best) }
        best = url
        if fileSize(url) <= discordLimit { break }
    }
    guard let best else { throw Problem("Could not convert this video") }
    return best
}
