import AppKit
import SequenceCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Entrada de micrófono (compartida por «Indicación» y «Voces»)

/// Interfaz y entrada elegidas; se recuerdan entre sesiones.
struct CueInputSelection: DynamicProperty {
    @AppStorage("cueInputDeviceUID") var deviceUID = ""
    /// 0 = automática; 1, 2, 3… = entrada fija.
    @AppStorage("cueInputNumber") var inputNumber = 0

    /// Dispositivo que se usará de verdad: si el guardado ya no está conectado, el predeterminado de la Mac.
    static func resolve(uid: String, defaultUID: String?, in devices: [AudioInputDeviceInfo]) -> AudioInputDeviceInfo? {
        devices.first { $0.uid == uid } ?? devices.first { $0.uid == defaultUID }
    }

    static func channelIndex(inputNumber: Int, device: AudioInputDeviceInfo?) -> Int? {
        guard let device, inputNumber >= 1, inputNumber <= device.channelCount else { return nil }
        return inputNumber - 1
    }

    @MainActor
    func start(_ recorder: CueVoiceRecorder) throws {
        let devices = CueVoiceRecorder.availableInputDevices()
        let device = Self.resolve(uid: deviceUID, defaultUID: CueVoiceRecorder.defaultInputDeviceUID(), in: devices)
        try recorder.startRecording(
            inputDeviceUID: device?.uid,
            inputChannel: Self.channelIndex(inputNumber: inputNumber, device: device)
        )
    }
}

struct CueInputPicker: View {
    let isDisabled: Bool
    private let selection = CueInputSelection()
    @State private var devices: [AudioInputDeviceInfo] = []
    @State private var defaultUID: String?

    var body: some View {
        let current = CueInputSelection.resolve(uid: selection.deviceUID, defaultUID: defaultUID, in: devices)
        HStack(spacing: 8) {
            Image(systemName: "mic")
                .foregroundStyle(LiveTheme.textSecondary)
            if devices.isEmpty {
                Text("No hay ningún micrófono conectado")
                    .font(.system(size: 11.5))
                    .foregroundStyle(LiveTheme.accentWarning)
            } else {
                Picker("Micrófono", selection: Binding(
                    get: { devices.contains { $0.uid == selection.deviceUID } ? selection.deviceUID : "" },
                    set: { selection.deviceUID = $0; selection.inputNumber = 0 }
                )) {
                    Text("Predeterminado (\(devices.first { $0.uid == defaultUID }?.name ?? "ninguno"))").tag("")
                    ForEach(devices) { Text($0.name).tag($0.uid) }
                }
                .labelsHidden()
                .frame(maxWidth: 240)

                if let current, current.channelCount > 1 {
                    Picker("Entrada", selection: Binding(
                        get: { selection.inputNumber <= current.channelCount ? selection.inputNumber : 0 },
                        set: { selection.inputNumber = $0 }
                    )) {
                        Text("Entrada automática").tag(0)
                        ForEach(1...current.channelCount, id: \.self) { Text("Entrada \($0)").tag($0) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 170)
                    .help("Automática usa la entrada con más señal. Elige una fija si suena algo más en la interfaz.")
                }
            }
            Button {
                reload()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .help("Volver a buscar micrófonos")
            .accessibilityLabel("Volver a buscar micrófonos")
            Spacer(minLength: 0)
        }
        .controlSize(.small)
        .disabled(isDisabled)
        .onAppear { reload() }
    }

    private func reload() {
        devices = CueVoiceRecorder.availableInputDevices()
        defaultUID = CueVoiceRecorder.defaultInputDeviceUID()
    }
}

/// Medidor de la voz mientras se graba.
struct CueInputLevelMeter: View {
    let recorder: CueVoiceRecorder
    @State private var level: Float = 0

    /// Posición 0…1 en una escala de -60 a 0 dB.
    static func fraction(for level: Float) -> Double {
        guard level.isFinite, level > 0.001 else { return 0 }
        return min(1, max(0, (20 * log10(Double(level)) + 60) / 60))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.10))
                Capsule()
                    .fill(level >= 0.98 ? LiveTheme.accentDanger : (level > 0.05 ? LiveTheme.accentPlay : LiveTheme.accentWarning))
                    .frame(width: geo.size.width * Self.fraction(for: level))
            }
        }
        .frame(height: 8)
        .accessibilityLabel("Nivel del micrófono")
        .task {
            while !Task.isCancelled {
                level = max(recorder.consumeInputLevel(), level * 0.75)
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
    }
}

// MARK: - Menú de clic derecho de una indicación propia

enum CueAudioFilePicker {
    @MainActor
    static func choose() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.wav, .mp3, .aiff, .mpeg4Audio, .audio]
        panel.prompt = "Importar audio"
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Escuchar, grabar, cambiar nombre, importar, ubicar y borrar una indicación propia.
struct CustomPhraseMenu: ViewModifier {
    let store: AppSessionStore
    let phrase: CustomCuePhrase
    let isBusy: Bool
    let onRecord: () -> Void
    var onImported: () -> Void = {}

    @State private var isRenaming = false
    @State private var newName = ""
    @State private var isConfirmingDelete = false

    private var audioURL: URL? {
        guard phrase.isRecorded, let path = phrase.relativeAudioPath else { return nil }
        return store.workspace.cues.resolveRelativeURL(path)
    }

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button("Escuchar") {
                    if let audioURL, let samples = try? CueAudioIO.readMonoFloat48k(from: audioURL) {
                        store.previewCueAudio(samples48kMono: samples)
                    }
                }
                .disabled(audioURL == nil || isBusy || store.isPlaybackActiveOrStarting)

                Button(phrase.isRecorded ? "Volver a grabar" : "Grabar", action: onRecord)
                    .disabled(isBusy || store.isPlaybackActiveOrStarting)

                Button("Importar audio…") {
                    guard let url = CueAudioFilePicker.choose() else { return }
                    Task {
                        await store.importCustomPhraseAudio(phraseID: phrase.id, from: url)
                        onImported()
                    }
                }
                .disabled(isBusy)

                Divider()

                Button("Cambiar nombre…") {
                    newName = phrase.name
                    isRenaming = true
                }
                .disabled(isBusy)

                Button("Mostrar en Finder") {
                    if let audioURL { NSWorkspace.shared.activateFileViewerSelecting([audioURL]) }
                }
                .disabled(audioURL == nil)

                Divider()

                Button("Borrar…", role: .destructive) { isConfirmingDelete = true }
                    .disabled(isBusy)
            }
            .alert("Cambiar nombre", isPresented: $isRenaming) {
                TextField("Nombre", text: $newName)
                Button("Cancelar", role: .cancel) {}
                Button("Guardar") {
                    Task { await store.renameCustomPhrase(id: phrase.id, to: newName) }
                }
            } message: {
                Text("El nombre cambia en todas las canciones que usan esta indicación. La grabación se conserva.")
            }
            .alert("¿Borrar «\(phrase.name)»?", isPresented: $isConfirmingDelete) {
                Button("Cancelar", role: .cancel) {}
                Button("Borrar", role: .destructive) {
                    Task { await store.deleteCustomPhrase(id: phrase.id) }
                }
            } message: {
                Text(Self.deleteMessage(songTitles: store.songTitlesUsingCustomPhrase(phrase.id)))
            }
    }

    static func deleteMessage(songTitles: [String]) -> String {
        guard !songTitles.isEmpty else {
            return "Se borrará el nombre y su grabación. No se puede deshacer."
        }
        let shown = songTitles.prefix(4).map { "«\($0)»" }.joined(separator: ", ")
        let extra = songTitles.count > 4 ? " y \(songTitles.count - 4) más" : ""
        return "Se borrará el nombre y su grabación, y se quitará de: \(shown)\(extra). No se puede deshacer."
    }
}
