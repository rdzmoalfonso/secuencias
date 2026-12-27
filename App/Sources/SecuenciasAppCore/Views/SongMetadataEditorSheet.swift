import SequenceCore
import SwiftUI

/// «Editar canción»: filas planas separadas por líneas finas (diseño del usuario, 27 de diciembre).
public struct SongMetadataEditorSheet: View {
    private enum Field: Hashable {
        case title, author, tempo, key, start, end
    }

    @Bindable var store: AppSessionStore
    let song: Song
    @Environment(\.dismiss) private var dismiss

    @State private var draft: SongMetadataDraft
    @State private var isCustomMeter: Bool
    @State private var isCustomKey: Bool
    @State private var isSaving = false
    @State private var validationError: String?
    @FocusState private var focusedField: Field?

    public init(store: AppSessionStore, song: Song) {
        self.store = store
        self.song = song
        let draft = SongMetadataDraft(song: song)
        _draft = State(initialValue: draft)
        _isCustomMeter = State(initialValue: !SongMetadataDraft.commonTimeSignatures.contains(draft.timeSignature))
        _isCustomKey = State(initialValue: false)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            divider
            VStack(spacing: 10) {
                fieldRow("Título", prompt: "Nombre de la canción", text: $draft.title, field: .title)
                fieldRow("Autor", prompt: "Nombre del autor", text: $draft.author, field: .author)
            }
            .padding(.vertical, 16)
            divider
            VStack(spacing: 2) {
                tempoRow
                meterRow
                keyRow
            }
            .padding(.vertical, 10)
            divider
            trimRow
                .padding(.vertical, 14)
            divider
            footer
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(width: 480)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
    }

    // MARK: - Encabezado

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Editar canción")
                .font(LiveTypography.dynamicTitle(size: 22))
                .foregroundStyle(LiveTheme.textPrimary)
            Text(summary)
                .font(LiveTypography.bodyRegular.monospacedDigit())
                .foregroundStyle(LiveTheme.textSecondary)
        }
        .padding(.bottom, 16)
    }

    private var summary: String {
        let tracks = song.tracks.count == 1 ? "1 pista" : "\(song.tracks.count) pistas"
        let rate = String(format: "%g kHz", song.sampleRate / 1_000)
        return [SongMetadataDraft.timeText(song.totalDurationSeconds), tracks, rate].joined(separator: "  •  ")
    }

    private var divider: some View {
        Rectangle()
            .fill(LiveTheme.borderSubtle)
            .frame(height: 1)
    }

    // MARK: - Filas

    private func fieldRow(_ title: String, prompt: String, text: Binding<String>, field: Field) -> some View {
        HStack(spacing: 12) {
            rowTitle(title)
                .frame(width: 86, alignment: .leading)
            boxedField(title, prompt: prompt, text: text, field: field)
        }
    }

    private func rowTitle(_ title: String) -> some View {
        Text(title)
            .font(LiveTypography.dynamicTitle(size: 14, weight: .regular))
            .foregroundStyle(LiveTheme.textPrimary.opacity(0.9))
    }

    private func boxedField(
        _ title: String,
        prompt: String,
        text: Binding<String>,
        field: Field,
        isTime: Bool = false
    ) -> some View {
        TextField(title, text: text, prompt: Text(prompt).foregroundStyle(LiveTheme.textMuted))
            .textFieldStyle(.plain)
            .labelsHidden()
            .font(isTime ? .system(size: 14, design: .monospaced) : .system(size: 14))
            .foregroundStyle(LiveTheme.textPrimary)
            .focused($focusedField, equals: field)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LiveTheme.panelBackground))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(focusedField == field ? LiveTheme.accentGreen.opacity(0.8) : LiveTheme.borderSubtle)
            )
            .contentShape(Rectangle())
            .onTapGesture { focusedField = field }
            .accessibilityLabel(title)
    }

    private var tempoRow: some View {
        HStack(spacing: 8) {
            rowTitle("Tempo")
            Spacer(minLength: 12)
            TextField("Tempo", text: $draft.tempo, prompt: Text(verbatim: ""))
                .textFieldStyle(.plain)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .font(.system(size: 14).monospacedDigit())
                .foregroundStyle(LiveTheme.textPrimary)
                .focused($focusedField, equals: .tempo)
                .frame(width: 90)
                // El texto de ayuda nativo no respeta la alineación a la derecha en macOS.
                .overlay(alignment: .trailing) {
                    if draft.tempo.isEmpty {
                        Text("Opcional")
                            .font(.system(size: 14).italic())
                            .foregroundStyle(LiveTheme.textMuted)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("Tempo en BPM, opcional")
            Text("BPM")
                .font(.system(size: 14))
                .foregroundStyle(LiveTheme.textSecondary)
        }
        .frame(height: 32)
        .contentShape(Rectangle())
        .onTapGesture { focusedField = .tempo }
    }

    @ViewBuilder
    private var meterRow: some View {
        menuRow("Compás", value: draft.timeSignature.description) {
            ForEach(SongMetadataDraft.commonTimeSignatures, id: \.self) { meter in
                checkButton(meter.description, isOn: !isCustomMeter && draft.timeSignature == meter) {
                    isCustomMeter = false
                    draft.timeSignature = meter
                }
            }
            Divider()
            checkButton("Otro…", isOn: isCustomMeter) { isCustomMeter = true }
        }
        if isCustomMeter {
            HStack(spacing: 8) {
                Spacer()
                Stepper("\(draft.timeSignature.numerator)", value: $draft.timeSignature.numerator, in: 1...32)
                    .accessibilityLabel("Tiempos por compás")
                Text("/")
                    .foregroundStyle(LiveTheme.textSecondary)
                Picker("Figura", selection: $draft.timeSignature.denominator) {
                    ForEach(SongMetadataDraft.denominators, id: \.self) { Text("\($0)").tag($0) }
                }
                .labelsHidden()
                .frame(width: 68)
            }
            .font(.system(size: 14).monospacedDigit())
            .frame(height: 32)
        }
    }

    @ViewBuilder
    private var keyRow: some View {
        menuRow("Tonalidad", value: draft.musicalKey.isEmpty ? "Sin definir" : draft.musicalKey) {
            checkButton("Sin definir", isOn: draft.musicalKey.isEmpty) { selectKey("") }
            Divider()
            Menu("Mayores") { keyButtons(SongMetadataDraft.majorKeys) }
            Menu("Menores") { keyButtons(SongMetadataDraft.minorKeys) }
            Divider()
            Button("Escribir otra…") {
                isCustomKey = true
                focusedField = .key
            }
        }
        if isCustomKey {
            HStack {
                Spacer()
                boxedField("Tonalidad", prompt: "Por ejemplo, Bb", text: $draft.musicalKey, field: .key)
                    .frame(width: 160)
            }
            .padding(.vertical, 2)
        }
    }

    private func keyButtons(_ keys: [String]) -> some View {
        ForEach(keys, id: \.self) { key in
            checkButton(key, isOn: draft.musicalKey == key) { selectKey(key) }
        }
    }

    private func selectKey(_ key: String) {
        isCustomKey = false
        draft.musicalKey = key
    }

    private func menuRow<Items: View>(
        _ title: String,
        value: String,
        @ViewBuilder items: () -> Items
    ) -> some View {
        Menu {
            items()
        } label: {
            HStack(spacing: 10) {
                rowTitle(title)
                Spacer(minLength: 12)
                Text(value)
                    .font(.system(size: 14).monospacedDigit())
                    .foregroundStyle(LiveTheme.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(LiveTheme.textSecondary)
            }
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }

    @ViewBuilder
    private func checkButton(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if isOn {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    // MARK: - Inicio y final

    private var trimRow: some View {
        HStack(alignment: .bottom, spacing: 20) {
            timeField("Inicio", text: $draft.trimStart, field: .start)
            timeField("Final", text: $draft.trimEnd, field: .end)
            Spacer(minLength: 0)
            Button {
                draft.resetTrim(of: song)
            } label: {
                Label("Restablecer", systemImage: "arrow.counterclockwise")
                    .font(LiveTypography.bodyRegular)
                    .foregroundStyle(LiveTheme.textSecondary)
                    .frame(height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(draft.usesFullLength(of: song))
            .help("Usar la canción completa, de principio a fin")
        }
    }

    private func timeField(_ title: String, text: Binding<String>, field: Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(LiveTypography.bodyRegular)
                .foregroundStyle(LiveTheme.textPrimary.opacity(0.9))
            boxedField(title, prompt: "00:00.00", text: text, field: field, isTime: true)
        }
        .frame(width: 128)
        .help("Minutos:segundos. También acepta solo segundos, por ejemplo 75.5")
    }

    // MARK: - Pie

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let validationError {
                Text(validationError)
                    .font(LiveTypography.bodySmallSemibold)
                    .foregroundStyle(LiveTheme.accentDanger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Spacer()
                Button { dismiss() } label: {
                    footerLabel("Cancelar", color: LiveTheme.textPrimary, background: LiveTheme.controlBackground)
                }
                .keyboardShortcut(.cancelAction)
                Button { save() } label: {
                    footerLabel("Guardar", color: LiveTheme.canvasBackground, background: LiveTheme.accentGreen)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving)
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 18)
    }

    private func footerLabel(_ title: String, color: Color, background: Color) -> some View {
        Text(title)
            .font(LiveTypography.subheadlineSemibold)
            .foregroundStyle(color)
            .frame(width: 96, height: 32)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(background))
            .contentShape(Rectangle())
    }

    private func save() {
        guard !isSaving else { return }
        validationError = nil
        switch draft.makeUpdate(for: song) {
        case .failure(let error):
            validationError = error.message
        case .success(let update):
            isSaving = true
            Task {
                if await store.updateSongMetadata(songID: song.id, update: update) {
                    dismiss()
                } else if let alert = store.alerts.last(where: { $0.kind == .loadSongError || $0.kind == .generalError }) {
                    validationError = "\(alert.title): \(alert.message)"
                } else {
                    validationError = "No se pudieron guardar los cambios."
                }
                isSaving = false
            }
        }
    }
}
