import SequenceCore
import SwiftUI

/// Panel de diagnóstico en vivo del motor de audio: underruns, buffers, latencia, frecuencia y errores de lectura (R3).
public struct DiagnosticsSheet: View {
    @Bindable var store: AppSessionStore
    @Environment(\.dismiss) private var dismiss

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        let diag = store.diagnostics
        let snap = store.snapshot
        let fillRatio: Double = diag.bufferCapacityFrames > 0
            ? min(1.0, max(0.0, Double(diag.minimumBufferFillFrames) / Double(diag.bufferCapacityFrames)))
            : 0.0

        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Diagnóstico del motor de audio")
                        .font(.title2.bold())
                    Text("Supervisión en tiempo real de buffers, underruns, reloj de 48 kHz y lectura de disco.")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                Spacer()
                Button("Reiniciar contadores") {
                    Task {
                        await store.resetDiagnostics()
                    }
                }
                .buttonStyle(.bordered)

                Button("Cerrar") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }

            // Métricas clave en tarjetas
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                metricCard(
                    title: "UNDERRUNS",
                    value: "\(diag.underrunCount)",
                    subtitle: "\(diag.underrunFrames) muestras perdidas",
                    accent: diag.underrunCount == 0 ? LiveTheme.accentPlay : LiveTheme.accentDanger
                )

                metricCard(
                    title: "ERRORES DE LECTURA",
                    value: "\(diag.diskReadErrorCount)",
                    subtitle: diag.failedTrackNames.isEmpty ? "Todas las pistas íntegras" : diag.failedTrackNames.joined(separator: ", "),
                    accent: diag.diskReadErrorCount == 0 ? LiveTheme.accentPlay : LiveTheme.accentDanger
                )

                let srDisplay: (value: String, subtitle: String, accent: Color) = {
                    let isBT = snap.activeDevice?.isBluetooth == true
                    switch diag.outputSampleRateMode {
                    case .native48kHz:
                        return (
                            TimeFormatting.sampleRate(diag.sampleRate),
                            "Nativo a 48 kHz (sin conversión)",
                            LiveTheme.accentPlay
                        )
                    case .awaitingSwitchTo48kHz(let rate):
                        return (
                            TimeFormatting.sampleRate(rate),
                            "Admite 48 kHz (requiere «Cambiar a 48 kHz»)",
                            LiveTheme.accentWarning
                        )
                    case .convertingForRehearsal(let rate):
                        return (
                            "48 → \(TimeFormatting.sampleRate(rate))",
                            isBT ? "Convirtiendo (ensayo • Bluetooth con retraso)" : "Convirtiendo en C (solo para ensayo)",
                            isBT ? LiveTheme.accentWarning : LiveTheme.accentCue
                        )
                    }
                }()
                metricCard(
                    title: "FRECUENCIA DE RELOJ",
                    value: srDisplay.value,
                    subtitle: srDisplay.subtitle,
                    accent: srDisplay.accent
                )

                metricCard(
                    title: "BUFFER MÍNIMO",
                    value: "\(Int((fillRatio * 100).rounded()))%",
                    subtitle: "\(diag.minimumBufferFillFrames) / \(diag.bufferCapacityFrames) muestras",
                    accent: fillRatio >= 0.25 || diag.totalCallbacks == 0 ? LiveTheme.accentCue : LiveTheme.accentWarning
                )

                metricCard(
                    title: "DURACIÓN CALLBACK",
                    value: String(format: "%.0f µs", diag.lastCallbackDurationMicroseconds),
                    subtitle: String(format: "Máx: %.0f µs • %llu llamadas", diag.maxCallbackDurationMicroseconds, diag.totalCallbacks),
                    accent: LiveTheme.textPrimary
                )

                metricCard(
                    title: "PREVENCIÓN DE REPOSO",
                    value: snap.isPreventingSleep ? "ACTIVA" : "INACTIVA",
                    subtitle: snap.isLiveModeActive ? "Modo en vivo encendido" : "Activa Modo en vivo para impedir reposo",
                    accent: snap.isPreventingSleep ? LiveTheme.accentPlay : LiveTheme.textSecondary
                )
            }

            // Estado detallado de dispositivo
            VStack(alignment: .leading, spacing: 6) {
                Text("ESTADO DE LA INTERFAZ")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(LiveTheme.textMuted)
                HStack {
                    Text("Interfaz:")
                        .foregroundStyle(LiveTheme.textSecondary)
                    Text(diag.deviceName ?? "Ninguna seleccionada")
                        .fontWeight(.semibold)
                    Spacer()
                    Text("Canales: \(diag.outputChannelCount)")
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                .font(.system(size: 13))

                HStack {
                    Text("Conexión:")
                        .foregroundStyle(LiveTheme.textSecondary)
                    Text(connectionStateLabel(diag.deviceConnectionState))
                        .fontWeight(.semibold)
                        .foregroundStyle(connectionStateColor(diag.deviceConnectionState))
                    Spacer()
                    Text("Muestras renderizadas: \(diag.totalFramesRendered)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(LiveTheme.textMuted)
                }
                .font(.system(size: 13))

                if let lastAlert = diag.lastAlertMessageES, !lastAlert.isEmpty {
                    Divider()
                    Text("Último aviso del motor:")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.accentWarning)
                    Text(lastAlert)
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textPrimary)
                }
            }
            .stageCard(padding: 12)

            // Controles de prueba solo visibles en modo simulado (--simulated-audio)
            if let simulated = store.simulatedBackend {
                VStack(alignment: .leading, spacing: 8) {
                    Text("PRUEBAS DE SIMULACIÓN (SIN HARDWARE NI SONIDO)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.accentCue)
                    Text("Permite verificar avisos de desconexión, reconexión, cambio a 44.1 kHz y reducción de salidas.")
                        .font(.system(size: 11))
                        .foregroundStyle(LiveTheme.textSecondary)

                    HStack(spacing: 8) {
                        Button("Simular desconexión") {
                            simulated.simulateDisconnect()
                        }
                        .buttonStyle(.bordered)

                        Button("Simular reconexión") {
                            simulated.simulateReconnect()
                        }
                        .buttonStyle(.bordered)

                        Button("Simular 44.1 kHz") {
                            simulated.simulateExternalSampleRateChange(to: 44_100)
                        }
                        .buttonStyle(.bordered)

                        Button("Volver a 48 kHz") {
                            simulated.simulateExternalSampleRateChange(to: 48_000)
                        }
                        .buttonStyle(.bordered)

                        Button("Reducir a 2 salidas") {
                            simulated.simulateChannelCountChange(to: 2)
                        }
                        .buttonStyle(.bordered)
                    }
                    .controlSize(.small)
                }
                .stageCard(padding: 12, borderColor: LiveTheme.accentCue.opacity(0.4))
            }
        }
        .padding(20)
        .frame(width: 720)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
        .onAppear {
            Task {
                await store.refreshEnginePoll()
            }
        }
    }

    private func metricCard(title: String, value: String, subtitle: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(LiveTheme.textMuted)
            Text(value)
                .font(.system(size: 24, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(LiveTheme.textSecondary)
                .lineLimit(2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LiveTheme.elevatedSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
        )
    }

    private func connectionStateLabel(_ state: DeviceConnectionState) -> String {
        switch state {
        case .unselected:
            return "Sin seleccionar"
        case .connected:
            return "Conectada y lista"
        case .disconnected(_, let name, _):
            return "Desconectada («\(name)»)"
        case .reconnectedAwaitingOperator:
            return "Reconectada (esperando orden del operador)"
        }
    }

    private func connectionStateColor(_ state: DeviceConnectionState) -> Color {
        switch state {
        case .connected:
            return LiveTheme.accentPlay
        case .reconnectedAwaitingOperator, .unselected:
            return LiveTheme.accentWarning
        case .disconnected:
            return LiveTheme.accentDanger
        }
    }
}
