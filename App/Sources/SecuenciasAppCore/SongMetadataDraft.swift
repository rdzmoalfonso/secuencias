import Foundation
import SequenceCore

/// Borrador de «Editar canción»: convierte los textos de la ventana en cambios y solo envía lo que el usuario modificó.
struct SongMetadataDraft: Equatable {
    struct ValidationError: Error, Equatable {
        let message: String
    }

    var title: String
    var author: String
    var tempo: String
    var timeSignature: TimeSignature
    var musicalKey: String
    var trimStart: String
    var trimEnd: String

    init(song: Song) {
        title = song.title
        author = song.author ?? ""
        tempo = song.tempoBPM.map(Self.tempoText) ?? ""
        timeSignature = song.timeSignature
        musicalKey = song.musicalKey?.rawValue ?? ""
        trimStart = Self.timeText(song.trimStartSeconds)
        trimEnd = Self.timeText(song.trimEndSeconds)
    }

    static let commonTimeSignatures: [TimeSignature] = [
        (4, 4), (3, 4), (2, 4), (6, 8), (9, 8), (12, 8), (5, 4), (7, 8), (2, 2)
    ].map { TimeSignature(numerator: $0.0, denominator: $0.1) }
    static let denominators = [1, 2, 4, 8, 16, 32]
    static let majorKeys = [
        "C", "C#", "Db", "D", "D#", "Eb", "E", "F", "F#", "Gb", "G", "G#", "Ab", "A", "A#", "Bb", "B"
    ]
    static let minorKeys = majorKeys.map { $0 + "m" }

    static func tempoText(_ bpm: Double) -> String {
        bpm == bpm.rounded() ? String(format: "%.0f", bpm) : String(format: "%.1f", bpm)
    }

    /// `MM:SS.cc`. Los minutos pueden pasar de 59.
    static func timeText(_ seconds: Double) -> String {
        let hundredths = Int((max(0, seconds.isFinite ? seconds : 0) * 100).rounded())
        return String(format: "%02d:%02d.%02d", hundredths / 6_000, hundredths / 100 % 60, hundredths % 100)
    }

    /// Acepta `MM:SS.cc`, `H:MM:SS` y segundos sueltos («75.5»), con punto o coma.
    static func seconds(from text: String) -> Double? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
                  let value = Double(part), value.isFinite else { return nil }
            let isLast = index == parts.count - 1
            if !isLast, part.contains(".") { return nil }
            if index > 0, value >= 60 { return nil }
            total = total * 60 + value
        }
        return total <= 360_000 ? total : nil
    }

    mutating func resetTrim(of song: Song) {
        trimStart = Self.timeText(0)
        trimEnd = Self.timeText(song.totalDurationSeconds)
    }

    func usesFullLength(of song: Song) -> Bool {
        trimStart == Self.timeText(0) && trimEnd == Self.timeText(song.totalDurationSeconds)
    }

    func makeUpdate(for song: Song) -> Result<SongMetadataUpdate, ValidationError> {
        func fail(_ message: String) -> Result<SongMetadataUpdate, ValidationError> {
            .failure(ValidationError(message: message))
        }
        let original = SongMetadataDraft(song: song)
        var update = SongMetadataUpdate()

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return fail("Escribe el título de la canción.") }
        update.title = cleanTitle

        if author != original.author {
            let clean = author.trimmingCharacters(in: .whitespacesAndNewlines)
            update.author = .some(clean.isEmpty ? nil : clean)
        }

        if tempo != original.tempo {
            let clean = tempo.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
            if clean.isEmpty {
                update.tempoBPM = .some(nil)
            } else if let value = Double(clean), value >= 1, value <= 400 {
                update.tempoBPM = .some(value)
            } else {
                return fail("Escribe un tempo entre 1 y 400 BPM, o déjalo vacío.")
            }
        }

        guard timeSignature.isValid else { return fail("El compás \(timeSignature.description) no es válido.") }
        update.timeSignature = timeSignature

        if musicalKey != original.musicalKey {
            let clean = musicalKey.trimmingCharacters(in: .whitespacesAndNewlines)
            update.musicalKey = .some(clean.isEmpty ? nil : MusicalKey(clean))
        }

        // Un tiempo sin tocar conserva su muestra exacta: el texto está redondeado a centésimas.
        var startFrame = song.trimStartFrame
        if trimStart != original.trimStart {
            guard let value = Self.seconds(from: trimStart) else {
                return fail("Escribe el inicio como minutos:segundos, por ejemplo 00:04.50.")
            }
            startFrame = Int64((value * song.sampleRate).rounded())
        }
        var endFrame = song.trimEndFrame
        if trimEnd != original.trimEnd {
            guard let value = Self.seconds(from: trimEnd) else {
                return fail("Escribe el final como minutos:segundos, por ejemplo 08:16.74.")
            }
            let isFullLength = trimEnd == Self.timeText(song.totalDurationSeconds)
            endFrame = isFullLength
                ? song.durationFrames
                : min(song.durationFrames, Int64((value * song.sampleRate).rounded()))
        }
        guard startFrame < endFrame else { return fail("El inicio debe ir antes del final.") }
        update.trimStartFrame = startFrame
        update.trimEndFrame = endFrame
        return .success(update)
    }
}
