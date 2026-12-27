import SequenceCore
import SwiftUI

/// Panel de selección de interfaz de audio, resumen de salidas → pistas de la canción actual y tono de prueba (A5, C1).
/// La salida de cada pista se elige directamente en su canal de la consola (sin asignación de buses).
public struct AudioRoutingSheet: View {
    @Bindable var store: AppSessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTestChannel: Int = 1

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        let activeDevice = store.snapshot.activeDevice
        let channelCount = max(0, activeDevice?.outputChannelCount ?? 0)
        let validation = store.snapshot.routingValidation

        VStack(alignment: .leading, spacing: 14) {
            // Encabezado
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Salidas de audio y tono de prueba")
                        .font(.title2.bold())
                    Text("Las salidas se eligen en cada pista de la consola y se guardan por canción y por interfaz. Frecuencia recomendada para vivo: 48 kHz.")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                Spacer()
                Button("Cerrar") {
                    Task {
                        await store.stopTestTone()
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }

            // Nota obligatoria C1 sobre salidas virtuales o digitales
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(LiveTheme.accentCue)
                Text(DefaultRoutingFactory.virtualOutputsNoticeES)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LiveTheme.textPrimary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(LiveTheme.accentCue.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(LiveTheme.accentCue.opacity(0.45), lineWidth: 1)
                    )
            )

            // Selección de interfaz
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("INTERFAZ DE AUDIO")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Spacer()
                    Button {
                        Task {
                            await store.refreshAvailableDevices()
                        }
                    } label: {
                        Label("Actualizar lista", systemImage: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if store.snapshot.transportState.isActivelyPlaying {
                    Label(
                        "Reproducción activa: detén la música antes de cambiar a otra interfaz de audio.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LiveTheme.accentWarning)
                }

                if store.availableDevices.isEmpty {
                    Text("No se detectaron interfaces de salida disponibles.")
                        .font(.system(size: 13))
                        .foregroundStyle(LiveTheme.accentWarning)
                } else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(store.availableDevices) { device in
                                deviceRow(device, isSelected: device.uid == activeDevice?.uid)
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                }
            }
            .stageCard(padding: 12)

            // Estado de frecuencia de la interfaz activa (B.1 y B.4)
            if let device = activeDevice {
                switch store.snapshot.outputSampleRateMode {
                case .native48kHz:
                    EmptyView()
                case .awaitingSwitchTo48kHz(let currentRate):
                    HStack(spacing: 12) {
                        Image(systemName: "waveform.badge.exclamationmark")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(LiveTheme.accentWarning)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("«\(device.name)» está en \(TimeFormatting.sampleRate(currentRate)) y admite 48 kHz")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundStyle(LiveTheme.textPrimary)
                            Text("Secuencias no cambia la frecuencia sin tu permiso porque afecta a otras apps que usan este dispositivo.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(LiveTheme.textSecondary)
                        }
                        Spacer()
                        Button("Cambiar a 48 kHz") {
                            Task {
                                await store.switchActiveDeviceSampleRateTo48kHz()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(LiveTheme.accentWarning)
                        .disabled(store.snapshot.transportState.isActivelyPlaying)
                    }
                    .padding(11)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(LiveTheme.accentWarning.opacity(0.16))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(LiveTheme.accentWarning.opacity(0.65), lineWidth: 1)
                            )
                    )
                case .convertingForRehearsal(let outputRate):
                    let accent = device.isBluetooth ? LiveTheme.accentWarning : LiveTheme.accentCue
                    HStack(spacing: 10) {
                        Image(systemName: device.isBluetooth ? "wave.3.right.circle.fill" : "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(
                                device.isBluetooth
                                    ? "Convirtiendo 48 kHz → \(TimeFormatting.sampleRate(outputRate)) (solo para ensayo • Bluetooth con retraso)"
                                    : "Convirtiendo 48 kHz → \(TimeFormatting.sampleRate(outputRate)) (solo para ensayo)"
                            )
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(LiveTheme.textPrimary)
                            Text(
                                device.isBluetooth
                                    ? "«\(device.name)» no admite 48 kHz. Se convierte al final de la mezcla manteniendo todas las pistas alineadas. Por ser Bluetooth suena con retraso; úsalo solo para ensayo."
                                    : "«\(device.name)» no admite 48 kHz. Se convierte al final de la mezcla manteniendo todas las pistas alineadas (recomendado solo para ensayo)."
                            )
                            .font(.system(size: 11.5))
                            .foregroundStyle(LiveTheme.textSecondary)
                        }
                        Spacer()
                    }
                    .padding(11)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(accent.opacity(0.15))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(accent.opacity(0.55), lineWidth: 1)
                            )
                    )
                }
            }

            // Avisos de revisión o salidas inexistentes
            if let validation, !validation.isValid {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Hay pistas apuntando a salidas que no existen en esta interfaz (quedarán en silencio)", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(LiveTheme.accentDanger)
                    ForEach(validation.invalidTracks) { invalid in
                        Text("• \(invalid.messageES)")
                            .font(.system(size: 12))
                            .foregroundStyle(LiveTheme.textPrimary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LiveTheme.accentDanger.opacity(0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(LiveTheme.accentDanger.opacity(0.6), lineWidth: 1)
                        )
                )
            } else if store.snapshot.requiresRoutingReview {
                HStack {
                    Label("Revisa las salidas asignadas a las pistas en esta interfaz antes de reproducir.", systemImage: "checkmark.shield")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(LiveTheme.accentWarning)
                    Spacer()
                    Button("Confirmar ruta") {
                        Task {
                            await store.acknowledgeRoutingReview()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LiveTheme.accentPlay)
                    .controlSize(.small)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LiveTheme.accentWarning.opacity(0.15))
                )
            }

            // Tabla resumen: Salida -> Pistas de la canción actual (A5)
            outputToTracksSummaryCard(device: activeDevice)

            // Tono de prueba por salida (-20 dBFS, bloqueado durante la reproducción)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("TONO DE PRUEBA DE BAJO NIVEL (-20 dBFS)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Spacer()
                    if store.snapshot.transportState.isActivelyPlaying {
                        Label("Desactivado durante la reproducción", systemImage: "speaker.slash.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LiveTheme.accentWarning)
                    }
                }

                if let device = activeDevice, channelCount > 0 {
                    HStack(spacing: 12) {
                        Picker("Salida a probar:", selection: $selectedTestChannel) {
                            ForEach(1...channelCount, id: \.self) { ch in
                                Text(channelOptionLabel(ch, device: device)).tag(ch)
                            }
                        }
                        .frame(maxWidth: 300)
                        .disabled(!store.snapshot.canPlayTestTone)

                        let isTestingThis = store.snapshot.isTestToneActive && store.activeTestToneChannel == selectedTestChannel
                        Button {
                            Task {
                                await store.toggleTestTone(channel: selectedTestChannel)
                            }
                        } label: {
                            Label(
                                isTestingThis ? "Detener tono de prueba" : "Enviar tono a salida \(selectedTestChannel)",
                                systemImage: isTestingThis ? "stop.circle.fill" : "waveform.circle.fill"
                            )
                            .font(.system(size: 13, weight: .bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isTestingThis ? LiveTheme.accentDanger : LiveTheme.accentCue)
                        .disabled(!store.snapshot.canPlayTestTone && !store.snapshot.isTestToneActive)

                        if store.snapshot.isTestToneActive && !isTestingThis {
                            Button("Detener") {
                                Task {
                                    await store.stopTestTone()
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                } else {
                    Text("Selecciona una interfaz conectada para enviar un tono de prueba a una salida.")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textMuted)
                }
            }
            .stageCard(padding: 12)
        }
        .padding(20)
        .frame(width: 760)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
        .onAppear {
            clampSelectedTestChannel()
        }
        .onChange(of: store.snapshot.activeDevice?.outputChannelCount) { _, _ in
            clampSelectedTestChannel()
        }
    }

    // MARK: - Tabla resumen Salida -> Pistas (A5)

    private struct OutputSummaryRow: Identifiable {
        let id: String
        let assignment: OutputChannelAssignment
        let label: String
        let tracks: [Track]
        let isInvalid: Bool
        let hasCueAndMusicOverlap: Bool
    }

    private func buildSummaryRows(device: AudioOutputDeviceInfo?) -> [OutputSummaryRow] {
        let tracks = store.activeTracks.isEmpty ? (store.currentSong?.tracks ?? []) : store.activeTracks
        guard !tracks.isEmpty else { return [] }
        let maxChannels = device?.outputChannelCount ?? 0

        var grouped: [OutputChannelAssignment: [Track]] = [:]
        for track in tracks {
            let assignment = store.outputAssignment(for: track)
            grouped[assignment, default: []].append(track)
        }

        let sortedAssignments = grouped.keys.sorted { lhs, rhs in
            let lFirst = lhs.referencedChannels.first ?? Int.max
            let rFirst = rhs.referencedChannels.first ?? Int.max
            if lFirst != rFirst { return lFirst < rFirst }
            return lhs.referencedChannels.count < rhs.referencedChannels.count
        }

        return sortedAssignments.map { assignment in
            let assignedTracks = grouped[assignment] ?? []
            let missing = assignment.referencedChannels.filter { $0 < 1 || $0 > maxChannels }
            let isInvalid = (device != nil && !missing.isEmpty)
            let hasCue = assignedTracks.contains { $0.category.isCueSignal }
            let hasMusic = assignedTracks.contains { !$0.category.isCueSignal }
            return OutputSummaryRow(
                id: assignment.displayNameES,
                assignment: assignment,
                label: assignment.formattedLabel(for: device),
                tracks: assignedTracks,
                isInvalid: isInvalid,
                hasCueAndMusicOverlap: hasCue && hasMusic && !isInvalid && (maxChannels >= 3 || (maxChannels == 2 && assignment != .mono(channel: 1) && assignment != .mono(channel: 2)))
            )
        }
    }

    private func outputToTracksSummaryCard(device: AudioOutputDeviceInfo?) -> some View {
        let rows = buildSummaryRows(device: device)
        let songTitle = store.currentSong?.title

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("RESUMEN DE SALIDAS → PISTAS\(songTitle.map { " («\($0)»)" } ?? "")")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(LiveTheme.textMuted)
                Spacer()
                if let device {
                    Text("\(device.outputChannelCount) salidas disponibles")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(LiveTheme.textSecondary)
                }
            }

            if rows.isEmpty {
                Text("Selecciona una canción para ver qué pistas salen por cada canal.")
                    .font(.system(size: 12))
                    .foregroundStyle(LiveTheme.textMuted)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(rows) { row in
                            HStack(alignment: .top, spacing: 12) {
                                HStack(spacing: 5) {
                                    if row.isInvalid {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(LiveTheme.accentDanger)
                                    } else if row.hasCueAndMusicOverlap {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(LiveTheme.accentWarning)
                                    }
                                    Text(row.label)
                                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                                        .foregroundStyle(row.isInvalid ? LiveTheme.accentDanger : LiveTheme.accentCue)
                                }
                                .frame(width: 190, alignment: .leading)

                                Text("→")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(LiveTheme.textMuted)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.tracks.map { "\($0.name) (\($0.category.displayNameES))" }.joined(separator: "  •  "))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(row.isInvalid ? LiveTheme.textMuted : LiveTheme.textPrimary)
                                    if row.isInvalid {
                                        Text("Salida inexistente en esta interfaz — pista(s) en silencio")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(LiveTheme.accentDanger)
                                    } else if row.hasCueAndMusicOverlap {
                                        Text("Click o Guía comparten esta salida con música")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(LiveTheme.accentWarning)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(LiveTheme.elevatedSurface)
                            )
                        }
                    }
                }
                .frame(maxHeight: 190)
            }
        }
        .stageCard(padding: 12)
    }

    private func clampSelectedTestChannel() {
        let count = max(1, store.snapshot.activeDevice?.outputChannelCount ?? 1)
        if selectedTestChannel < 1 || selectedTestChannel > count {
            selectedTestChannel = 1
        }
    }

    private func deviceRow(_ device: AudioOutputDeviceInfo, isSelected: Bool) -> some View {
        Button {
            Task {
                await store.selectOutputDevice(uid: device.uid)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? LiveTheme.accentPlay : LiveTheme.textMuted)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(device.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(LiveTheme.textPrimary)
                        if device.isBuiltIn {
                            Text("Salida integrada de la Mac")
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(LiveTheme.accentWarning.opacity(0.22)))
                                .foregroundStyle(LiveTheme.accentWarning)
                        }
                        if device.isBluetooth {
                            Text("Bluetooth • con retraso")
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(LiveTheme.accentWarning.opacity(0.22)))
                                .foregroundStyle(LiveTheme.accentWarning)
                        }
                    }
                    HStack(spacing: 10) {
                        Text("\(device.outputChannelCount) canales de salida")
                        Text("Actual: \(TimeFormatting.sampleRate(device.nominalSampleRate))")
                        if device.isOperatingAt48kHz {
                            Text("Nativo 48 kHz")
                                .foregroundStyle(LiveTheme.accentPlay)
                        } else if device.supports48kHz {
                            Text("Admite 48 kHz (requiere cambiar)")
                                .foregroundStyle(LiveTheme.accentWarning)
                        } else {
                            Text("Conversión para ensayo")
                                .foregroundStyle(LiveTheme.accentCue)
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(LiveTheme.textSecondary)
                }
                Spacer()
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? LiveTheme.elevatedSurface : LiveTheme.canvasBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? LiveTheme.accentPlay : LiveTheme.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func channelOptionLabel(_ channel: Int, device: AudioOutputDeviceInfo) -> String {
        if let name = device.coreAudioName(forChannel: channel) {
            return "\(channel) · \(name)"
        }
        return "Salida \(channel)"
    }
}
