import SequenceCore
import SwiftUI

/// Panel para detectar el pulso del click, elegir subdivisiones, confirmar el «1» del compás
/// y configurar tempo/primer pulso a mano (B1–B3).
public struct PulseSetupSheet: View {
    @Bindable var store: AppSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var manualBPMText: String = "120"
    @State private var manualFirstBeatSeconds: Double = 0
    @State private var customMeterNumerator: Int = 4
    @State private var customMeterDenominator: Int = 4
    @State private var useCustomMeterForMarker: Bool = false

    public init(store: AppSessionStore) {
        self.store = store
    }

    private var beatGrid: SongBeatGrid {
        store.activeCueDocument?.beatGrid ?? .empty
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pulso y compás")
                        .font(.title3.bold())
                    Text("«\(store.currentSong?.title ?? "")»")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                Spacer()
                Toggle(
                    "Ajustar indicaciones al pulso",
                    isOn: Binding(
                        get: { beatGrid.snapToBeatEnabled },
                        set: { newVal in
                            Task { await store.setSnapToBeatEnabled(newVal) }
                        }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            // 1) Detección automática sobre pista de Click (B1)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("1. Detección automática en pista de Click")
                        .font(.system(size: 12.5, weight: .bold))
                    Spacer()
                    if store.isAnalyzingClickPulse {
                        ProgressView().controlSize(.small)
                    }
                    Button {
                        Task { await store.analyzeClickPulseForCurrentSong() }
                    } label: {
                        Label("Analizar click", systemImage: "metronome")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LiveTheme.accentCue)
                    .disabled(store.isAnalyzingClickPulse || store.currentSong?.tracks.contains(where: { $0.category == .click }) != true)
                }

                if store.currentSong?.tracks.contains(where: { $0.category == .click }) != true {
                    Text("Esta canción no tiene pista de Click. Usa la sección de tempo y primer pulso a mano abajo.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(LiveTheme.textMuted)
                } else if beatGrid.source == .detectedFromClick {
                    let confPct = Int((beatGrid.confidence * 100).rounded())
                    Text("Detectados \(beatGrid.detectedOnsetsFrames.count) golpes (\(beatGrid.beatFrames.count) tiempos resueltos, confianza \(confPct)%). Sirve con cambios de tempo y golpes faltantes.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(beatGrid.isReliableDetection ? LiveTheme.accentPlay : LiveTheme.accentWarning)

                    if !beatGrid.isReliableDetection {
                        Text("La detección no es suficientemente confiable; puedes definir el tempo y primer pulso a mano abajo.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(LiveTheme.accentWarning)
                    }

                    // Propuesta y selector de subdivisión (B2)
                    if let proposal = beatGrid.subdivisionProposal {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(proposal.explanationES)
                                .font(.system(size: 11.5))
                                .foregroundStyle(LiveTheme.textPrimary)

                            HStack(spacing: 8) {
                                subdivisionButton(
                                    title: String(format: "%.1f BPM (pares = tiempo)", proposal.proposedBeatBPM),
                                    mode: .everySecondHitStartingEven
                                )
                                subdivisionButton(
                                    title: String(format: "%.1f BPM (impares = tiempo)", proposal.proposedBeatBPM),
                                    mode: .everySecondHitStartingOdd
                                )
                                subdivisionButton(
                                    title: String(format: "%.1f BPM (todos = tiempo)", proposal.rawHitBPM),
                                    mode: .everyHitIsBeat
                                )
                            }
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(LiveTheme.accentCue.opacity(0.14))
                        )
                    } else {
                        HStack(spacing: 8) {
                            subdivisionButton(title: "Cada golpe es tiempo", mode: .everyHitIsBeat)
                            subdivisionButton(title: "Corcheas (pares)", mode: .everySecondHitStartingEven)
                            subdivisionButton(title: "Corcheas (impares)", mode: .everySecondHitStartingOdd)
                        }
                    }
                }
            }
            .stageCard(padding: 12)

            // 2) Confirmación del «1» del compás y cambios de compás (B2)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("2. Confirmar tiempo «1» del compás")
                        .font(.system(size: 12.5, weight: .bold))
                    Spacer()
                    if !beatGrid.isDownbeatConfirmed {
                        Text("Pendiente de confirmar")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(LiveTheme.accentWarning)
                    }
                }

                Text("Coloca el cabezal en un golpe que sea el «1» del compás y pulsa Confirmar (Secuencias nunca adivina el «1»). Puedes agregar otro «1» más adelante si cambia el compás.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(LiveTheme.textSecondary)

                HStack(spacing: 10) {
                    Button {
                        let ts = useCustomMeterForMarker
                            ? TimeSignature(numerator: customMeterNumerator, denominator: customMeterDenominator)
                            : nil
                        Task { await store.confirmDownbeatMarker(timeSignature: ts) }
                    } label: {
                        Label("Marcar posición actual como «1»", systemImage: "1.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LiveTheme.accentPlay)

                    Toggle("Cambio de compás:", isOn: $useCustomMeterForMarker)
                        .controlSize(.small)

                    if useCustomMeterForMarker {
                        Stepper("\(customMeterNumerator)/\(customMeterDenominator)", value: $customMeterNumerator, in: 1...12)
                            .frame(width: 115)
                    }
                }

                if !beatGrid.downbeatMarkers.isEmpty, let song = store.currentSong {
                    VStack(spacing: 4) {
                        ForEach(beatGrid.downbeatMarkers) { marker in
                            HStack {
                                Image(systemName: "1.circle.fill")
                                    .foregroundStyle(LiveTheme.accentPlay)
                                Text(TimeFormatting.mmssTenths(Double(marker.frame) / song.sampleRate))
                                    .font(.system(size: 11.5, design: .monospaced))
                                if let ts = marker.timeSignature {
                                    Text("(\(ts.description))")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(LiveTheme.accentCue)
                                }
                                Spacer()
                                Button {
                                    Task { await store.removeDownbeatMarker(id: marker.id) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(LiveTheme.accentDanger)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(LiveTheme.elevatedSurface))
                        }
                    }
                }
            }
            .stageCard(padding: 12)

            // 3) Tempo y primer pulso a mano (B3)
            VStack(alignment: .leading, spacing: 8) {
                Text("3. Tempo y primer pulso a mano (sin click o detección poco confiable)")
                    .font(.system(size: 12.5, weight: .bold))

                HStack(spacing: 10) {
                    Text("BPM:")
                        .font(.system(size: 11.5))
                    TextField("120", text: $manualBPMText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)

                    Text("Primer pulso (s):")
                        .font(.system(size: 11.5))
                    TextField("0.00", value: $manualFirstBeatSeconds, format: .number.precision(.fractionLength(2)))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)

                    Button("Usar cabezal") {
                        if let song = store.currentSong {
                            manualFirstBeatSeconds = Double(store.playbackPosition.currentFrame) / song.sampleRate
                        }
                    }
                    .controlSize(.small)

                    Spacer()

                    Button("Aplicar pulso manual") {
                        let bpm = Double(manualBPMText.replacingOccurrences(of: ",", with: ".")) ?? store.currentSong?.tempoBPM ?? 120.0
                        let firstFrame = Int64((max(0, manualFirstBeatSeconds) * LibraryAudioFormat.sampleRate).rounded())
                        Task {
                            await store.setManualBeatGrid(
                                tempoBPM: bpm,
                                firstBeatFrame: firstFrame,
                                snapEnabled: beatGrid.snapToBeatEnabled
                            )
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .stageCard(padding: 12)

            HStack {
                Spacer()
                Button("Listo") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
        .onAppear {
            let bpm = beatGrid.manualTempoBPM ?? store.currentSong?.tempoBPM ?? 120.0
            manualBPMText = String(format: "%.1f", bpm)
            if let first = beatGrid.manualFirstBeatFrame, let song = store.currentSong {
                manualFirstBeatSeconds = Double(first) / song.sampleRate
            }
            if let song = store.currentSong {
                customMeterNumerator = song.timeSignature.numerator
                customMeterDenominator = song.timeSignature.denominator
            }
        }
    }

    private func subdivisionButton(title: String, mode: ClickSubdivisionMode) -> some View {
        let isSelected = (beatGrid.subdivisionMode == mode)
        return Button {
            Task { await store.setClickSubdivisionMode(mode) }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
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
