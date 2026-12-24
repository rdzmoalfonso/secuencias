import SequenceCore
import SwiftUI

/// Editor de metadatos e inicio/final de una canción (R1).
public struct SongMetadataEditorSheet: View {
    @Bindable var store: AppSessionStore
    let song: Song
    @Environment(\.dismiss) private var dismiss

    @State private var titleText: String
    @State private var tempoText: String
    @State private var numerator: Int
    @State private var denominator: Int
    @State private var musicalKeyText: String
    @State private var trimStartSecondsText: String
    @State private var trimEndSecondsText: String
    @State private var validationError: String?

    private let validDenominators = [1, 2, 4, 8, 16, 32]

    public init(store: AppSessionStore, song: Song) {
        self.store = store
        self.song = song
        _titleText = State(initialValue: song.title)
        _tempoText = State(initialValue: song.tempoBPM.map { String(format: "%.1f", $0) } ?? "")
        _numerator = State(initialValue: song.timeSignature.numerator)
        _denominator = State(initialValue: song.timeSignature.denominator)
        _musicalKeyText = State(initialValue: song.musicalKey?.rawValue ?? "")
        _trimStartSecondsText = State(initialValue: String(format: "%.2f", song.trimStartSeconds))
        _trimEndSecondsText = State(initialValue: String(format: "%.2f", song.trimEndSeconds))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Editar canción")
                .font(.title2.bold())

            Text("Duración total en biblioteca: \(TimeFormatting.mmssTenths(song.totalDurationSeconds)) (\(song.tracks.count) pistas a 48 kHz)")
                .font(.system(size: 12))
                .foregroundStyle(LiveTheme.textSecondary)

            Form {
                TextField("Título:", text: $titleText)

                TextField("Tempo (BPM, opcional):", text: $tempoText)

                HStack {
                    Text("Compás:")
                    Stepper("\(numerator)", value: $numerator, in: 1...32)
                        .frame(width: 110)
                    Text("/")
                    Picker("", selection: $denominator) {
                        ForEach(validDenominators, id: \.self) { value in
                            Text("\(value)").tag(value)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 72)
                }

                TextField("Tono (p. ej. G, Em, Bb):", text: $musicalKeyText)

                Divider()

                TextField("Inicio en segundos (0.00):", text: $trimStartSecondsText)
                TextField("Final en segundos (máx. \(String(format: "%.2f", song.totalDurationSeconds))):", text: $trimEndSecondsText)
            }
            .formStyle(.grouped)

            if let validationError {
                Text(validationError)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LiveTheme.accentDanger)
            }

            HStack {
                Button("Restablecer inicio/final") {
                    trimStartSecondsText = "0.00"
                    trimEndSecondsText = String(format: "%.2f", song.totalDurationSeconds)
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Cancelar") {
                    dismiss()
                }

                Button("Guardar cambios") {
                    saveChanges()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 480)
        .preferredColorScheme(.dark)
    }

    private func saveChanges() {
        validationError = nil
        let trimmedTitle = titleText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            validationError = "El título de la canción no puede estar vacío."
            return
        }

        let parsedTempo: Double?
        let rawTempo = tempoText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        if rawTempo.isEmpty {
            parsedTempo = nil
        } else if let value = Double(rawTempo), value > 0, value <= 400 {
            parsedTempo = value
        } else {
            validationError = "Introduce un tempo válido entre 1 y 400 BPM, o déjalo vacío."
            return
        }

        let rawStart = trimStartSecondsText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let rawEnd = trimEndSecondsText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let startSec = Double(rawStart), let endSec = Double(rawEnd),
              startSec.isFinite, endSec.isFinite else {
            validationError = "Introduce valores numéricos válidos en segundos para inicio y final."
            return
        }

        let startFrame = max(0, Int64((startSec * song.sampleRate).rounded()))
        let endFrame = min(song.durationFrames, Int64((endSec * song.sampleRate).rounded()))
        guard startFrame < endFrame else {
            validationError = "El punto de inicio debe ser menor que el punto final."
            return
        }

        let trimmedKey = musicalKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyValue: MusicalKey? = trimmedKey.isEmpty ? nil : MusicalKey(trimmedKey)

        let update = SongMetadataUpdate(
            title: trimmedTitle,
            tempoBPM: .some(parsedTempo),
            timeSignature: TimeSignature(numerator: numerator, denominator: denominator),
            musicalKey: .some(keyValue),
            trimStartFrame: startFrame,
            trimEndFrame: endFrame
        )

        Task {
            if await store.updateSongMetadata(songID: song.id, update: update) {
                dismiss()
            } else if let alert = store.alerts.last(where: { $0.kind == .loadSongError || $0.kind == .generalError }) {
                validationError = "\(alert.title): \(alert.message)"
            }
        }
    }
}
