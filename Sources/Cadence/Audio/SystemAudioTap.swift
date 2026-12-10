import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Schneidet Systemaudio über einen Core Audio Process Tap mit (macOS 14.4+).
///
/// Vorteile gegenüber ScreenCaptureKit: keine Bildschirmaufnahme-Berechtigung nötig, nur
/// „Systemaudioaufnahme“; der Ton bleibt für dich unverändert hörbar; einzelne Apps lassen sich
/// gezielt abgreifen. Ablauf: Tap anlegen → privates Aggregate-Device mit dem Tap bauen →
/// IOProc liest die Samples.
final class SystemAudioTap {
    typealias BufferHandler = @Sendable (AVAudioPCMBuffer) -> Void

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "cadence.systemaudio.io", qos: .userInitiated)
    private(set) var format: AVAudioFormat?
    private(set) var isRunning = false
    private let lastBuffer = Locked(Date())
    private let lastSound = Locked(Date())
    /// Die gewählte App hatte beim Start noch keinen Audioprozess (z. B. Web-App vor dem Beitritt);
    /// dann läuft vorübergehend der Ton aller Apps, bis die App selbst Ton ausgibt.
    private(set) var isFallbackToAllApps = false

    /// Sekunden, seit der Tap zuletzt etwas anderes als exakte Nullen geliefert hat.
    /// Dauerhaft exakte Stille, während Apps Ton ausgeben, heißt meist: fehlende Erlaubnis
    /// „Systemaudioaufnahme“ oder ein hängender Tap.
    var secondsSinceSound: Double {
        guard isRunning else { return 0 }
        return Date().timeIntervalSince(lastSound.withLock { $0 })
    }

    /// Sekunden seit dem letzten Audio-Zyklus. Ein Tap liefert auch bei Stille laufend Daten;
    /// bleibt er aus, ist das Gerät hängen geblieben (z. B. nach einem Bluetooth-Moduswechsel).
    var secondsSinceLastBuffer: Double {
        guard isRunning else { return 0 }
        return Date().timeIntervalSince(lastBuffer.withLock { $0 })
    }

    /// Taktgeber fürs Aggregate: die normale Ausgabe, wenn sie sicher kabelgebunden ist, sonst die
    /// eingebauten Lautsprecher. Bluetooth- und AirPlay-Geräte schlafen ein, wechseln den Modus oder
    /// melden ihren Typ nicht zuverlässig (Echo Dot: „Couldn't get BT format“) – dann läuft das
    /// Aggregate gar nicht an und der Systemton bleibt leer.
    static func clockDevice() throws -> AudioDeviceID {
        let output = try AudioObjectID.defaultOutputDevice()
        if isWired(output) { return output }
        let devices = (try? AudioObjectID.system.readArray(kAudioHardwarePropertyDevices)) ?? []
        let builtIn = devices.first { id in
            (try? id.read(kAudioDevicePropertyTransportType, default: UInt32(0))) == kAudioDeviceTransportTypeBuiltIn
                && hasOutput(id)
        }
        if let builtIn { return builtIn }
        if let system = try? AudioObjectID.defaultSystemOutputDevice(), isWired(system) { return system }
        return output
    }

    /// Sicher kabelgebunden (eingebaut, USB, HDMI/DisplayPort, Thunderbolt …). Alles andere – Bluetooth,
    /// AirPlay, virtuelle Geräte oder ein nicht lesbarer Typ – gilt als unzuverlässig.
    static func isWired(_ device: AudioDeviceID) -> Bool {
        guard device != kAudioObjectUnknown,
              let transport = try? device.read(kAudioDevicePropertyTransportType, default: UInt32(0)) else { return false }
        return [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeHDMI,
                kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypePCI,
                kAudioDeviceTransportTypeFireWire].contains(transport)
    }

    /// Bluetooth, AirPlay oder unbekannt – verträgt sich nicht mit Taktgeber und Echounterdrückung.
    static func isWireless(_ device: AudioDeviceID) -> Bool { !isWired(device) }

    /// Ist die aktuelle Ausgabe nicht sicher kabelgebunden? Geprüft wird die normale Ausgabe (dorthin
    /// spielen Teams & Co.) und die Ausgabe für Hinweistöne.
    /// Zusätzlich zählt jedes drahtlose Ausgabegerät, das gerade von irgendeiner App benutzt wird:
    /// Teams & Co. haben eine eigene Lautsprecher-Einstellung und spielen oft nicht über die Standard-Ausgabe.
    static var outputIsWireless: Bool {
        let devices = [try? AudioObjectID.defaultOutputDevice(), try? AudioObjectID.defaultSystemOutputDevice()]
        if devices.contains(where: { $0.map(isWireless) ?? true }) { return true }
        let all = (try? AudioObjectID.system.readArray(kAudioHardwarePropertyDevices)) ?? []
        return all.contains { id in
            let transport = (try? id.read(kAudioDevicePropertyTransportType, default: UInt32(0))) ?? 0
            return hasOutput(id)
                && [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
                    kAudioDeviceTransportTypeAirPlay].contains(transport)
                && ((try? id.read(kAudioDevicePropertyDeviceIsRunningSomewhere, default: UInt32(0))) ?? 0) != 0
        }
    }

    private static func hasOutput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                              mScope: kAudioObjectPropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    func start(target: SystemAudioTarget, handler: @escaping BufferHandler) throws {
        guard !isRunning else { return }

        // 1) Tap beschreiben
        let description: CATapDescription
        switch target {
        case .allSystemAudio:
            description = Self.globalTap()
            isFallbackToAllApps = false
        case .app(let bundleID, _):
            let processes = AudioSourceCatalog.audioProcessObjects(forBundlePrefix: bundleID)
            if processes.isEmpty {
                // Browser starten ihren Audio-Helfer oft erst beim Beitritt zum Meeting.
                // Statt abzubrechen: erst alles aufnehmen, später auf die App umschalten.
                description = Self.globalTap()
                isFallbackToAllApps = true
            } else {
                description = CATapDescription(stereoMixdownOfProcesses: processes)
                isFallbackToAllApps = false
            }
        }
        description.uuid = UUID()
        description.name = "Cadence"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        try check(AudioHardwareCreateProcessTap(description, &tapID), "Systemaudio-Tap anlegen")

        do {
            // 2) Aggregate-Device mit einem zuverlässigen Ausgabegerät als Taktgeber
            let outputUID = try Self.clockDevice().deviceUID()
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Cadence System Audio",
                kAudioAggregateDeviceUIDKey: "de.cadence.tap.\(UUID().uuidString)",
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString
                ]]
            ]

            var streamDescription = try tapID.tapFormat()
            guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
                throw CoreAudioError("Unbekanntes Tap-Format", -1)
            }
            self.format = format

            try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "Aggregate-Device anlegen")

            // 3) IOProc: Buffer kopieren (die Originaldaten sind nur im Callback gültig)
            lastBuffer.withLock { $0 = Date() }
            lastSound.withLock { $0 = Date() }
            let lastBuffer = self.lastBuffer
            let lastSound = self.lastSound
            try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { _, inInputData, _, _, _ in
                let now = Date()
                lastBuffer.withLock { $0 = now }
                guard let copy = Self.tapBuffer(from: inInputData, format: format) else { return }
                if copy.containsSound { lastSound.withLock { $0 = now } }
                handler(copy)
            }, "IOProc anlegen")

            try check(AudioDeviceStart(aggregateID, procID), "Systemaudio starten")
            isRunning = true
        } catch {
            stop()
            throw error
        }
    }

    /// Kopiert die Samples des Taps aus dem Callback. Das Aggregate kann neben dem Tap weitere Streams
    /// liefern (z. B. den Eingang des Taktgebers); dann passt die Zahl der Puffer nicht zum Tap-Format,
    /// und AVAudioPCMBuffer verwirft alles – der Systemton bliebe leer. Die Tap-Streams stehen am Ende.
    static func tapBuffer(from input: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let expected = format.isInterleaved ? 1 : Int(format.channelCount)
        if list.count == expected {
            return AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil)?.deepCopy()
        }
        // Tap meldet „interleaved“, liefert aber je Kanal einen eigenen Puffer.
        if format.isInterleaved, list.count == Int(format.channelCount), list.allSatisfy({ $0.mNumberChannels == 1 }),
           let planar = AVAudioFormat(commonFormat: format.commonFormat, sampleRate: format.sampleRate,
                                      channels: format.channelCount, interleaved: false) {
            return AVAudioPCMBuffer(pcmFormat: planar, bufferListNoCopy: input, deallocator: nil)?.deepCopy()
        }
        guard expected > 0, list.count > expected else { return nil }
        let picked = Array(list.suffix(expected))
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return nil }
        let frames = AVAudioFrameCount(Int(picked[0].mDataByteSize) / bytesPerFrame)
        guard frames > 0, let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        copy.frameLength = frames
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (source, target) in zip(picked, destination) {
            guard let sData = source.mData, let dData = target.mData else { continue }
            memcpy(dData, sData, Int(min(source.mDataByteSize, target.mDataByteSize)))
        }
        return copy
    }

    private static func globalTap() -> CATapDescription {
        let exclude = AudioSourceCatalog.ownProcessObject().map { [$0] } ?? []
        return CATapDescription(stereoGlobalTapButExcludeProcesses: exclude)
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        isRunning = false
    }

    deinit { stop() }
}

extension AVAudioPCMBuffer {
    /// Inhalt durch Stille ersetzen (für ein stummgeschaltetes Mikrofon).
    func silence() {
        let list = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        for buffer in list {
            guard let data = buffer.mData else { continue }
            memset(data, 0, Int(buffer.mDataByteSize))
        }
    }

    /// Enthält der Puffer irgendetwas außer exakten Nullen? (Auch leisestes Rauschen zählt.)
    var containsSound: Bool {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        for buffer in list {
            guard let data = buffer.mData else { continue }
            let bytes = UnsafeRawBufferPointer(start: data, count: Int(buffer.mDataByteSize))
            if bytes.contains(where: { $0 != 0 }) { return true }
        }
        return false
    }

    /// Unabhängige Kopie, die den Callback überlebt.
    func deepCopy() -> AVAudioPCMBuffer? {
        guard frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        copy.frameLength = frameLength
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        let dst = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (s, d) in zip(src, dst) {
            guard let sData = s.mData, let dData = d.mData else { continue }
            memcpy(dData, sData, Int(min(s.mDataByteSize, d.mDataByteSize)))
        }
        return copy
    }
}

/// Kleiner Thread-sicherer Wert für Audio-Callbacks.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}
