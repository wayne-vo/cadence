import Foundation

public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case markdown
    case protocolMarkdown
    case json
    case srt
    case plainText

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .markdown: return String(localized: "Transkript (Markdown)")
        case .protocolMarkdown: return String(localized: "Gesprächsprotokoll (Markdown)")
        case .json: return String(localized: "Rohdaten (JSON)")
        case .srt: return String(localized: "Untertitel (SRT)")
        case .plainText: return String(localized: "Reiner Text")
        }
    }

    public var fileExtension: String {
        switch self {
        case .markdown, .protocolMarkdown: return "md"
        case .json: return "json"
        case .srt: return "srt"
        case .plainText: return "txt"
        }
    }

    public var defaultFileName: String {
        switch self {
        case .markdown: return "transkript.md"
        case .protocolMarkdown: return "protokoll.md"
        case .json: return "session.json"
        case .srt: return "untertitel.srt"
        case .plainText: return "transkript.txt"
        }
    }
}

public enum TimeFormat {
    /// 0:07, 12:34, 1:02:03
    public static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// 00:01:02,345 (SRT)
    public static func srt(_ seconds: Double) -> String {
        let ms = max(0, Int((seconds * 1000).rounded()))
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000)
    }

    public static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }
}

/// Erzeugt alle Exportformate aus einer Session.
public struct SessionExporter {
    public var session: Session
    public var locale: Locale
    public var timeZone: TimeZone

    public init(session: Session, locale: Locale = Locale(identifier: "de_DE"), timeZone: TimeZone = .current) {
        self.session = session
        self.locale = locale
        self.timeZone = timeZone
    }

    public func export(_ format: ExportFormat) throws -> Data {
        switch format {
        case .markdown: return Data(markdown().utf8)
        case .protocolMarkdown: return Data(protocolMarkdown().utf8)
        case .json: return try Self.encoder.encode(session)
        case .srt: return Data(srt().utf8)
        case .plainText: return Data(plainText().utf8)
        }
    }

    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Hilfen

    private var dateString: String {
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = timeZone
        f.dateStyle = .full
        f.timeStyle = .short
        return f.string(from: session.startedAt)
    }

    /// Aufeinanderfolgende Abschnitte derselben Person zu Absätzen zusammenfassen.
    public func turns() -> [(name: String, partyName: String?, start: Double, end: Double, text: String)] {
        var result: [(name: String, partyName: String?, start: Double, end: Double, text: String)] = []
        for segment in session.sortedSegments {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let name = session.displayName(for: segment)
            let partyName = session.party(of: session.person(segment.personID))?.name
            if var last = result.last, last.name == name, segment.start - last.end < 4 {
                last.text += " " + text
                last.end = segment.end
                result[result.count - 1] = last
            } else {
                result.append((name, partyName, segment.start, segment.end, text))
            }
        }
        return result
    }

    private func participantsSection() -> String {
        var lines: [String] = []
        for party in session.parties {
            let members = session.people(in: party).map(\.name)
            guard !members.isEmpty else { continue }
            lines.append("- **\(party.name):** \(members.joined(separator: ", "))")
        }
        let loose = session.peopleWithoutParty.map(\.name)
        if !loose.isEmpty { lines.append("- **\(String(localized: "Ohne Partei")):** \(loose.joined(separator: ", "))") }
        let unmappedClusters = session.clusterIDs.filter { session.clusterAssignments[$0] == nil }
        if !unmappedClusters.isEmpty {
            lines.append("- **\(String(localized: "Nicht zugeordnet")):** " + unmappedClusters.map { String(localized: "Sprecher \($0 + 1)") }.joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    /// Bild als Markdown, Pfad relativ zum Gesprächsordner (dort liegen transkript.md und protokoll.md).
    private func screenshotLine(_ shot: Screenshot, number: Int) -> String {
        let path = shot.fileName.replacingOccurrences(of: " ", with: "%20")
        return "![\(String(localized: "Folie \(number)")) · \(TimeFormat.clock(shot.time))](\(path))"
    }

    /// Wortbeiträge mit eingeschobenen Bildschirmfotos (nach Zeit).
    private func turnsWithScreenshots(_ line: (TurnInfo) -> String) -> String {
        var shots = Array(session.sortedScreenshots.enumerated())
        var out = ""
        for turn in turns() {
            while let first = shots.first, first.element.time <= turn.start {
                out += screenshotLine(first.element, number: first.offset + 1) + "\n\n"
                shots.removeFirst()
            }
            out += line(turn)
        }
        for shot in shots { out += screenshotLine(shot.element, number: shot.offset + 1) + "\n\n" }
        return out
    }

    private typealias TurnInfo = (name: String, partyName: String?, start: Double, end: Double, text: String)

    private func markerLine(_ marker: Marker) -> String {
        "- `\(TimeFormat.clock(marker.time))` \(marker.kind.emoji) \(marker.text)"
    }

    private func actionLine(_ item: ActionItem) -> String {
        "- [\(item.done ? "x" : " ")] \(item.text)" + (item.owner.map { " (\($0))" } ?? "")
    }

    /// Zusammenfassung als Text zum Kopieren.
    public func summaryText() -> String? {
        guard let summary = session.summary else { return nil }
        var out = "\(session.title)\n\n\(summary.overview)\n"
        if !summary.keyPoints.isEmpty { out += "\n" + summary.keyPoints.map { "• \($0)" }.joined(separator: "\n") + "\n" }
        if !summary.decisions.isEmpty { out += "\n\(String(localized: "Entscheidungen")):\n" + summary.decisions.map { "• \($0)" }.joined(separator: "\n") + "\n" }
        if !summary.actionItems.isEmpty { out += "\n\(String(localized: "Aufgaben")):\n" + summary.actionItems.map(actionLine).joined(separator: "\n") + "\n" }
        return out
    }

    /// Transkript in Stücke für ein Sprachmodell mit begrenztem Kontext – nie mitten im Wortbeitrag geteilt
    /// (außer ein einzelner Beitrag ist selbst zu lang).
    public func transcriptChunks(maxCharacters: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        for turn in turns() {
            var line = "[\(TimeFormat.clock(turn.start))] \(turn.name): \(turn.text)"
            while line.count > maxCharacters {
                if !current.isEmpty { chunks.append(current); current = "" }
                let cut = line.index(line.startIndex, offsetBy: maxCharacters)
                chunks.append(String(line[..<cut]))
                line = String(line[cut...])
            }
            if current.count + line.count + 1 > maxCharacters, !current.isEmpty {
                chunks.append(current)
                current = ""
            }
            current += (current.isEmpty ? "" : "\n") + line
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    // MARK: - Formate

    public func markdown() -> String {
        var out = "# \(session.title)\n\n"
        out += "_\(dateString) · \(String(localized: "Dauer")) \(TimeFormat.duration(session.duration))"
        if !session.sourceDescription.isEmpty { out += " · \(String(localized: "Quelle")): \(session.sourceDescription)" }
        out += "_\n\n"
        out += "## \(String(localized: "Teilnehmer"))\n\n\(participantsSection())\n\n"
        if !session.markers.isEmpty {
            out += "## \(String(localized: "Marker & Notizen"))\n\n"
            out += session.markers.sorted { $0.time < $1.time }.map(markerLine).joined(separator: "\n")
            out += "\n\n"
        }
        out += "## \(String(localized: "Transkript"))\n\n"
        out += turnsWithScreenshots { turn in
            let party = turn.partyName.map { " (\($0))" } ?? ""
            return "**\(turn.name)\(party)** `\(TimeFormat.clock(turn.start))`\n\(turn.text)\n\n"
        }
        return out
    }

    /// Protokoll-Vorlage: Kopf, Teilnehmer, Entscheidungen, Aufgaben, Notizen, Redeanteile, Verlauf.
    public func protocolMarkdown() -> String {
        let sortedMarkers = session.markers.sorted { $0.time < $1.time }
        func section(_ title: String, _ kinds: [MarkerKind], empty: String) -> String {
            let items = sortedMarkers.filter { kinds.contains($0.kind) }
            let body = items.isEmpty ? empty : items.map(markerLine).joined(separator: "\n")
            return "## \(title)\n\n\(body)\n\n"
        }

        var out = "# \(String(localized: "Gesprächsprotokoll")): \(session.title)\n\n"
        out += "| | |\n|---|---|\n"
        out += "| **\(String(localized: "Datum"))** | \(dateString) |\n"
        out += "| **\(String(localized: "Dauer"))** | \(TimeFormat.duration(session.duration)) |\n"
        if !session.sourceDescription.isEmpty { out += "| **\(String(localized: "Quelle"))** | \(session.sourceDescription) |\n" }
        out += "| **\(String(localized: "Einwilligung zur Aufzeichnung"))** | \(session.consentConfirmed ? String(localized: "bestätigt") : String(localized: "nicht dokumentiert")) |\n\n"
        out += "## \(String(localized: "Teilnehmer"))\n\n\(participantsSection())\n\n"
        if let summary = session.summary {
            out += "## \(String(localized: "Zusammenfassung"))\n\n\(summary.overview)\n\n"
            if !summary.keyPoints.isEmpty {
                out += summary.keyPoints.map { "- \($0)" }.joined(separator: "\n") + "\n\n"
            }
            if !summary.decisions.isEmpty {
                out += "### \(String(localized: "Entscheidungen (automatisch erkannt)"))\n\n" + summary.decisions.map { "- \($0)" }.joined(separator: "\n") + "\n\n"
            }
            if !summary.actionItems.isEmpty {
                out += "### \(String(localized: "Aufgaben (automatisch erkannt)"))\n\n" + summary.actionItems.map(actionLine).joined(separator: "\n") + "\n\n"
            }
        }
        out += section(String(localized: "Entscheidungen"), [.decision], empty: "_\(String(localized: "Keine markiert."))_")
        out += section(String(localized: "Aufgaben"), [.todo], empty: "_\(String(localized: "Keine markiert."))_")
        out += section(String(localized: "Wichtige Stellen & Notizen"), [.highlight, .note], empty: "_\(String(localized: "Keine."))_")

        let speaking = session.speakingTime()
        let total = speaking.reduce(0) { $0 + $1.seconds }
        if total > 0 {
            out += "## \(String(localized: "Redeanteile"))\n\n"
            for entry in speaking {
                let percent = Int((entry.seconds / total * 100).rounded())
                out += "- \(entry.name): \(percent) % (\(TimeFormat.clock(entry.seconds)))\n"
            }
            out += "\n"
        }

        out += "## \(String(localized: "Gesprächsverlauf"))\n\n"
        if session.sortedScreenshots.isEmpty {
            for turn in turns() {
                out += "- `\(TimeFormat.clock(turn.start))` **\(turn.name):** \(turn.text)\n"
            }
        } else {
            // Mit Folien als Absätze statt Liste, damit die Bilder sauber dazwischen stehen.
            out += turnsWithScreenshots { turn in
                "`\(TimeFormat.clock(turn.start))` **\(turn.name):** \(turn.text)\n\n"
            }
        }
        return out
    }

    public func srt() -> String {
        var out = ""
        for (index, segment) in session.sortedSegments.enumerated() {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            out += "\(index + 1)\n\(TimeFormat.srt(segment.start)) --> \(TimeFormat.srt(segment.end))\n"
            out += "\(session.displayName(for: segment)): \(text)\n\n"
        }
        return out
    }

    public func plainText() -> String {
        plainText(includeSpeakers: true, includeTimestamps: true)
    }

    /// Gesprächstext zum Kopieren – wahlweise mit Sprechern und/oder Zeitstempeln.
    /// Ein Absatz je Wortbeitrag, durch Leerzeilen getrennt.
    public func plainText(includeSpeakers: Bool, includeTimestamps: Bool) -> String {
        turns().map { turn in
            var prefix = ""
            if includeTimestamps { prefix += "[\(TimeFormat.clock(turn.start))] " }
            if includeSpeakers { prefix += "\(turn.name): " }
            return prefix + turn.text
        }
        .joined(separator: "\n\n")
    }
}
