import AppKit
import CadenceCore
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Macht während der Aufnahme alle paar Sekunden ein Bild vom Meeting-Fenster und speichert es,
/// wenn eine neue Folie zu sehen ist (geteilte Präsentation). Fotografiert wird nur das Fenster der
/// Meeting-App, nie der ganze Bildschirm.
@MainActor
final class SlideCapture {
    /// Ein gespeichertes Bild: Dateiname relativ zum Gesprächsordner und Zeit seit Aufnahmebeginn.
    typealias SlideHandler = @MainActor (_ fileName: String, _ time: Double) -> Void

    private var task: Task<Void, Never>?
    private var detector = SlideChangeDetector()
    private var folder: URL?
    private var startDate = Date()
    private var bundlePrefixes: [String] = []
    private var nextFileName: () -> String = { "" }
    private var onSlide: SlideHandler?
    private(set) var isRunning = false
    /// Gesetzt, wenn die Bildschirmaufnahme nicht erlaubt ist.
    private(set) var permissionProblem = false

    static let interval: Duration = .seconds(2)

    /// Hat Cadence die Erlaubnis zur Bildschirmaufnahme? (Fragt nicht nach.)
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Fragt einmalig nach der Erlaubnis (öffnet den Systemdialog).
    @discardableResult
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    func start(target: SystemAudioTarget, folder: URL, startDate: Date,
               nextFileName: @escaping () -> String, onSlide: @escaping SlideHandler) {
        stop()
        self.folder = folder
        self.startDate = startDate
        self.nextFileName = nextFileName
        self.onSlide = onSlide
        detector = SlideChangeDetector()
        switch target {
        case .app(let bundleID, _): bundlePrefixes = AudioSourceCatalog.bundlePrefixes(for: bundleID)
        case .allSystemAudio: bundlePrefixes = Array(AudioSourceCatalog.knownMeetingBundlePrefixes.keys)
        }
        isRunning = true
        permissionProblem = false
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        isRunning = false
    }

    /// Von Hand: aktuelles Meeting-Fenster sofort speichern.
    func captureNow() async -> Bool {
        guard let shot = await grab() else { return false }
        let time = Date().timeIntervalSince(startDate)
        detector.markSaved(shot.thumbnail, at: time)
        return save(shot.image, at: time)
    }

    private func tick() async {
        guard let shot = await grab() else { return }
        let time = Date().timeIntervalSince(startDate)
        if detector.feed(shot.thumbnail, at: time) {
            _ = save(shot.image, at: time)
        }
    }

    // MARK: - Aufnahme

    /// Größtes sichtbares Fenster der Meeting-App (bei Teams z. B. das Besprechungsfenster mit der Folie).
    private func meetingWindow() async -> SCWindow? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            permissionProblem = false
            let own = Bundle.main.bundleIdentifier
            return content.windows
                .filter { window in
                    guard window.isOnScreen, window.windowLayer == 0,
                          window.frame.width >= 480, window.frame.height >= 320,
                          let bundleID = window.owningApplication?.bundleIdentifier, bundleID != own else { return false }
                    return bundlePrefixes.contains { bundleID.hasPrefix($0) }
                }
                .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        } catch {
            // Meist fehlt die Erlaubnis „Bildschirm- & Systemaudioaufnahme“.
            permissionProblem = true
            return nil
        }
    }

    private func grab() async -> (image: CGImage, thumbnail: [UInt8])? {
        guard let window = await meetingWindow() else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        // Scharf genug zum Lesen, aber nicht riesig.
        let scale = min(2.0, 1920 / max(window.frame.width, 1))
        configuration.width = Int(window.frame.width * scale)
        configuration.height = Int(window.frame.height * scale)
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration),
              let thumbnail = Self.thumbnail(of: image) else { return nil }
        return (image, thumbnail)
    }

    /// 64 × 36 Graustufen zum Vergleichen.
    static func thumbnail(of image: CGImage, width: Int = 64, height: Int = 36) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }

    private func save(_ image: CGImage, at time: Double) -> Bool {
        guard let folder else { return false }
        let fileName = nextFileName()
        let url = folder.appendingPathComponent(fileName)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return false }
        onSlide?(fileName, time)
        return true
    }
}
