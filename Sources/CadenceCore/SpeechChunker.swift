import Foundation

/// Ein fertiger Audioabschnitt (16 kHz mono), bereit für die Transkription.
public struct SpeechChunk: Sendable {
    public var source: AudioSource
    /// Startzeit in Sekunden seit Aufnahmebeginn.
    public var startTime: Double
    public var samples: [Float]
    /// Sekunden mit anhaltendem Sprachpegel (Silben, keine einzelnen Klicks). Hilft, Halluzinationen
    /// bei Stille oder Geräuschen zu erkennen.
    public var voicedSeconds: Double = 0

    public var duration: Double { Double(samples.count) / SpeechChunker.sampleRate }
}

/// Zerlegt einen kontinuierlichen 16-kHz-Strom in sprachnahe Abschnitte.
///
/// Einfache, robuste Energie-VAD: Ein Abschnitt wird abgeschlossen, sobald nach Sprache eine
/// kurze Pause kommt (natürliche Satzgrenze) oder eine Maximallänge erreicht ist. Reine Stille
/// wird verworfen, damit Whisper keine Fantasietexte („Vielen Dank fürs Zuschauen“) erzeugt.
///
/// Kurze Geräusche (Tastatur, Mausklick, Räuspern) überschreiten zwar kurz den Pegel, sind aber
/// keine Sprache. Deshalb zählen nur Fenster, die zu einem zusammenhängenden lauten Stück von
/// mindestens `minVoicedRun` gehören – Silben sind länger als ein Klick. Gleichmäßiges Rauschen
/// knapp über der Schwelle (Lüfter, Automatik-Pegel des Mikros) hebt das Grundrauschen langsam an,
/// damit es nicht dauerhaft als Sprache gilt.
public struct SpeechChunker: Sendable {
    public static let sampleRate: Double = 16_000

    public struct Configuration: Sendable {
        /// Länge eines Analysefensters.
        public var frameDuration: Double = 0.03
        /// Pause, nach der ein Abschnitt abgeschlossen wird.
        public var silenceToCut: Double = 0.7
        public var minChunkDuration: Double = 1.2
        public var maxChunkDuration: Double = 25
        /// Mindestanteil an „Sprach“-Fenstern, damit ein Abschnitt überhaupt transkribiert wird.
        public var minVoicedRatio: Double = 0.08
        /// Absolute Untergrenze für den RMS-Pegel, ab dem ein Fenster als Sprache gilt.
        public var minThreshold: Float = 0.004
        /// Faktor über dem geschätzten Grundrauschen.
        public var noiseFactor: Float = 3.0
        /// Kürzestes zusammenhängendes lautes Stück, das als Sprache zählt (Klicks sind kürzer).
        public var minVoicedRun: Double = 0.12
        /// So viel anhaltende Sprache muss ein Abschnitt mindestens enthalten.
        public var minVoicedSeconds: Double = 0.3

        public init() {}

        /// Für die Live-Ansicht: kürzere Abschnitte, damit Text schon während des Sprechens erscheint.
        /// Auch bei Musik oder durchgehendem Reden (Podcast) wird spätestens nach 8 Sekunden geschnitten.
        public static var live: Configuration {
            var configuration = Configuration()
            configuration.silenceToCut = 0.45
            configuration.minChunkDuration = 1.0
            configuration.maxChunkDuration = 8
            return configuration
        }

        /// Fürs eigene Mikrofon: empfindlicher. Leise Mikros (Webcam, Teams senkt die Empfindlichkeit)
        /// liegen mit der Stimme nur gut doppelt so hoch wie das Grundrauschen; bei Faktor 3 fiel
        /// alles nach dem ersten Satz unter die Schwelle.
        public func forMicrophone() -> Configuration {
            var configuration = self
            configuration.noiseFactor = 2.0
            return configuration
        }

        public static func `for`(_ source: AudioSource, live: Bool) -> Configuration {
            let base = live ? Configuration.live : Configuration()
            return source == .microphone ? base.forMicrophone() : base
        }
    }

    public let source: AudioSource
    public var configuration: Configuration

    private var buffer: [Float] = []
    private var bufferStartSample: Int = 0
    private var totalSamples: Int = 0
    private var pending: [Float] = []
    private var voicedFrames = 0
    /// Fenster, die zu einem ausreichend langen lauten Stück gehören.
    private var sustainedFrames = 0
    private var currentRun = 0
    private var frames = 0
    private var trailingSilentFrames = 0
    private var hasSpeech = false
    private var noiseFloor: Float = 0.002

    public init(source: AudioSource, configuration: Configuration = Configuration()) {
        self.source = source
        self.configuration = configuration
    }

    private var frameLength: Int { Int(configuration.frameDuration * Self.sampleRate) }

    /// Aktueller Pegel (RMS des letzten Fensters) – für die Pegelanzeige.
    public private(set) var lastLevel: Float = 0

    /// Neue Samples anhängen. Gibt abgeschlossene Abschnitte zurück.
    public mutating func append(_ samples: [Float]) -> [SpeechChunk] {
        var output: [SpeechChunk] = []
        pending.append(contentsOf: samples)
        let length = frameLength
        var offset = 0
        while pending.count - offset >= length {
            let frame = Array(pending[offset..<(offset + length)])
            offset += length
            if let chunk = process(frame: frame) { output.append(chunk) }
        }
        pending.removeFirst(offset)
        return output
    }

    /// Restpuffer als letzten Abschnitt ausgeben (beim Stoppen).
    public mutating func flush() -> SpeechChunk? {
        if !pending.isEmpty {
            if buffer.isEmpty { bufferStartSample = totalSamples }
            buffer.append(contentsOf: pending)
            totalSamples += pending.count
            pending.removeAll()
        }
        return cut(force: true)
    }

    private mutating func process(frame: [Float]) -> SpeechChunk? {
        if buffer.isEmpty { bufferStartSample = totalSamples }
        buffer.append(contentsOf: frame)
        totalSamples += frame.count
        frames += 1

        let level = Self.rms(frame)
        lastLevel = level
        let threshold = max(configuration.minThreshold, noiseFloor * configuration.noiseFactor)
        let voiced = level > threshold
        let minRun = max(1, Int((configuration.minVoicedRun / configuration.frameDuration).rounded()))
        if voiced {
            voicedFrames += 1
            currentRun += 1
            if currentRun == minRun {
                // Das laute Stück ist lang genug: alle seine Fenster zählen als Sprache.
                sustainedFrames += minRun
                trailingSilentFrames = 0
                hasSpeech = true
            } else if currentRun > minRun {
                sustainedFrames += 1
                trailingSilentFrames = 0
            } else {
                // Noch zu kurz, um Sprache zu sein (vielleicht nur ein Klick).
                trailingSilentFrames += 1
            }
            if Double(currentRun) * configuration.frameDuration > 10 {
                // Zehn Sekunden ohne die kleinste Pause: Das ist kein Sprechen, sondern ein Dauergeräusch
                // (Lüfter, Brummen, hochgeregeltes Mikro). Grundrauschen zügig nachziehen.
                noiseFloor = noiseFloor * 0.99 + level * 0.01
            } else if level < noiseFloor * configuration.noiseFactor * 2 {
                // Knapp über der Schwelle: Könnte gleichmäßiges Rauschen sein. Grundrauschen ganz langsam
                // anheben; echte Sprache ist lauter und hat Pausen, in denen es wieder sinkt.
                noiseFloor = noiseFloor * 0.999 + level * 0.001
            }
        } else {
            currentRun = 0
            trailingSilentFrames += 1
            // Grundrauschen an ruhige Fenster anpassen.
            noiseFloor = noiseFloor * 0.98 + level * 0.02
        }

        let duration = Double(buffer.count) / Self.sampleRate
        let silence = Double(trailingSilentFrames) * configuration.frameDuration

        if !hasSpeech {
            // Reine Stille nicht endlos ansammeln: nur ein kurzes Vorlauf-Polster behalten.
            let keep = Int(0.3 * Self.sampleRate)
            if buffer.count > keep * 2 {
                let drop = buffer.count - keep
                buffer.removeFirst(drop)
                bufferStartSample += drop
                frames = 0
                voicedFrames = 0
                sustainedFrames = 0
            }
            return nil
        }

        if duration >= configuration.maxChunkDuration { return cut(force: true) }
        if silence >= configuration.silenceToCut && duration >= configuration.minChunkDuration {
            return cut(force: false)
        }
        return nil
    }

    private mutating func cut(force: Bool) -> SpeechChunk? {
        defer {
            buffer.removeAll(keepingCapacity: true)
            frames = 0
            voicedFrames = 0
            sustainedFrames = 0
            // `currentRun` bleibt: Ein lautes Stück läuft über die Abschnittsgrenze weiter
            // (wichtig, um Dauergeräusch zu erkennen, auch wenn nach maxChunkDuration geschnitten wird).
            trailingSilentFrames = 0
            hasSpeech = false
        }
        guard !buffer.isEmpty, hasSpeech else { return nil }
        let ratio = frames > 0 ? Double(voicedFrames) / Double(frames) : 0
        guard ratio >= configuration.minVoicedRatio else { return nil }
        guard Double(buffer.count) / Self.sampleRate >= 0.5 else { return nil }
        let voicedSeconds = Double(sustainedFrames) * configuration.frameDuration
        guard voicedSeconds >= configuration.minVoicedSeconds else { return nil }
        return SpeechChunk(
            source: source,
            startTime: Double(bufferStartSample) / Self.sampleRate,
            samples: buffer,
            voicedSeconds: voicedSeconds
        )
    }

    public static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }
}
