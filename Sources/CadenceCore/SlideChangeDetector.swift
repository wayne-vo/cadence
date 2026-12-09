import Foundation

/// Entscheidet, wann ein Bildschirmfoto eine neue Folie zeigt.
///
/// Arbeitet auf kleinen Graustufen-Vorschaubildern (z. B. 64 × 36 Pixel), die regelmäßig vom
/// Meeting-Fenster gemacht werden. Gespeichert wird ein Bild, wenn
/// 1. das Fenster zur Ruhe gekommen ist (zwei Aufnahmen hintereinander fast gleich – eine Folie
///    steht, während Videobilder sich ständig bewegen und Animationen noch laufen), und
/// 2. es sich deutlich vom zuletzt gespeicherten Bild unterscheidet (neue Folie), und
/// 3. seit dem letzten Bild etwas Zeit vergangen ist.
///
/// Das erste ruhige Bild dient als Ausgangspunkt (meist die Meeting-Ansicht ohne geteilten
/// Inhalt) und wird nicht gespeichert.
public struct SlideChangeDetector: Sendable {
    public struct Configuration: Sendable {
        /// Ab dieser Helligkeitsänderung (0…255) gilt ein Pixel als verändert.
        public var pixelThreshold: Int = 24
        /// Höchstens so viele veränderte Pixel zwischen zwei Aufnahmen, damit das Bild als ruhig gilt.
        public var stableFraction: Double = 0.03
        /// Mindestens so viele veränderte Pixel gegenüber dem letzten gespeicherten Bild für eine neue Folie.
        public var changeFraction: Double = 0.08
        /// So viele ruhige Aufnahmen in Folge braucht es.
        public var stableSamples: Int = 2
        /// Mindestabstand zwischen zwei gespeicherten Bildern in Sekunden.
        public var minInterval: Double = 5
        /// Obergrenze pro Gespräch.
        public var maxScreenshots: Int = 300

        public init() {}
    }

    public var configuration: Configuration
    private var previous: [UInt8]?
    private var reference: [UInt8]?
    private var stableCount = 0
    private var lastSavedTime: Double = -.infinity
    public private(set) var savedCount = 0

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Anteil veränderter Pixel zwischen zwei gleich großen Vorschaubildern.
    public static func changedFraction(_ a: [UInt8], _ b: [UInt8], threshold: Int) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var changed = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > threshold { changed += 1 }
        return Double(changed) / Double(a.count)
    }

    /// Neues Vorschaubild. Gibt `true` zurück, wenn das zugehörige Bild gespeichert werden soll.
    public mutating func feed(_ thumbnail: [UInt8], at time: Double) -> Bool {
        defer { previous = thumbnail }
        guard let previous, previous.count == thumbnail.count else {
            stableCount = 0
            return false
        }
        let motion = Self.changedFraction(previous, thumbnail, threshold: configuration.pixelThreshold)
        stableCount = motion <= configuration.stableFraction ? stableCount + 1 : 0
        guard stableCount >= configuration.stableSamples else { return false }

        guard let reference, reference.count == thumbnail.count else {
            // Erstes ruhiges Bild: Ausgangspunkt merken, nicht speichern.
            self.reference = thumbnail
            return false
        }
        let change = Self.changedFraction(reference, thumbnail, threshold: configuration.pixelThreshold)
        guard change >= configuration.changeFraction,
              time - lastSavedTime >= configuration.minInterval,
              savedCount < configuration.maxScreenshots else { return false }
        self.reference = thumbnail
        lastSavedTime = time
        savedCount += 1
        return true
    }

    /// Von Hand ausgelöstes Bild als neuen Vergleichspunkt übernehmen.
    public mutating func markSaved(_ thumbnail: [UInt8], at time: Double) {
        reference = thumbnail
        lastSavedTime = time
        savedCount += 1
    }
}
