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
    @State private var isNamingNew = false
    @State private var isAdjustingPoint = false
    @State private var phraseDialog: CustomPhraseDialog?
    @FocusState private var isNameFocused: Bool
    private let inputSelection = CueInputSelection()

    private enum PhraseTab: String, CaseIterable {
        case universal = "Universales"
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

        var menuLabel: String {
            switch self {
            case .none: return rawValue
            case .seconds: return "Otra, en segundos"
            default: return rawValue + " antes"
            }
        }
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
        leadInMode == .seconds ? .seconds(max(0, customLeadInSeconds)) : Self.leadIn(for: leadInMode)
    }

    private static func leadIn(for preset: LeadInPreset) -> CueLeadIn {
        switch preset {
        case .twoBars: return .bars(2.0)
        case .oneBar: return .bars(1.0)
        case .twoBeats: return .beats(2.0)
        case .oneBeat: return .beats(1.0)
        case .none, .seconds: return .bars(0.0)
        }
    }

    private var effectiveCountIn: CueCountIn {
        if phraseMode == .countOnly && countIn == .none {
            return .oneBar
        }
        return countIn
    }

    private func previewCue(leadIn: CueLeadIn, countIn: CueCountIn) -> CueEvent {
        CueEvent(
            id: existingCue?.id ?? UUID(),
            targetFrame: targetFrame,
            phrase: resolvedPhrase,
            leadIn: leadIn,
            countIn: countIn
        )
    }

    private var previewWarnings: [CueScheduleWarning] {
        warnings(leadIn: resolvedLeadIn, countIn: effectiveCountIn)
    }

    private func warnings(leadIn: CueLeadIn, countIn: CueCountIn) -> [CueScheduleWarning] {
        guard let song = store.currentSong else { return [] }
        var doc = store.activeCueDocument ?? SongCueDocument(songID: song.id)
        let candidate = previewCue(leadIn: leadIn, countIn: countIn)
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
            case .missingCustomRecording:
                return false // Ya lo explica la línea del micrófono.
            case .overlapsWithNext(let a, _, let b, _, _, _):
                return a == candidate.id || b == candidate.id
            default:
                return warning.primaryCueID == candidate.id
            }
        }
    }

    private var selectedPhrase: CustomCuePhrase? {
        selectedCustomID.flatMap { store.voiceLibrary.customPhrase(id: $0) }
    }

    private var isNamingPhrase: Bool {
        phraseMode == .custom && (isNamingNew || selectedPhrase == nil)
    }

    private var canAdjustVoiceTiming: Bool {
        guard phraseMode == .custom else { return true }
        return !isNamingPhrase && !isRecording && draftSamples.isEmpty && (selectedPhrase?.isRecorded ?? false)
    }

    private var canCommit: Bool {
        guard !isRecording, !isSaving else { return false }
        return !isNamingPhrase || !pendingPhraseName.isEmpty
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().padding(.vertical, 12)

            VStack(spacing: 2) {
                menuRow("Tipo", value: phraseMode.rawValue) {
                    ForEach(PhraseTab.allCases, id: \.self) { tab in
                        checkButton(tab.rawValue, isOn: phraseMode == tab) { phraseMode = tab }
                    }
                }
                .disabled(isRecording)

                if phraseMode != .countOnly {
                    phraseRow
                    if canAdjustVoiceTiming {
                        HStack {
                            rowTitle("Tiempo de la voz")
                            Spacer(minLength: 12)
                            VoiceTimingControl(store: store, phrase: resolvedPhrase)
                        }
                        .frame(height: 36)
                        .help("Se aplica a esta voz en todas las canciones")
                    }
                    menuRow("Anticipación", value: leadInLabel) {
                        ForEach(LeadInPreset.allCases) { preset in
                            checkButton(preset.menuLabel, isOn: leadInMode == preset) { leadInMode = preset }
                        }
                    }
                    if leadInMode == .seconds {
                        HStack(spacing: 10) {
                            Slider(value: $customLeadInSeconds, in: 0...8, step: 0.1)
                            Text(String(format: "%.1f s", customLeadInSeconds))
                                .font(.system(size: 13).monospacedDigit())
                                .frame(width: 44, alignment: .trailing)
                        }
                        .frame(height: 30)
                    }
                }

                menuRow("Conteo", value: effectiveCountIn.displayNameES) {
                    ForEach(CueCountIn.allCases.filter { phraseMode != .countOnly || $0 != .none }, id: \.self) { option in
                        checkButton(option.displayNameES, isOn: effectiveCountIn == option) { countIn = option }
                    }
                }
            }

            if phraseMode == .custom {
                recordingStatus.padding(.top, 8)
            }
            warningsList

            Divider().padding(.vertical, 12)
            footer
        }
        .padding(20)
        .frame(width: 460)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
        .modifier(CustomPhraseDialogs(store: store, phrase: selectedPhrase, dialog: $phraseDialog))
        .onAppear {
            // Una indicación nueva empieza con opciones que caben; los avisos quedan para lo que se elija después.
            if existingCue == nil { fitBeforeSongStart() }
        }
        .onDisappear { stopRecorder() }
        .onChange(of: phraseMode) { _, _ in
            discardDraft()
            cancelNaming()
        }
        .onChange(of: selectedUniversalID) { _, _ in stopRecorder() }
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

    // MARK: - Partes de la hoja

    private var header: some View {
        HStack {
            Text(existingCue == nil ? "Nueva indicación" : "Editar indicación")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(LiveTheme.textPrimary)
            Spacer()
            if let song = store.currentSong {
                Button {
                    isAdjustingPoint.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text(TimeFormatting.mmssTenths(Double(targetFrame) / song.sampleRate))
                            .font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .foregroundStyle(LiveTheme.accentCue)
                        chevron
                    }
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Mover el punto de la indicación")
                .accessibilityLabel("Punto de la indicación")
                .popover(isPresented: $isAdjustingPoint, arrowEdge: .bottom) {
                    HStack(spacing: 8) {
                        Button("−1 tiempo") { nudgeTarget(beats: -1, song: song) }
                        Button("−0.1 s") { targetFrame = max(0, targetFrame - 4_800) }
                        Button("+0.1 s") { targetFrame = min(song.durationFrames, targetFrame + 4_800) }
                        Button("+1 tiempo") { nudgeTarget(beats: 1, song: song) }
                    }
                    .padding(12)
                }
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.down")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(LiveTheme.textSecondary)
    }

    private func rowTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 14))
            .foregroundStyle(LiveTheme.textSecondary)
    }

    private func rowValue(_ value: String) -> some View {
        HStack(spacing: 8) {
            Text(value)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(LiveTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            chevron
        }
    }

    /// Fila completa que abre un menú: se puede pulsar en cualquier parte.
    private func menuRow<Items: View>(
        _ title: String,
        value: String,
        @ViewBuilder items: () -> Items
    ) -> some View {
        Menu {
            items()
        } label: {
            HStack {
                rowTitle(title)
                Spacer(minLength: 12)
                rowValue(value)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("\(title): \(value)")
    }

    private func checkButton(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: { _ in action() }))
    }

    private var leadInLabel: String {
        leadInMode == .seconds ? String(format: "%.1f s antes", customLeadInSeconds) : leadInMode.menuLabel
    }

    private var phraseLabel: String {
        if phraseMode == .custom { return selectedPhrase?.name ?? "Elegir" }
        return UniversalCuePreset.definition(forID: selectedUniversalID)?.displayName ?? "Elegir"
    }

    @ViewBuilder
    private var phraseRow: some View {
        if isNamingPhrase {
            HStack(spacing: 8) {
                rowTitle("Indicación")
                TextField("Nombre de la nueva indicación", text: $newCustomPhraseName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 14))
                    .focused($isNameFocused)
                    .onSubmit { createPendingPhrase() }
                    .onAppear { isNameFocused = true }
                    .disabled(isRecording)
                if selectedPhrase != nil {
                    Button {
                        cancelNaming()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(LiveTheme.textSecondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancelar nombre nuevo")
                }
            }
            .frame(height: 36)
        } else {
            HStack(spacing: 10) {
                rowTitle("Indicación")
                Spacer(minLength: 12)
                playButton
                Menu {
                    if phraseMode == .custom {
                        ForEach(store.voiceLibrary.customPhrases) { phrase in
                            checkButton(
                                phrase.isRecorded ? phrase.name : "\(phrase.name) (falta grabar)",
                                isOn: selectedCustomID == phrase.id
                            ) { selectCustomPhrase(phrase.id) }
                        }
                        Divider()
                        Button("Nueva indicación…") {
                            discardDraft()
                            isNamingNew = true
                        }
                    } else {
                        ForEach(universalGroups, id: \.title) { group in
                            Section(group.title) {
                                ForEach(group.items) { preset in
                                    checkButton(preset.displayName, isOn: selectedUniversalID == preset.id) {
                                        selectedUniversalID = preset.id
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    rowValue(phraseLabel)
                        .frame(height: 36)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: phraseLabel.count < 28, vertical: false)
                .disabled(isRecording)
                .accessibilityLabel("Indicación: \(phraseLabel)")
            }
            .contentShape(Rectangle())
            .contextMenu {
                if phraseMode == .custom, let phrase = selectedPhrase { phraseActions(phrase) }
            }
        }
    }

    /// Partes de la canción primero; después, las órdenes para la banda.
    private var universalGroups: [(title: String, items: [UniversalCuePreset.Definition])] {
        let orders: Set<String> = [
            "repetir", "ultima-vez", "otra-vez", "entra-bateria", "sale-bateria", "entra-banda",
            "solo-voces", "suave", "sube", "corte", "todos", "vamp"
        ]
        let cues = visibleUniversalCues
        return [
            ("Partes de la canción", cues.filter { !orders.contains($0.id) }),
            ("Para la banda", cues.filter { orders.contains($0.id) })
        ]
    }

    private var playButton: some View {
        let isUnavailable = store.isPlaybackActiveOrStarting || isRecording
            || (phraseMode == .custom && draftSamples.isEmpty && !(selectedPhrase?.isRecorded ?? false))
        return Button {
            togglePreview()
        } label: {
            Image(systemName: isPlayingPreview ? "stop.fill" : "play.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(LiveTheme.textPrimary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.white.opacity(0.14)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isUnavailable)
        .opacity(isUnavailable ? 0.35 : 1)
        .help(store.isPlaybackActiveOrStarting ? "Detén la canción para escuchar" : "Escuchar por la salida de Indicaciones")
        .accessibilityLabel(isPlayingPreview ? "Detener" : "Escuchar")
    }

    @ViewBuilder
    private var recordingStatus: some View {
        if isRecording {
            CueInputLevelMeter(recorder: store.cueVoiceRecorder)
        }
        let isBlocked = store.isPlaybackActiveOrStarting
        let needsVoice = draftSamples.isEmpty && !(selectedPhrase?.isRecorded ?? false)
        let message: String? = isBlocked
            ? "Detén la canción para grabar o escuchar tu voz."
            : recordingMessage ?? (isNamingPhrase
                ? "Escribe el nombre y pulsa el micrófono para grabarla."
                : (needsVoice ? "Falta grabar. Pulsa el micrófono." : nil))
        if let message {
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(isBlocked || needsVoice ? LiveTheme.accentWarning : LiveTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, isRecording ? 6 : 0)
        }
    }

    @ViewBuilder
    private var warningsList: some View {
        let warnings = previewWarnings
        if !warnings.isEmpty {
            let others = warnings.filter { !Self.startsTooEarly($0) }
            VStack(alignment: .leading, spacing: 8) {
                if others.count < warnings.count {
                    warningRow("Está muy cerca del inicio de la canción: la voz o el conteo no caben antes de este punto.") {
                        if phraseMode != .countOnly {
                            Button("Ajustar para que quepa") { fitBeforeSongStart() }
                                .controlSize(.small)
                        }
                    }
                }
                ForEach(others) { warning in
                    warningRow(warning.messageES) { EmptyView() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
        }
    }

    private func warningRow<Action: View>(_ text: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(LiveTheme.accentWarning)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(LiveTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                action()
            }
        }
    }

    @ViewBuilder
    private func phraseActions(_ phrase: CustomCuePhrase) -> some View {
        CustomPhraseMenuItems(
            store: store,
            phrase: phrase,
            isBusy: isRecording || isSaving,
            dialog: $phraseDialog,
            onRecord: { Task { await beginRecording() } },
            onImported: { discardDraft() }
        )
    }

    private var footer: some View {
        let customPhrase = phraseMode == .custom && !isNamingPhrase ? selectedPhrase : nil
        let isMicDisabled = store.isPlaybackActiveOrStarting || isSaving || (isNamingPhrase && pendingPhraseName.isEmpty)
        return HStack(spacing: 14) {
            if existingCue != nil || customPhrase != nil {
                Menu {
                    if let existingCue {
                        Section("En esta canción") {
                            Button("Copiar indicación") { store.copyCue(id: existingCue.id) }
                            Button("Duplicar indicación") {
                                Task {
                                    _ = await store.duplicateCue(id: existingCue.id)
                                    dismiss()
                                }
                            }
                            Button("Quitar de la canción", role: .destructive) {
                                Task {
                                    await store.deleteCue(id: existingCue.id)
                                    dismiss()
                                }
                            }
                        }
                    }
                    if let customPhrase {
                        Section("Grabación «\(customPhrase.name)»") { phraseActions(customPhrase) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(LiveTheme.textPrimary)
                        .frame(width: 32, height: 32)
                        .overlay(Circle().strokeBorder(LiveTheme.borderStrong, lineWidth: 1))
                        .contentShape(Circle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(isRecording)
                .help("Más opciones")
                .accessibilityLabel("Más opciones")
            }

            if phraseMode == .custom {
                HStack(spacing: 2) {
                    Button {
                        if isRecording {
                            finishRecording()
                        } else {
                            Task { await beginRecording() }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isRecording ? "stop.fill" : "mic.fill")
                                .font(.system(size: 16, weight: .semibold))
                            if isRecording {
                                Text("Detener").font(.system(size: 13, weight: .semibold))
                            }
                        }
                        .foregroundStyle(isRecording ? LiveTheme.accentDanger : LiveTheme.textPrimary)
                        .frame(minWidth: 30, minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isMicDisabled)
                    .opacity(isMicDisabled ? 0.35 : 1)
                    .help("Grabar con el micrófono")
                    .accessibilityLabel(isRecording ? "Detener grabación" : "Grabar")

                    if !isRecording {
                        CueInputMenu()
                    }
                }
            }

            Spacer()

            Button {
                dismiss()
            } label: {
                Text("Cancelar")
                    .font(.system(size: 14))
                    .foregroundStyle(LiveTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            Button {
                Task { await commit() }
            } label: {
                Text(existingCue == nil ? "Agregar" : "Guardar")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 18)
                    .frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LiveTheme.accentPlay))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(isNamingPhrase ? nil : .defaultAction)
            .disabled(!canCommit)
            .opacity(canCommit ? 1 : 0.4)
        }
    }

    // MARK: - Grabar la voz propia sin salir de esta hoja

    private func cancelNaming() {
        isNamingNew = false
        newCustomPhraseName = ""
    }

    private func createPendingPhrase() {
        guard !pendingPhraseName.isEmpty, !isRecording,
              let created = store.createCustomCuePhrase(name: pendingPhraseName) else { return }
        cancelNaming()
        selectCustomPhrase(created.id)
    }

    private func selectCustomPhrase(_ id: UUID) {
        guard id != selectedCustomID else { return }
        discardDraft()
        selectedCustomID = id
    }

    private func beginRecording() async {
        createPendingPhrase()
        guard !isNamingPhrase, !store.isPlaybackActiveOrStarting else { return }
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
            format: "Voz lista (%.1f s) desde %@. Pulsa «%@» para conservarla.",
            Double(usable.count) / LibraryAudioFormat.sampleRate,
            take.sourceLabelES,
            existingCue == nil ? "Agregar" : "Guardar"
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
        var samples = phraseMode == .custom ? draftSamples : []
        if samples.isEmpty {
            let url: URL? = phraseMode == .custom
                ? selectedPhrase?.relativeAudioPath.map { store.workspace.cues.resolveRelativeURL($0) }
                : store.workspace.cues.resolveUniversalAsset(id: selectedUniversalID, universalPack: store.universalCuePack).audioURL
            samples = url.flatMap { try? CueAudioIO.readMonoFloat48k(from: $0) } ?? []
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
        guard canCommit else { return }
        if isNamingPhrase {
            createPendingPhrase()
            guard !isNamingPhrase else { return }
        }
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

    private static func startsTooEarly(_ warning: CueScheduleWarning) -> Bool {
        if case .startsBeforeSongBeginning = warning { return true }
        return false
    }

    /// Elige la mayor anticipación que cabe antes del punto; quita el conteo solo si tampoco cabe.
    private func fitBeforeSongStart() {
        guard previewWarnings.contains(where: Self.startsTooEarly) else { return }
        let options: [(LeadInPreset, CueCountIn)] = [
            (.oneBar, .oneBar), (.oneBar, .none), (.twoBeats, .none), (.oneBeat, .none), (.none, .none)
        ]
        for (lead, count) in options {
            let fits = !warnings(leadIn: Self.leadIn(for: lead), countIn: count).contains(where: Self.startsTooEarly)
            if fits || lead == .none {
                leadInMode = lead
                countIn = count
                return
            }
        }
    }
}
