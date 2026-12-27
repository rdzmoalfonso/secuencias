import SequenceCore
import SwiftUI

/// Hoja para agregar una indicación en la posición actual o editar una existente (A1–A5).
public struct CueEditorSheet: View {
    @Bindable var store: AppSessionStore
    let existingCue: CueEvent?
    let initialFrame: Int64
    @Environment(\.dismiss) private var dismiss

    @State private var targetFrame: Int64
    @State private var phraseMode: PhraseTab
    @State private var selectedUniversalID: String
    @State private var selectedCustomID: UUID?
    @State private var newCustomPhraseName: String = ""
    @State private var leadInMode: LeadInPreset
    @State private var customLeadInSeconds: Double = 1.0
    @State private var countIn: CueCountIn

    // Grabación aquí mismo: queda en borrador y se guarda al agregar la indicación.
    @State private var isRecording = false
    @State private var isPlayingPreview = false
    @State private var isSaving = false
    @State private var draftSamples: [Float] = []
    @State private var recordingMessage: String?
    private let inputSelection = CueInputSelection()

    private enum PhraseTab: String, CaseIterable {
        case universal = "Lista base"
        case custom = "Propias"
        case countOnly = "Solo conteo"
    }

    private enum LeadInPreset: String, CaseIterable, Identifiable {
        case twoBars = "2 compases"
        case oneBar = "1 compás"
        case twoBeats = "2 tiempos"
        case oneBeat = "1 tiempo"
        case none = "En el punto"
        case seconds = "Segundos"

        var id: String { rawValue }
    }

    public init(store: AppSessionStore, existingCue: CueEvent?, initialFrame: Int64) {
        self.store = store
        self.existingCue = existingCue
        self.initialFrame = initialFrame

        // Se muestra desde el principio el punto real donde quedará; los ajustes finos ya no se vuelven a mover al guardar.
        let frame = existingCue?.targetFrame ?? store.snappedCueFrame(initialFrame)
        _targetFrame = State(initialValue: frame)

        if let cue = existingCue {
            switch cue.phrase {
            case .universal(let id):
                _phraseMode = State(initialValue: .universal)
                _selectedUniversalID = State(initialValue: id)
                _selectedCustomID = State(initialValue: store.voiceLibrary.customPhrases.first?.id)
            case .custom(let pid):
                _phraseMode = State(initialValue: .custom)
                _selectedUniversalID = State(initialValue: "coro")
                _selectedCustomID = State(initialValue: pid)
            case .countOnly:
                _phraseMode = State(initialValue: .countOnly)
                _selectedUniversalID = State(initialValue: "coro")
                _selectedCustomID = State(initialValue: store.voiceLibrary.customPhrases.first?.id)
            }

            switch cue.leadIn {
            case .bars(let b) where abs(b - 2.0) < 0.05:
                _leadInMode = State(initialValue: .twoBars)
            case .bars(let b) where abs(b - 1.0) < 0.05:
                _leadInMode = State(initialValue: .oneBar)
            case .bars(let b) where abs(b) < 0.05:
                _leadInMode = State(initialValue: .none)
            case .beats(let bt) where abs(bt - 2.0) < 0.05:
                _leadInMode = State(initialValue: .twoBeats)
            case .beats(let bt) where abs(bt - 1.0) < 0.05:
                _leadInMode = State(initialValue: .oneBeat)
            case .beats(let bt) where abs(bt) < 0.05:
                _leadInMode = State(initialValue: .none)
            case .seconds(let sec):
                _leadInMode = State(initialValue: .seconds)
                _customLeadInSeconds = State(initialValue: max(0, sec))
            default:
                _leadInMode = State(initialValue: .oneBar)
            }
            _countIn = State(initialValue: cue.countIn)
        } else {
            _phraseMode = State(initialValue: .universal)
            _selectedUniversalID = State(initialValue: "coro")
            _selectedCustomID = State(initialValue: store.voiceLibrary.customPhrases.first?.id)
            _leadInMode = State(initialValue: .oneBar)
            _countIn = State(initialValue: .oneBar)
        }
    }

    /// Lista base sin las retiradas, salvo que la indicación que se edita ya use una de ellas.
    private var visibleUniversalCues: [UniversalCuePreset.Definition] {
        guard case .universal(let id)? = existingCue?.phrase, UniversalCuePreset.retiredCueIDs.contains(id) else {
            return UniversalCuePreset.selectableCues
        }
        return UniversalCuePreset.baseCues.filter { !UniversalCuePreset.retiredCueIDs.contains($0.id) || $0.id == id }
    }

    private var pendingPhraseName: String {
        newCustomPhraseName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var resolvedPhrase: CuePhraseSource {
        switch phraseMode {
        case .universal:
            return .universal(id: selectedUniversalID)
        case .custom:
            if let id = selectedCustomID {
                return .custom(phraseID: id)
            }
            return .universal(id: "coro")
        case .countOnly:
            return .countOnly
        }
    }

    private var resolvedLeadIn: CueLeadIn {
        switch leadInMode {
        case .twoBars: return .bars(2.0)
        case .oneBar: return .bars(1.0)
        case .twoBeats: return .beats(2.0)
        case .oneBeat: return .beats(1.0)
        case .none: return .bars(0.0)
        case .seconds: return .seconds(max(0, customLeadInSeconds))
        }
    }

    private var effectiveCountIn: CueCountIn {
        if phraseMode == .countOnly && countIn == .none {
            return .oneBar
        }
        return countIn
    }

    private var previewCue: CueEvent {
        CueEvent(
            id: existingCue?.id ?? UUID(),
            targetFrame: targetFrame,
            phrase: resolvedPhrase,
            leadIn: resolvedLeadIn,
            countIn: effectiveCountIn
        )
    }

    private var previewWarnings: [CueScheduleWarning] {
        guard let song = store.currentSong else { return [] }
        var doc = store.activeCueDocument ?? SongCueDocument(songID: song.id)
        let candidate = previewCue
        if let idx = doc.cues.firstIndex(where: { $0.id == candidate.id }) {
            doc.cues[idx] = candidate
        } else {
            doc.cues.append(candidate)
        }
        let plan = CueSchedulePlanner.buildPlan(
            for: song,
            document: doc,
            cueStore: store.workspace.cues,
            universalPack: store.universalCuePack
        )
        return plan.warnings.filter { warning in
            switch warning {
            case .missingCustomRecording where !draftSamples.isEmpty:
                return false
            case .overlapsWithNext(let a, _, let b, _, _, _):
                return a == candidate.id || b == candidate.id
            default:
                return warning.primaryCueID == candidate.id
            }
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(existingCue == nil ? "Nueva indicación" : "Editar indicación")
                    .font(.title3.bold())
                    .foregroundStyle(LiveTheme.textPrimary)
                Spacer()
                if let song = store.currentSong {
                    Text("Punto musical: \(TimeFormatting.mmssTenths(Double(targetFrame) / song.sampleRate))")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(LiveTheme.accentCue)
                }
            }

            // Selección de frase (lista base, texto propio reutilizable o solo conteo)
            Picker("", selection: $phraseMode) {
                ForEach(PhraseTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if phraseMode == .universal {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(visibleUniversalCues) { preset in
                        let isSelected = (selectedUniversalID == preset.id)
                        Button {
                            selectedUniversalID = preset.id
                        } label: {
                            Text(preset.displayName)
                                .font(.system(size: 11.5, weight: isSelected ? .bold : .medium))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .padding(.horizontal, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? LiveTheme.accentCue : LiveTheme.elevatedSurface)
                                )
                                .foregroundStyle(isSelected ? .black : LiveTheme.textPrimary)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else if phraseMode == .custom {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("Nuevo texto propio (reutilizable en otras canciones)…", text: $newCustomPhraseName)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { createPendingPhrase() }
                        Button("Crear") { createPendingPhrase() }
                            .buttonStyle(.borderedProminent)
                            .disabled(pendingPhraseName.isEmpty || isRecording)
                    }

                    if store.voiceLibrary.customPhrases.isEmpty {
                        Text("Escribe un texto arriba y pulsa «Grabar»: tu voz se guardará y sonará en este punto de la canción.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(LiveTheme.textMuted)
                    } else {
                        ScrollView {
                            VStack(spacing: 4) {
                                ForEach(store.voiceLibrary.customPhrases) { phrase in
                                    let isSelected = (selectedCustomID == phrase.id)
                                    Button {
                                        selectCustomPhrase(phrase.id)
                                    } label: {
                                        HStack {
                                            Text(phrase.name)
                                                .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                                                .foregroundStyle(isSelected ? .black : LiveTheme.textPrimary)
                                            Spacer()
                                            Text(phrase.isRecorded ? "Grabada" : "Falta grabar")
                                                .font(.system(size: 10.5, weight: .bold))
                                                .foregroundStyle(
                                                    isSelected
                                                        ? .black.opacity(0.8)
                                                        : (phrase.isRecorded ? LiveTheme.accentPlay : LiveTheme.accentWarning)
                                                )
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(isSelected ? LiveTheme.accentCue : LiveTheme.elevatedSurface)
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isRecording)
                                    .modifier(CustomPhraseMenu(
                                        store: store,
                                        phrase: phrase,
                                        isBusy: isRecording || isSaving,
                                        onRecord: {
                                            newCustomPhraseName = ""
                                            selectCustomPhrase(phrase.id)
                                            Task { await beginRecording() }
                                        },
                                        onImported: { if selectedCustomID == phrase.id { discardDraft() } }
                                    ))
                                }
                            }
                        }
                        .frame(maxHeight: 130)
                    }

                    recordingRow
                }
            } else {
                Text("Se anunciará únicamente el conteo de tiempos antes del punto musical según el compás de la canción.")
                    .font(.system(size: 12))
                    .foregroundStyle(LiveTheme.textSecondary)
            }

            Divider()

            // Anticipación y Conteo (separados del punto musical, A3 & A4)
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Anticipación (cuándo se dice)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textSecondary)
                    Picker("", selection: $leadInMode) {
                        ForEach(LeadInPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .disabled(phraseMode == .countOnly)

                    if leadInMode == .seconds && phraseMode != .countOnly {
                        HStack {
                            Slider(value: $customLeadInSeconds, in: 0...8, step: 0.1)
                            Text(String(format: "%.1f s", customLeadInSeconds))
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 44, alignment: .trailing)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Conteo antes del punto")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textSecondary)
                    Picker("", selection: $countIn) {
                        ForEach(CueCountIn.allCases, id: \.self) { opt in
                            Text(opt.displayNameES).tag(opt)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            // Ajuste fino del punto musical
            if let song = store.currentSong {
                HStack(spacing: 8) {
                    Text("Ajuste del punto:")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(LiveTheme.textSecondary)
                    Button("-1 tiempo") {
                        nudgeTarget(beats: -1, song: song)
                    }
                    .controlSize(.small)
                    Button("-100 ms") {
                        targetFrame = max(0, targetFrame - 4_800)
                    }
                    .controlSize(.small)
                    Button("+100 ms") {
                        targetFrame = min(song.durationFrames, targetFrame + 4_800)
                    }
                    .controlSize(.small)
                    Button("+1 tiempo") {
                        nudgeTarget(beats: 1, song: song)
                    }
                    .controlSize(.small)
                    Spacer()
                }
            }

            // Avisos en tiempo real (A5: antes de muestra 0 con oferta de menos anticipación, encimes, falta grabar)
            let warnings = previewWarnings
            if !warnings.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(warnings) { warning in
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(LiveTheme.accentWarning)
                            Text(warning.messageES)
                                .font(.system(size: 11.5))
                                .foregroundStyle(LiveTheme.textPrimary)
                            Spacer()
                            if case .startsBeforeSongBeginning(_, _, _, let suggested?, _) = warning {
                                Button("Usar «\(suggested.displayNameES)»") {
                                    applySuggestedToState(suggested)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(LiveTheme.accentWarning)
                                .controlSize(.mini)
                            }
                        }
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(LiveTheme.accentWarning.opacity(0.16))
                        )
                    }
                }
            }

            // Acciones
            HStack {
                if let existingCue {
                    Button(role: .destructive) {
                        Task {
                            await store.deleteCue(id: existingCue.id)
                            dismiss()
                        }
                    } label: {
                        Label("Borrar", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)

                    Button("Copiar") {
                        store.copyCue(id: existingCue.id)
                    }
                    .buttonStyle(.bordered)

                    Button("Duplicar") {
                        Task {
                            _ = await store.duplicateCue(id: existingCue.id)
                            dismiss()
                        }
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                Button("Cancelar") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(existingCue == nil ? "Agregar indicación" : "Guardar cambios") {
                    Task { await commit() }
                }
                .buttonStyle(.borderedProminent)
                .tint(LiveTheme.accentPlay)
                .keyboardShortcut(.defaultAction)
                .disabled(isRecording || isSaving || (phraseMode == .custom && (selectedCustomID == nil || !pendingPhraseName.isEmpty)))
            }
        }
        .padding(20)
        .frame(width: 600)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
        .onDisappear { stopRecorder() }
        .onChange(of: phraseMode) { _, _ in discardDraft() }
        .onChange(of: store.voiceLibrary.customPhrases.map(\.id)) { _, ids in
            guard let selected = selectedCustomID, !ids.contains(selected) else { return }
            // Si se borró la frase de la indicación que se edita, esa indicación ya no existe.
            if case .custom(let original)? = existingCue?.phrase, original == selected {
                dismiss()
                return
            }
            discardDraft()
            selectedCustomID = ids.first
        }
    }

    // MARK: - Grabar la voz propia sin salir de esta hoja

    private var recordingRow: some View {
        let isBlocked = store.isPlaybackActiveOrStarting
        let selectedIsRecorded = selectedCustomID.flatMap { store.voiceLibrary.customPhrase(id: $0) }?.isRecorded ?? false
        return VStack(alignment: .leading, spacing: 6) {
            CueInputPicker(isDisabled: isRecording || isBlocked)
            HStack(spacing: 8) {
                Button {
                    if isRecording {
                        finishRecording()
                    } else {
                        Task { await beginRecording() }
                    }
                } label: {
                    Label(
                        isRecording ? "Detener" : (draftSamples.isEmpty && !selectedIsRecorded ? "Grabar" : "Volver a grabar"),
                        systemImage: isRecording ? "stop.circle.fill" : "mic.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(isRecording ? LiveTheme.accentDanger : LiveTheme.accentWarning)
                .disabled(isBlocked || isSaving || (selectedCustomID == nil && pendingPhraseName.isEmpty))

                Button {
                    togglePreview()
                } label: {
                    Label(isPlayingPreview ? "Detener" : "Escuchar", systemImage: isPlayingPreview ? "stop.fill" : "play.fill")
                }
                .buttonStyle(.bordered)
                .disabled(isBlocked || isRecording || (draftSamples.isEmpty && !selectedIsRecorded))
                if isRecording {
                    CueInputLevelMeter(recorder: store.cueVoiceRecorder)
                } else {
                    Spacer()
                }
            }
            if let message = isBlocked ? "Detén la canción para grabar o escuchar tu voz." : recordingMessage {
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(isBlocked ? LiveTheme.accentWarning : LiveTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func createPendingPhrase() {
        guard !pendingPhraseName.isEmpty, !isRecording,
              let created = store.createCustomCuePhrase(name: pendingPhraseName) else { return }
        newCustomPhraseName = ""
        selectCustomPhrase(created.id)
    }

    private func selectCustomPhrase(_ id: UUID) {
        guard id != selectedCustomID else { return }
        discardDraft()
        selectedCustomID = id
    }

    private func beginRecording() async {
        createPendingPhrase()
        guard selectedCustomID != nil, !store.isPlaybackActiveOrStarting else { return }
        stopRecorder()
        guard await CueVoiceRecorder.requestMicrophonePermissionIfNeeded() else {
            recordingMessage = "La Mac no permite usar el micrófono. Actívalo para Secuencias en Ajustes del Sistema → Privacidad y seguridad → Micrófono."
            return
        }
        do {
            try inputSelection.start(store.cueVoiceRecorder)
            draftSamples = []
            isRecording = true
            recordingMessage = "Grabando… la barra debe moverse al hablar. Pulsa «Detener» al terminar."
        } catch {
            recordingMessage = "No se pudo grabar: \(error.localizedDescription)"
        }
    }

    private func finishRecording() {
        let take = store.cueVoiceRecorder.stopRecording()
        isRecording = false
        guard let take, let usable = Self.usableRecording(from: take.samples) else {
            draftSamples = []
            recordingMessage = Self.silentTakeMessage(take, isAutomatic: inputSelection.inputNumber == 0)
            return
        }
        draftSamples = usable
        let ready = String(
            format: "Voz lista (%.1f s) desde %@. Se guardará al pulsar «%@».",
            Double(usable.count) / LibraryAudioFormat.sampleRate,
            take.sourceLabelES,
            existingCue == nil ? "Agregar indicación" : "Guardar cambios"
        )
        let isQuiet = (usable.lazy.map { abs($0) }.max() ?? 0) < 0.05
        recordingMessage = isQuiet ? ready + " Se oye muy baja: sube la ganancia del micrófono y repite." : ready
    }

    static func silentTakeMessage(_ take: CueVoiceTake?, isAutomatic: Bool) -> String {
        guard let take else { return "No llegó audio del micrófono. Revisa que esté conectado y vuelve a grabar." }
        let place = isAutomatic && take.inputCount > 1 ? "ninguna entrada de «\(take.deviceName)»" : take.sourceLabelES
        return "No se oyó tu voz en \(place). Revisa la conexión, la ganancia y, si es de condensador, los 48 V. Luego vuelve a grabar."
    }

    /// Recorta el silencio; `nil` si la toma está vacía o en silencio.
    static func usableRecording(from samples: [Float]) -> [Float]? {
        guard (samples.lazy.map { abs($0) }.max() ?? 0) > 0.002 else { return nil }
        let trimmed = CueAudioIO.trimSilence(samples: samples).samples
        return Double(trimmed.count) >= 0.05 * LibraryAudioFormat.sampleRate ? trimmed : nil
    }

    private func togglePreview() {
        if isPlayingPreview {
            store.cueVoiceRecorder.stopPreview()
            isPlayingPreview = false
            return
        }
        var samples = draftSamples
        if samples.isEmpty,
           let relative = selectedCustomID.flatMap({ store.voiceLibrary.customPhrase(id: $0) })?.relativeAudioPath {
            samples = (try? CueAudioIO.readMonoFloat48k(from: store.workspace.cues.resolveRelativeURL(relative))) ?? []
        }
        guard !samples.isEmpty else { return }
        isPlayingPreview = true
        store.previewCueAudio(samples48kMono: samples) { isPlayingPreview = false }
    }

    private func stopRecorder() {
        if isRecording {
            _ = store.cueVoiceRecorder.stopRecording()
            isRecording = false
        }
        store.cueVoiceRecorder.stopPreview()
        isPlayingPreview = false
    }

    private func discardDraft() {
        stopRecorder()
        draftSamples = []
        recordingMessage = nil
    }

    private func commit() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        stopRecorder()

        if phraseMode == .custom, let phraseID = selectedCustomID, !draftSamples.isEmpty {
            let saved = await store.saveCustomPhraseRecording(
                phraseID: phraseID,
                samples48kMono: draftSamples,
                golpeMs: CueAudioIO.detectGolpeMs(samples: draftSamples)
            )
            guard saved else {
                recordingMessage = "No se pudo guardar tu voz. La grabación sigue aquí; vuelve a intentarlo."
                return
            }
            draftSamples = []
        }

        if let existingCue {
            var updated = existingCue
            updated.targetFrame = targetFrame
            updated.phrase = resolvedPhrase
            updated.leadIn = resolvedLeadIn
            updated.countIn = effectiveCountIn
            await store.updateCue(updated)
        } else {
            _ = await store.addCue(
                atFrame: targetFrame,
                phrase: resolvedPhrase,
                leadIn: resolvedLeadIn,
                countIn: effectiveCountIn,
                snapToBeat: false
            )
        }
        dismiss()
    }

    private func nudgeTarget(beats: Double, song: Song) {
        let grid = store.activeCueDocument?.beatGrid ?? .empty
        let resolver = BeatTimelineResolver(song: song, beatGrid: grid)
        let moved = resolver.frameByOffsettingBeats(from: targetFrame, deltaBeats: beats)
        targetFrame = max(0, min(song.durationFrames, moved))
    }

    private func applySuggestedToState(_ suggested: CueLeadIn) {
        switch suggested {
        case .bars(let b) where abs(b - 1.0) < 0.05:
            leadInMode = .oneBar
        case .bars(let b) where abs(b) < 0.05:
            leadInMode = .none
            if countIn != .none { countIn = .none }
        case .beats(let bt) where abs(bt - 2.0) < 0.05:
            leadInMode = .twoBeats
            if countIn != .none { countIn = .none }
        case .beats(let bt) where abs(bt - 1.0) < 0.05:
            leadInMode = .oneBeat
            if countIn != .none { countIn = .none }
        case .beats:
            leadInMode = .none
            if countIn != .none { countIn = .none }
        case .seconds(let sec):
            leadInMode = .seconds
            customLeadInSeconds = max(0, sec)
            if countIn != .none { countIn = .none }
        default:
            leadInMode = .none
            if countIn != .none { countIn = .none }
        }
    }
}
