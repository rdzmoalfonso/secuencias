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

/// Las mismas opciones en un menú compacto junto al botón del micrófono.
struct CueInputMenu: View {
    private let selection = CueInputSelection()
    @State private var devices: [AudioInputDeviceInfo] = []
    @State private var defaultUID: String?

    var body: some View {
        let current = CueInputSelection.resolve(uid: selection.deviceUID, defaultUID: defaultUID, in: devices)
        Menu {
            if devices.isEmpty {
                Text("No hay ningún micrófono conectado")
            }
            Section("Micrófono") {
                ForEach(devices) { device in
                    Toggle(device.name, isOn: Binding(
                        get: { current?.uid == device.uid },
                        set: { _ in
                            selection.deviceUID = device.uid
                            selection.inputNumber = 0
                        }
                    ))
                }
            }
            if let current, current.channelCount > 1 {
                Section("Entrada de «\(current.name)»") {
                    ForEach(0...current.channelCount, id: \.self) { number in
                        Toggle(number == 0 ? "Automática (la que tenga más señal)" : "Entrada \(number)", isOn: Binding(
                            get: { (selection.inputNumber <= current.channelCount ? selection.inputNumber : 0) == number },
                            set: { _ in selection.inputNumber = number }
                        ))
                    }
                }
            }
            Divider()
            Button("Volver a buscar micrófonos") { reload() }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(LiveTheme.textSecondary)
                .frame(width: 24, height: 32)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Elegir micrófono y entrada")
        .accessibilityLabel("Elegir micrófono y entrada")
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

enum CustomPhraseDialog { case rename, delete }

/// Escuchar, grabar, cambiar nombre, importar, ubicar y borrar una indicación propia.
struct CustomPhraseMenuItems: View {
    let store: AppSessionStore
    let phrase: CustomCuePhrase
    let isBusy: Bool
    @Binding var dialog: CustomPhraseDialog?
    let onRecord: () -> Void
    var onImported: () -> Void = {}

    private var audioURL: URL? {
        guard phrase.isRecorded, let path = phrase.relativeAudioPath else { return nil }
        return store.workspace.cues.resolveRelativeURL(path)
    }

    var body: some View {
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

        Button("Cambiar nombre…") { dialog = .rename }
            .disabled(isBusy)

        Button("Mostrar en Finder") {
            if let audioURL { NSWorkspace.shared.activateFileViewerSelecting([audioURL]) }
        }
        .disabled(audioURL == nil)

        Divider()

        Button("Borrar grabación…", role: .destructive) { dialog = .delete }
            .disabled(isBusy)
    }
}

/// Ventanas de «Cambiar nombre» y «Borrar» de una indicación propia.
struct CustomPhraseDialogs: ViewModifier {
    let store: AppSessionStore
    let phrase: CustomCuePhrase?
    @Binding var dialog: CustomPhraseDialog?
    @State private var newName = ""

    private func isShowing(_ kind: CustomPhraseDialog) -> Binding<Bool> {
        Binding(get: { dialog == kind && phrase != nil }, set: { if !$0, dialog == kind { dialog = nil } })
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: dialog) { _, new in
                if new == .rename { newName = phrase?.name ?? "" }
            }
            .alert("Cambiar nombre", isPresented: isShowing(.rename), presenting: phrase) { phrase in
                TextField("Nombre", text: $newName)
                Button("Cancelar", role: .cancel) {}
                Button("Guardar") {
                    Task { await store.renameCustomPhrase(id: phrase.id, to: newName) }
                }
            } message: { _ in
                Text("El nombre cambia en todas las canciones que usan esta indicación. La grabación se conserva.")
            }
            .alert("¿Borrar «\(phrase?.name ?? "")»?", isPresented: isShowing(.delete), presenting: phrase) { phrase in
                Button("Cancelar", role: .cancel) {}
                Button("Borrar", role: .destructive) {
                    Task { await store.deleteCustomPhrase(id: phrase.id) }
                }
            } message: { phrase in
                Text(CustomPhraseMenu.deleteMessage(songTitles: store.songTitlesUsingCustomPhrase(phrase.id)))
            }
    }
}

/// Menú de clic derecho completo para una fila de la lista «Voces».
struct CustomPhraseMenu: ViewModifier {
    let store: AppSessionStore
    let phrase: CustomCuePhrase
    let isBusy: Bool
    let onRecord: () -> Void
    @State private var dialog: CustomPhraseDialog?

    func body(content: Content) -> some View {
        content
            .contextMenu {
                CustomPhraseMenuItems(store: store, phrase: phrase, isBusy: isBusy, dialog: $dialog, onRecord: onRecord)
            }
            .modifier(CustomPhraseDialogs(store: store, phrase: phrase, dialog: $dialog))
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
