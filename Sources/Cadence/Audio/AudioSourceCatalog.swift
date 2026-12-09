import AppKit
import CoreAudio
import Foundation

/// Was als „Gegenseite“ aufgenommen wird.
enum SystemAudioTarget: Hashable, Codable {
    /// Gesamter Systemton (außer Cadence selbst). Funktioniert mit jeder App.
    case allSystemAudio
    /// Nur eine bestimmte App inkl. ihrer Hilfsprozesse (z. B. Teams-WebView, Chrome-Renderer, Browser-Web-Apps).
    case app(bundleID: String, name: String)

    var label: String {
        switch self {
        case .allSystemAudio: return String(localized: "Gesamter Systemton")
        case .app(_, let name): return name
        }
    }
}

struct MeetingApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    let icon: NSImage?
    let isKnownMeetingApp: Bool
    var id: String { bundleID }
}

enum AudioSourceCatalog {
    /// Bekannte Meeting-Apps werden oben einsortiert.
    static let knownMeetingBundlePrefixes: [String: String] = [
        "com.microsoft.teams": "Microsoft Teams",
        "com.microsoft.teams2": "Microsoft Teams",
        "us.zoom.xos": "Zoom",
        "com.cisco.webexmeetingsapp": "Webex",
        "Cisco-Systems.Spark": "Webex",
        "com.google.Chrome": "Google Chrome (Meet)",
        "com.apple.Safari": "Safari",
        "org.mozilla.firefox": "Firefox",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.apple.FaceTime": "FaceTime",
        "com.hnc.Discord": "Discord",
        "com.tinyspeck.slackmacgap": "Slack",
        "net.whatsapp.WhatsApp": "WhatsApp",
        "com.skype.skype": "Skype",
        "com.gotomeeting.GoToMeeting": "GoTo Meeting"
    ]

    /// Laufende Apps mit Fenster, Meeting-Apps zuerst.
    static func runningApps() -> [MeetingApp] {
        let ownBundle = Bundle.main.bundleIdentifier
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> MeetingApp? in
                guard let bundleID = app.bundleIdentifier, bundleID != ownBundle else { return nil }
                let known = knownMeetingBundlePrefixes.keys.contains { bundleID.hasPrefix($0) } || isBrowserWebApp(bundleID)
                return MeetingApp(
                    bundleID: bundleID,
                    name: app.localizedName ?? bundleID,
                    icon: app.icon,
                    isKnownMeetingApp: known
                )
            }
        let unique = Dictionary(apps.map { ($0.bundleID, $0) }, uniquingKeysWith: { a, _ in a }).values
        return unique.sorted {
            if $0.isKnownMeetingApp != $1.isKnownMeetingApp { return $0.isKnownMeetingApp }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Chromium-Browser, deren Web-Apps (PWAs) eigene Bundle-IDs wie „com.microsoft.edgemac.app.<id>“ haben.
    /// Den Ton einer solchen Web-App spielt nicht ihr eigener Prozess ab, sondern der Audio-Helfer des
    /// Browsers (z. B. „Microsoft Edge Helper“ mit der Bundle-ID „com.microsoft.edgemac.helper“).
    static let chromiumBrowserPrefixes = [
        "com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "company.thebrowser.Browser", "org.chromium.Chromium"
    ]

    /// Bundle-ID-Präfixe, deren Prozesse zum Ton einer App gehören: die App selbst und bei
    /// Browser-Web-Apps zusätzlich der Browser mit all seinen Hilfsprozessen.
    static func bundlePrefixes(for bundleID: String) -> [String] {
        var prefixes = [bundleID]
        if let range = bundleID.range(of: ".app.") {
            let browser = String(bundleID[..<range.lowerBound])
            if chromiumBrowserPrefixes.contains(where: { browser.hasPrefix($0) }) { prefixes.append(browser) }
        }
        return prefixes
    }

    /// Ist die App eine Web-App aus Chrome, Edge & Co.?
    static func isBrowserWebApp(_ bundleID: String) -> Bool {
        bundlePrefixes(for: bundleID).count > 1
    }

    /// Alle Core-Audio-Prozessobjekte, die zur App gehören: gleiche Bundle-ID-Familie (inkl. Helfer
    /// und – bei Web-Apps – Browser) oder Prozesse, für die die App verantwortlich ist (z. B. WebKit-GPU).
    static func audioProcessObjects(forBundlePrefix bundleID: String) -> [AudioObjectID] {
        guard let objects = try? AudioObjectID.system.readArray(kAudioHardwarePropertyProcessObjectList) else { return [] }
        let prefixes = bundlePrefixes(for: bundleID)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let appPIDs = Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
            guard let id = app.bundleIdentifier, prefixes.contains(where: { id.hasPrefix($0) }) else { return nil }
            return app.processIdentifier
        })
        var result: [AudioObjectID] = []
        for object in objects {
            let pid = object.processPID
            if pid == ownPID { continue }
            if let id = try? object.readString(kAudioProcessPropertyBundleID), prefixes.contains(where: { id.hasPrefix($0) }) {
                result.append(object)
            } else if let pid, appPIDs.contains(pid) || appPIDs.contains(responsiblePID(for: pid)) {
                result.append(object)
            }
        }
        // Rückfall: Haupt-PID übersetzen, falls die Bundle-ID-Abfrage nichts liefert.
        if result.isEmpty {
            for pid in appPIDs {
                if let object = AudioObjectID.processObject(for: pid) { result.append(object) }
            }
        }
        return result
    }

    /// Gibt gerade irgendein Prozess (außer Cadence) Ton aus – bzw. einer der App?
    static func isPlayingAudio(_ target: SystemAudioTarget) -> Bool {
        let objects: [AudioObjectID]
        switch target {
        case .allSystemAudio:
            let own = ownProcessObject()
            objects = ((try? AudioObjectID.system.readArray(kAudioHardwarePropertyProcessObjectList)) ?? []).filter { $0 != own }
        case .app(let bundleID, _):
            objects = audioProcessObjects(forBundlePrefix: bundleID)
        }
        return objects.contains { $0.isRunningOutput }
    }

    /// Der Prozess, der für `pid` verantwortlich ist (z. B. die App hinter einem XPC-Dienst).
    /// Nutzt die (nicht öffentliche, aber stabile) libSystem-Funktion; ohne sie gilt der Prozess selbst.
    static func responsiblePID(for pid: pid_t) -> pid_t {
        typealias Fn = @convention(c) (pid_t) -> pid_t
        guard let symbol = responsibilitySymbol else { return pid }
        return unsafeBitCast(symbol, to: Fn.self)(pid)
    }

    private static let responsibilitySymbol: UnsafeMutableRawPointer? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")

    /// Prozessobjekt von Cadence selbst, damit eigene Töne nie mitgeschnitten werden.
    static func ownProcessObject() -> AudioObjectID? {
        AudioObjectID.processObject(for: ProcessInfo.processInfo.processIdentifier)
    }
}
