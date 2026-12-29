import SequenceCore
import SwiftUI

/// Adelanta o atrasa una voz respecto al click, por encima de la alineación automática, y la deja oír sobre el click.
struct VoiceTimingControl: View {
    @Bindable var store: AppSessionStore
    let phrase: CuePhraseSource

    static let stepMs = 10.0

    static func label(forMs value: Double) -> String {
        let ms = Int(value.rounded())
        if ms == 0 { return "A tiempo" }
        return ms < 0 ? "\(-ms) ms antes" : "\(ms) ms después"
    }

    private var value: Double { store.voiceLibrary.timingAdjustmentMs(for: phrase) }

    var body: some View {
        let isPlaying = store.isPlaybackActiveOrStarting
        HStack(spacing: 6) {
            iconButton("metronome", label: "Escuchar con click", help: "Escuchar sobre el click: la palabra debe caer en el tercer golpe") {
                if let samples = store.voiceOverClick(for: phrase) { store.previewCueAudio(samples48kMono: samples) }
            }
            .disabled(isPlaying)
            .opacity(isPlaying ? 0.35 : 1)
            iconButton("minus", label: "Adelantar", help: "Que suene 10 ms antes") { shift(-Self.stepMs) }
            Button { shift(-value) } label: {
                Text(Self.label(forMs: value))
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(value == 0 ? LiveTheme.textSecondary : LiveTheme.textPrimary)
                    .frame(width: 104)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Pulsa para volver al ajuste automático")
            iconButton("plus", label: "Atrasar", help: "Que suene 10 ms después") { shift(Self.stepMs) }
        }
        .fixedSize()
    }

    private func shift(_ delta: Double) {
        Task { await store.setVoiceTimingAdjustment(for: phrase, milliseconds: value + delta) }
    }

    private func iconButton(_ icon: String, label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(LiveTheme.textPrimary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.white.opacity(0.14)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
    }
}
