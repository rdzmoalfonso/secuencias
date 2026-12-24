import SequenceCore
import SwiftUI

/// Panel de selección de interfaz de audio, asignación de salidas por bus y tono de prueba (R4).
/// Admite cualquier interfaz reconocida por macOS y cualquier canal expuesto (sin asumir que todos son analógicos).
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
        let invalidBusIDs = Set(validation?.invalidRoutes.map(\.busID) ?? [])

        VStack(alignment: .leading, spacing: 16) {
            // Encabezado
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Salidas de audio y ruteo de buses")
                        .font(.title2.bold())
                    Text("La ruta se guarda automáticamente por interfaz de audio. Frecuencia requerida: 48 kHz.")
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
                    .frame(maxHeight: 150)
                }
            }
            .stageCard(padding: 12)

            // Avisos de revisión o canales inexistentes
            if let validation, !validation.isValid {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Hay buses apuntando a salidas que no existen en esta interfaz", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(LiveTheme.accentDanger)
                    ForEach(validation.invalidRoutes, id: \.busID) { invalid in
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
                    Label("Revisa la asignación de salidas para esta interfaz antes de reproducir.", systemImage: "checkmark.shield")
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

            // Tabla de asignación por bus
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("ASIGNACIÓN DE BUSES (\(channelCount) SALIDAS DISPONIBLES)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Spacer()
                    if !store.isEditingLocked && activeDevice != nil {
                        Button("Restablecer predeterminado") {
                            Task {
                                await store.resetRoutingToDefaults()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if store.isEditingLocked {
                    Label("Desactiva «Modo en vivo» para cambiar las salidas asignadas a cada bus.", systemImage: "lock.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.accentWarning)
                }

                if let device = activeDevice, let profile = store.routingProfile {
                    VStack(spacing: 8) {
                        ForEach(BusID.allCases, id: \.self) { busID in
                            let busState = profile.state(for: busID)
                            busRoutingRow(
                                busID: busID,
                                state: busState,
                                device: device,
                                isInvalid: invalidBusIDs.contains(busID)
                            )
                        }
                    }
                } else {
                    Text("Selecciona primero una interfaz de audio para configurar sus salidas.")
                        .font(.system(size: 13))
                        .foregroundStyle(LiveTheme.textMuted)
                        .padding(.vertical, 8)
                }
            }
            .stageCard(padding: 12)

            // Tono de prueba por salida (R4)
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
                        .frame(maxWidth: 280)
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
                    }
                    HStack(spacing: 10) {
                        Text("\(device.outputChannelCount) canales de salida")
                        Text("Actual: \(TimeFormatting.sampleRate(device.nominalSampleRate))")
                        if device.supports48kHz {
                            Text("Admite 48 kHz")
                                .foregroundStyle(LiveTheme.accentPlay)
                        } else {
                            Text("No admite 48 kHz")
                                .foregroundStyle(LiveTheme.accentDanger)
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
        }
        .buttonStyle(.plain)
    }

    private enum RouteKind: String, CaseIterable, Identifiable {
        case mono
        case stereo
        case unassigned

        var id: String { rawValue }
    }

    private func busRoutingRow(
        busID: BusID,
        state: BusMixState,
        device: AudioOutputDeviceInfo,
        isInvalid: Bool
    ) -> some View {
        let channelCount = max(1, device.outputChannelCount)
        let currentKind: RouteKind = {
            switch state.outputAssignment {
            case .mono: return .mono
            case .stereo: return .stereo
            case .unassigned: return .unassigned
            }
        }()

        let kindBinding = Binding<RouteKind>(
            get: { currentKind },
            set: { newKind in
                let newAssignment: OutputChannelAssignment
                switch newKind {
                case .unassigned:
                    newAssignment = .unassigned
                case .mono:
                    let ch = state.outputAssignment.referencedChannels.first.map { min(channelCount, max(1, $0)) } ?? 1
                    newAssignment = .mono(channel: ch)
                case .stereo:
                    let left = state.outputAssignment.referencedChannels.first.map { min(channelCount, max(1, $0)) } ?? 1
                    let right = min(channelCount, left + 1)
                    newAssignment = .stereo(leftChannel: left, rightChannel: right)
                }
                Task {
                    await store.setBusOutput(newAssignment, for: busID)
                }
            }
        )

        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                if isInvalid {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(LiveTheme.accentDanger)
                }
                Text(busID.displayNameES)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isInvalid ? LiveTheme.accentDanger : LiveTheme.textPrimary)
            }
            .frame(width: 190, alignment: .leading)

            Picker("", selection: kindBinding) {
                Text("Mono").tag(RouteKind.mono)
                Text("Estéreo").tag(RouteKind.stereo)
                Text("Sin asignar").tag(RouteKind.unassigned)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 210)
            .disabled(store.isEditingLocked)

            Spacer()

            switch state.outputAssignment {
            case .unassigned:
                Text("Sin salida")
                    .font(.system(size: 12))
                    .foregroundStyle(LiveTheme.textMuted)

            case .mono(let ch):
                let monoBinding = Binding<Int>(
                    get: { ch },
                    set: { nextCh in
                        Task {
                            await store.setBusOutput(.mono(channel: nextCh), for: busID)
                        }
                    }
                )
                Picker("Canal", selection: monoBinding) {
                    if ch > channelCount {
                        Text("Salida \(ch) (no disponible)").tag(ch)
                    }
                    ForEach(1...channelCount, id: \.self) { idx in
                        Text(channelOptionLabel(idx, device: device)).tag(idx)
                    }
                }
                .labelsHidden()
                .frame(width: 220)
                .disabled(store.isEditingLocked)

            case .stereo(let left, let right):
                let leftBinding = Binding<Int>(
                    get: { left },
                    set: { nextLeft in
                        Task {
                            await store.setBusOutput(.stereo(leftChannel: nextLeft, rightChannel: right), for: busID)
                        }
                    }
                )
                let rightBinding = Binding<Int>(
                    get: { right },
                    set: { nextRight in
                        Task {
                            await store.setBusOutput(.stereo(leftChannel: left, rightChannel: nextRight), for: busID)
                        }
                    }
                )
                HStack(spacing: 6) {
                    Text("I:")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Picker("Izquierdo", selection: leftBinding) {
                        if left > channelCount {
                            Text("Sal. \(left) (N/D)").tag(left)
                        }
                        ForEach(1...channelCount, id: \.self) { idx in
                            Text(channelOptionLabel(idx, device: device)).tag(idx)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 130)
                    .disabled(store.isEditingLocked)

                    Text("D:")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Picker("Derecho", selection: rightBinding) {
                        if right > channelCount {
                            Text("Sal. \(right) (N/D)").tag(right)
                        }
                        ForEach(1...channelCount, id: \.self) { idx in
                            Text(channelOptionLabel(idx, device: device)).tag(idx)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 130)
                    .disabled(store.isEditingLocked)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func channelOptionLabel(_ channel: Int, device: AudioOutputDeviceInfo) -> String {
        let name = device.displayName(forChannel: channel)
        if name == "Salida \(channel)" {
            return name
        }
        return "\(channel) · \(name)"
    }
}
