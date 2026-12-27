import AppKit
import SequenceCore
import SwiftUI
import UniformTypeIdentifiers

/// Gestor de voces propias y reemplazo/restauración de voces universales (C3–C6).
/// - Pide permiso de micrófono solo al pulsar Grabar.
/// - Permite elegir entrada, grabar, escuchar por la salida de Indicaciones, repetir, recortar silencio y ajustar `golpe_ms`.
/// - Bloquea grabación y escucha mientras suena una canción.
public struct VoiceManagerSheet: View {
    @Bindable var store: AppSessionStore
    @Environment(\.dismiss) private var dismiss

    private enum Tab: String, CaseIterable {
        case custom = "Personalizadas"
        case universals = "Universales y números"
    }

    private enum RecordingTarget: Equatable {
        case custom(UUID, String)
        case universal(String, String)

        var title: String {
            switch self {
            case .custom(_, let name), .universal(_, let name): return name
            }
        }
    }

    @State private var selectedTab: Tab = .custom
    @State private var newPhraseText: String = ""
    @State private var inputDevices: [AudioInputDeviceInfo] = []
    @State private var selectedInputUID: String?

    // Estado de grabación en borrador antes de guardar (escuchar, repetir, recortar silencio, golpe_ms)
    @State private var activeTarget: RecordingTarget?
    @State private var isRecording = false
    @State private var isPlayingPreview = false
    @State private var draftSamples: [Float] = []
    @State private var draftGolpeMs: Double = 0
    @State private var statusMessage: String?

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Voces de indicaciones")
                        .font(.title3.bold())
                    Text("Graba o importa voces propias y reemplaza o restaura cualquiera de las universales (incluidos los números).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                Spacer()
            }

            // Selector de micrófono / entrada de audio (C6)
            HStack(spacing: 10) {
                Text("Entrada de micrófono:")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(LiveTheme.textSecondary)
                Picker("", selection: $selectedInputUID) {
                    Text("Predeterminada del sistema").tag(String?.none)
                    ForEach(inputDevices) { dev in
                        Text("\(dev.name) (\(Int(dev.sampleRate)) Hz)").tag(Optional(dev.uid))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 320)

                Button {
                    inputDevices = CueVoiceRecorder.availableInputDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Actualizar lista de entradas de micrófono")
                Spacer()
            }

            if store.isPlaybackActiveOrStarting {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(LiveTheme.accentWarning)
                    Text("Detén la canción para grabar o escuchar grabaciones de indicaciones.")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(LiveTheme.accentWarning)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 7).fill(LiveTheme.accentWarning.opacity(0.14)))
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(LiveTheme.accentCue)
            }

            // Panel activo de grabación / escucha / recorte / golpe_ms
            if let target = activeTarget {
                recorderDraftPanel(for: target)
            }

            Picker("", selection: $selectedTab) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if selectedTab == .custom {
                customPhrasesList
            } else {
                universalVoicesList
            }

            HStack {
                Spacer()
                Button("Cerrar") {
                    cleanupRecorder()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 680, height: 560)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
        .onAppear {
            inputDevices = CueVoiceRecorder.availableInputDevices()
        }
        .onDisappear {
            cleanupRecorder()
        }
    }

    // MARK: - Panel de grabación y revisión antes de guardar (C3, C5, C6)

    private func recorderDraftPanel(for target: RecordingTarget) -> some View {
        let durationMs = Double(draftSamples.count) / LibraryAudioFormat.sampleRate * 1000.0
        let playbackBlocked = store.isPlaybackActiveOrStarting

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Grabando / editando: «\(target.title)»")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(LiveTheme.accentCue)
                Spacer()
                Button("Cancelar") {
                    cleanupRecorder()
                    activeTarget = nil
                }
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Button {
                    if isRecording {
                        stopRecordingDraft()
                    } else {
                        Task { await startRecordingDraft() }
                    }
                } label: {
                    Label(isRecording ? "Detener grabación" : (draftSamples.isEmpty ? "Grabar" : "Repetir"), systemImage: isRecording ? "stop.circle.fill" : "mic.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(isRecording ? LiveTheme.accentDanger : LiveTheme.accentWarning)
                .disabled(playbackBlocked)

                Button {
                    previewDraft()
                } label: {
                    Label(isPlayingPreview ? "Detener escucha" : "Escuchar (salida Indicaciones)", systemImage: isPlayingPreview ? "stop.fill" : "play.fill")
                }
                .buttonStyle(.bordered)
                .disabled(draftSamples.isEmpty || isRecording || playbackBlocked)

                Button {
                    let trimmed = CueAudioIO.trimSilence(samples: draftSamples)
                    draftSamples = trimmed.samples
                    draftGolpeMs = CueAudioIO.detectGolpeMs(samples: draftSamples)
                    statusMessage = "Silencio recortado (\(Int(trimmed.trimmedLeadingMs.rounded())) ms al inicio). Nuevo golpe_ms: \(Int(draftGolpeMs.rounded())) ms."
                } label: {
                    Label("Recortar silencio", systemImage: "scissors")
                }
                .buttonStyle(.bordered)
                .disabled(draftSamples.isEmpty || isRecording)

                Spacer()

                Button("Guardar voz") {
                    Task { await saveDraft(for: target) }
                }
                .buttonStyle(.borderedProminent)
                .tint(LiveTheme.accentPlay)
                .disabled(draftSamples.isEmpty || isRecording)
            }

            if !draftSamples.isEmpty {
                HStack(spacing: 12) {
                    Text(String(format: "Duración: %.0f ms", durationMs))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(LiveTheme.textSecondary)
                    Text("golpe_ms:")
                        .font(.system(size: 11, weight: .semibold))
                    Slider(value: $draftGolpeMs, in: 0...max(10, durationMs), step: 1)
                    Text("\(Int(draftGolpeMs.rounded())) ms")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .frame(width: 52, alignment: .trailing)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 9).fill(LiveTheme.elevatedSurface))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(LiveTheme.accentCue.opacity(0.6), lineWidth: 1))
    }

    // MARK: - Lista de personalizadas

    private var customPhrasesList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("Agregar nueva indicación propia…", text: $newPhraseText)
                    .textFieldStyle(.roundedBorder)
                Button("Crear") {
                    let trimmed = newPhraseText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    _ = store.createCustomCuePhrase(name: trimmed)
                    newPhraseText = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(newPhraseText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            ScrollView {
                VStack(spacing: 6) {
                    if store.voiceLibrary.customPhrases.isEmpty {
                        Text("Todavía no has creado indicaciones personalizadas.")
                            .font(.system(size: 12))
                            .foregroundStyle(LiveTheme.textMuted)
                            .padding(.top, 20)
                    } else {
                        ForEach(store.voiceLibrary.customPhrases) { phrase in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(phrase.name)
                                        .font(.system(size: 12.5, weight: .bold))
                                    Text(
                                        phrase.isRecorded
                                            ? String(format: "Grabada • %.0f ms • golpe_ms: %.0f ms", Double(phrase.durationFrames) / 48.0, phrase.golpeMs)
                                            : "Falta grabar (se ve en pantalla, no suena)"
                                    )
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(phrase.isRecorded ? LiveTheme.accentPlay : LiveTheme.accentWarning)
                                }
                                Spacer()

                                if phrase.isRecorded {
                                    Button("Escuchar") {
                                        previewExisting(relativePath: phrase.relativeAudioPath)
                                    }
                                    .controlSize(.small)
                                    .disabled(store.isPlaybackActiveOrStarting)
                                }

                                Button("Grabar") {
                                    beginDraft(for: .custom(phrase.id, phrase.name))
                                }
                                .controlSize(.small)
                                .disabled(store.isPlaybackActiveOrStarting)

                                Button("Importar…") {
                                    importAudioFile { url in
                                        Task { await store.importCustomPhraseAudio(phraseID: phrase.id, from: url) }
                                    }
                                }
                                .controlSize(.small)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 7).fill(LiveTheme.elevatedSurface))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Lista de universales y números (C4)

    private var universalVoicesList: some View {
        ScrollView {
            VStack(spacing: 5) {
                ForEach(UniversalCuePreset.selectableCues + UniversalCuePreset.numbers) { preset in
                    let override = store.voiceLibrary.universalOverrides[preset.id]
                    let entry = store.universalCuePack?.catalog.entry(forID: preset.id)
                    let golpeMs = override?.golpeMs ?? entry?.golpeMs ?? 0

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(preset.displayName)
                                    .font(.system(size: 12, weight: .bold))
                                if preset.kind == .numero {
                                    Text("NÚMERO")
                                        .font(.system(size: 8.5, weight: .black))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(LiveTheme.accentCue.opacity(0.25)))
                                        .foregroundStyle(LiveTheme.accentCue)
                                }
                                if override != nil {
                                    Text("REEMPLAZADA")
                                        .font(.system(size: 8.5, weight: .black))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(LiveTheme.accentWarning.opacity(0.25)))
                                        .foregroundStyle(LiveTheme.accentWarning)
                                }
                            }
                            Text(String(format: "%@ • golpe_ms: %.0f ms", override != nil ? "Grabación propia" : "Voz universal", golpeMs))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(LiveTheme.textSecondary)
                        }

                        Spacer()

                        Button("Escuchar") {
                            if let rel = override?.relativeAudioPath {
                                previewExisting(relativePath: rel)
                            } else if let url = store.universalCuePack?.audioURL(forID: preset.id),
                                      let samples = try? CueAudioIO.readMonoFloat48k(from: url) {
                                store.previewCueAudio(samples48kMono: samples)
                            }
                        }
                        .controlSize(.small)
                        .disabled(store.isPlaybackActiveOrStarting)

                        Button("Grabar") {
                            beginDraft(for: .universal(preset.id, preset.displayName))
                        }
                        .controlSize(.small)
                        .disabled(store.isPlaybackActiveOrStarting)

                        Button("Importar…") {
                            importAudioFile { url in
                                Task { await store.importUniversalVoiceOverride(universalID: preset.id, from: url) }
                            }
                        }
                        .controlSize(.small)

                        if override != nil {
                            Button("Restaurar") {
                                Task { await store.restoreUniversalVoice(universalID: preset.id) }
                            }
                            .controlSize(.small)
                            .tint(LiveTheme.accentWarning)
                        }
                    }
                    .padding(7)
                    .background(RoundedRectangle(cornerRadius: 7).fill(LiveTheme.elevatedSurface))
                }
            }
        }
    }

    // MARK: - Acciones de grabación e importación

    private func beginDraft(for target: RecordingTarget) {
        cleanupRecorder()
        activeTarget = target
        draftSamples = []
        draftGolpeMs = 0
        statusMessage = "Pulsa «Grabar» para capturar tu voz."
    }

    private func startRecordingDraft() async {
        guard !store.isPlaybackActiveOrStarting else { return }
        // Pedir permiso de micrófono ÚNICAMENTE al pulsar Grabar (C6).
        let granted = await CueVoiceRecorder.requestMicrophonePermissionIfNeeded()
        guard granted else {
            statusMessage = "Permiso de micrófono denegado. Habilítalo en Ajustes del Sistema → Privacidad y seguridad → Micrófono."
            return
        }
        do {
            try store.cueVoiceRecorder.startRecording(inputDeviceUID: selectedInputUID)
            isRecording = true
            statusMessage = "Grabando… Pulsa «Detener grabación» al terminar."
        } catch {
            statusMessage = "Error al grabar: \(error.localizedDescription)"
        }
    }

    private func stopRecordingDraft() {
        let recorded = store.cueVoiceRecorder.stopRecording()
        isRecording = false
        draftSamples = recorded
        draftGolpeMs = CueAudioIO.detectGolpeMs(samples: recorded)
        statusMessage = String(
            format: "Grabados %.0f ms. golpe_ms calculado: %.0f ms. Puedes escuchar, recortar silencio o ajustar golpe_ms antes de guardar.",
            Double(recorded.count) / 48.0,
            draftGolpeMs
        )
    }

    private func previewDraft() {
        if isPlayingPreview {
            store.cueVoiceRecorder.stopPreview()
            isPlayingPreview = false
            return
        }
        isPlayingPreview = true
        store.previewCueAudio(samples48kMono: draftSamples) {
            isPlayingPreview = false
        }
    }

    private func previewExisting(relativePath: String?) {
        guard let rel = relativePath else { return }
        let url = store.workspace.cues.resolveRelativeURL(rel)
        guard let samples = try? CueAudioIO.readMonoFloat48k(from: url) else { return }
        store.previewCueAudio(samples48kMono: samples)
    }

    private func saveDraft(for target: RecordingTarget) async {
        switch target {
        case .custom(let id, _):
            await store.saveCustomPhraseRecording(phraseID: id, samples48kMono: draftSamples, golpeMs: draftGolpeMs)
        case .universal(let id, _):
            await store.saveUniversalVoiceOverride(universalID: id, samples48kMono: draftSamples, golpeMs: draftGolpeMs)
        }
        statusMessage = "Voz guardada para «\(target.title)»."
        activeTarget = nil
        draftSamples = []
    }

    private func importAudioFile(onSelect: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.wav, .mp3, .aiff, .mpeg4Audio, .audio]
        panel.prompt = "Importar audio"
        if panel.runModal() == .OK, let url = panel.url {
            onSelect(url)
        }
    }

    private func cleanupRecorder() {
        if isRecording {
            _ = store.cueVoiceRecorder.stopRecording()
            isRecording = false
        }
        store.cueVoiceRecorder.stopPreview()
        isPlayingPreview = false
    }
}
