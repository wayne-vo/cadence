import AVFoundation
import AudioToolbox
import Foundation

/// Nimmt das eigene Mikrofon als separate Spur auf.
final class MicrophoneCapture {
    typealias BufferHandler = @Sendable (AVAudioPCMBuffer) -> Void

    /// Pro Aufnahme neu: Eine wiederverwendete Engine behält nach Gerätewechseln oder
    /// Echounterdrückung manchmal ein veraltetes Format und liefert dann gar nichts.
    private var engine = AVAudioEngine()
    private(set) var isRunning = false
    private var configurationObserver: NSObjectProtocol?
    private var settings: (voiceProcessing: Bool, deviceUID: String?, handler: BufferHandler)?
    private let lastBuffer = Locked(Date())

    /// Sekunden seit dem letzten Puffer vom Mikrofon. Ein laufendes Mikro liefert ständig Daten,
    /// auch bei Stille. Bleiben sie aus, hat ein anderes Programm (z. B. Teams beim Anruf) das Gerät
    /// umkonfiguriert und die Engine angehalten.
    var secondsSinceLastBuffer: Double {
        guard isRunning else { return 0 }
        return Date().timeIntervalSince(lastBuffer.withLock { $0 })
    }

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// - Parameter voiceProcessing: Apples Echounterdrückung. Hilfreich ohne Kopfhörer, damit die
    ///   Stimmen der Gegenseite aus den Lautsprechern nicht zusätzlich als „du“ transkribiert werden.
    /// - Parameter deviceUID: bestimmtes Eingangsgerät; `nil` = Systemstandard.
    func start(voiceProcessing: Bool, deviceUID: String? = nil, handler: @escaping BufferHandler) throws {
        guard !isRunning else { return }
        settings = (voiceProcessing, deviceUID, handler)
        try startEngine()
        isRunning = true
    }

    /// Engine neu aufbauen, z. B. nachdem Teams beim Anrufstart das Mikro umgestellt hat.
    func restart() throws {
        guard isRunning else { return }
        tearDownEngine()
        try startEngine()
    }

    private func startEngine() throws {
        guard let settings else { return }
        engine = AVAudioEngine()
        let input = engine.inputNode
        // Eingangsgerät immer ausdrücklich setzen, auch wenn es der Standard ist. Sonst baut die Engine
        // ein Aggregate aus Standard-Eingang und -Ausgabe, dessen Takt dann z. B. ein Bluetooth-Lautsprecher
        // ist – jedes Öffnen und Schließen durch Teams stört dann das Mikro. Mit Echounterdrückung nur
        // bei einem anderen als dem Standard-Mikro (wie bisher), sie braucht das Paar aus Ein- und Ausgabe.
        let explicitDevice = settings.deviceUID.flatMap(InputDevices.device(uid:)) ?? InputDevices.defaultInput()
        if var deviceID = explicitDevice, deviceID != kAudioObjectUnknown,
           !settings.voiceProcessing || deviceID != InputDevices.defaultInput(),
           let unit = input.audioUnit {
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)),
                      String(localized: "Mikrofon auswählen"))
        }
        if settings.voiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            // Andere Apps (Teams!) nicht leiser drehen.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "Cadence", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Kein Mikrofon gefunden.")])
        }
        let handler = settings.handler
        let lastBuffer = self.lastBuffer
        lastBuffer.withLock { $0 = Date() }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            lastBuffer.withLock { $0 = Date() }
            handler(buffer)
        }
        // Ändert ein anderes Programm Format oder Gerät (Teams beim Anrufstart), hält AVAudioEngine an
        // und meldet das hier. Dann sofort neu aufbauen, sonst kommt vom Mikro nichts mehr.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self, self.isRunning else { return }
            try? self.restart()
        }
        engine.prepare()
        try engine.start()
    }

    private func tearDownEngine() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if engine.inputNode.isVoiceProcessingEnabled {
            try? engine.inputNode.setVoiceProcessingEnabled(false)
        }
    }

    func stop() {
        guard isRunning else { return }
        tearDownEngine()
        settings = nil
        isRunning = false
    }
}
