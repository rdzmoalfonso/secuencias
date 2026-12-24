import SequenceCore
import SwiftUI

/// Mezclador en vivo con pestañas de Buses (R4) y Pistas de la canción actual (R4 / R5).
public struct LiveMixerView: View {
    public enum MixerTab: String, CaseIterable, Identifiable {
        case buses
        case tracks

        public var id: String { rawValue }
    }

    @Bindable var store: AppSessionStore
    @State private var selectedTab: MixerTab = .buses

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker("", selection: $selectedTab) {
                    Text("Buses (6)").tag(MixerTab.buses)
                    Text("Pistas (\(displayedTracks.count))").tag(MixerTab.tracks)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)

                Spacer()

                if store.isLiveModeActive {
                    Label("Ruteo y categorías bloqueados en Modo en vivo", systemImage: "lock.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(LiveTheme.textSecondary)
                }

                Button {
                    store.isRoutingSheetPresented = true
                } label: {
                    Label("Salidas y tono de prueba", systemImage: "slider.horizontal.3")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.bordered)
            }

            if selectedTab == .buses {
                busesGrid
            } else {
                tracksList
            }
        }
        .stageCard(padding: 14)
    }

    // MARK: - Vista de Buses

    private var busesGrid: some View {
        let invalidBusIDs = Set(store.snapshot.routingValidation?.invalidRoutes.map(\.busID) ?? [])
        let device = store.snapshot.activeDevice

        return HStack(spacing: 10) {
            ForEach(BusID.allCases, id: \.self) { busID in
                let busState = busMixState(for: busID)
                let isInvalid = invalidBusIDs.contains(busID)
                busStrip(busID: busID, state: busState, isInvalidRoute: isInvalid, device: device)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func busMixState(for busID: BusID) -> BusMixState {
        if let profile = store.routingProfile {
            return profile.state(for: busID)
        }
        let channels = store.snapshot.activeDevice?.outputChannelCount ?? 10
        return BusMixState(
            busID: busID,
            outputAssignment: DefaultRoutingFactory.defaultAssignment(for: busID, outputChannelCount: channels)
        )
    }

    private func busStrip(
        busID: BusID,
        state: BusMixState,
        isInvalidRoute: Bool,
        device: AudioOutputDeviceInfo?
    ) -> some View {
        let isCueBus = (busID == .click || busID == .guide)
        let accent: Color = isCueBus ? LiveTheme.accentCue : LiveTheme.accentPlay
        let sliderBinding = Binding<Double>(
            get: { Double(state.volume) },
            set: { newVal in
                store.setBusVolume(Float(newVal), for: busID)
            }
        )

        return VStack(spacing: 8) {
            VStack(spacing: 4) {
                Text(shortBusTitle(busID))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(isCueBus ? LiveTheme.accentCue : LiveTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(minHeight: 30)

                // Etiqueta de salida asignada
                Button {
                    store.isRoutingSheetPresented = true
                } label: {
                    HStack(spacing: 3) {
                        if isInvalidRoute {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                        }
                        Text(compactOutputLabel(state.outputAssignment, device: device))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isInvalidRoute ? LiveTheme.accentDanger.opacity(0.24) : LiveTheme.canvasBackground)
                    )
                    .foregroundStyle(isInvalidRoute ? LiveTheme.accentDanger : LiveTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .help(state.outputAssignment.displayNameES)
            }

            // Nivel actual y botón rápido a 0 dB
            Button {
                Task {
                    await store.setBusVolumeImmediately(MixerGainBounds.unity, for: busID)
                }
            } label: {
                Text(TimeFormatting.decibels(forLinearGain: state.volume))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(state.isMuted ? LiveTheme.textMuted : LiveTheme.textPrimary)
            }
            .buttonStyle(.plain)
            .help("Restablecer bus a 0.0 dB")

            // Control de volumen amplio y claro
            Slider(value: sliderBinding, in: Double(MixerGainBounds.minimum)...Double(MixerGainBounds.maximum))
                .tint(state.isMuted ? LiveTheme.textMuted : accent)
                .accessibilityLabel("Volumen de \(busID.displayNameES)")

            Text(TimeFormatting.percentage(forLinearGain: state.volume))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(LiveTheme.textMuted)

            // Botón grande MUTE
            Button {
                Task {
                    await store.setBusMuted(!state.isMuted, for: busID)
                }
            } label: {
                Text(state.isMuted ? "SILENCIADO" : "MUTE")
                    .font(.system(size: 11, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(state.isMuted ? LiveTheme.accentDanger : LiveTheme.canvasBackground)
                    )
                    .foregroundStyle(state.isMuted ? Color.white : LiveTheme.textSecondary)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(state.isMuted ? LiveTheme.accentDanger : LiveTheme.borderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LiveTheme.elevatedSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isInvalidRoute ? LiveTheme.accentDanger : (isCueBus ? LiveTheme.accentCue.opacity(0.28) : LiveTheme.borderSubtle),
                    lineWidth: isInvalidRoute ? 1.5 : 1
                )
        )
    }

    // MARK: - Vista de Pistas

    private var displayedTracks: [Track] {
        if !store.activeTracks.isEmpty {
            return store.activeTracks
        }
        return store.currentSong?.tracks ?? []
    }

    private var tracksList: some View {
        let tracks = displayedTracks
        let anySolo = tracks.contains { $0.isSolo }

        return Group {
            if tracks.isEmpty {
                VStack(spacing: 6) {
                    Text("No hay pistas cargadas")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LiveTheme.textSecondary)
                    Text("Selecciona una canción en el setlist para mezclar sus pistas.")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textMuted)
                }
                .frame(maxWidth: .infinity, minHeight: 140)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(tracks) { track in
                            trackRow(track: track, anySolo: anySolo)
                        }
                    }
                }
                .frame(minHeight: 150, maxHeight: 240)
            }
        }
    }

    private func trackRow(track: Track, anySolo: Bool) -> some View {
        let isCue = track.category.isCueSignal || track.busID == .click || track.busID == .guide
        let isSilencedByOtherSolo = anySolo && !track.isSolo
        let hasDiskError = store.failedTrackNames.contains(track.name)
        let sliderBinding = Binding<Double>(
            get: { Double(track.volume) },
            set: { newVal in
                store.setTrackVolume(Float(newVal), trackID: track.id)
            }
        )

        return HStack(spacing: 10) {
            // Indicador lateral de señal (cue vs musical)
            RoundedRectangle(cornerRadius: 2)
                .fill(hasDiskError ? LiveTheme.accentDanger : (isCue ? LiveTheme.accentCue : LiveTheme.accentPlay))
                .frame(width: 4, height: 32)

            // Nombre y detalles
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(track.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isSilencedByOtherSolo || track.isMuted ? LiveTheme.textMuted : LiveTheme.textPrimary)
                        .lineLimit(1)

                    if hasDiskError {
                        Text("ERROR DE LECTURA")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(LiveTheme.accentDanger))
                            .foregroundStyle(.white)
                    }
                }

                HStack(spacing: 6) {
                    Text(track.channelCount == 1 ? "Mono" : "Estéreo")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(LiveTheme.textMuted)

                    if isCue {
                        Text("Continúa en fade")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(LiveTheme.accentCue)
                    }
                }
            }
            .frame(minWidth: 140, maxWidth: 200, alignment: .leading)

            // Selector o etiqueta de categoría
            if store.isEditingLocked {
                Text(track.category.displayNameES)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(LiveTheme.textSecondary)
                    .frame(width: 92, alignment: .leading)
            } else if let songID = store.currentSong?.id {
                Menu {
                    ForEach(TrackCategory.allCases, id: \.self) { category in
                        Button(category.displayNameES) {
                            Task {
                                await store.updateTrackCategory(
                                    songID: songID,
                                    trackID: track.id,
                                    category: category,
                                    updateBusToDefault: true
                                )
                            }
                        }
                    }
                } label: {
                    Text(track.category.displayNameES)
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 92, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
            }

            // Selector o etiqueta de bus
            if store.isEditingLocked {
                Text(shortBusTitle(track.busID))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(LiveTheme.textSecondary)
                    .frame(width: 120, alignment: .leading)
            } else {
                Menu {
                    ForEach(BusID.allCases, id: \.self) { busID in
                        Button(busID.displayNameES) {
                            Task {
                                await store.setTrackBus(busID, trackID: track.id)
                            }
                        }
                    }
                } label: {
                    Text(shortBusTitle(track.busID))
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 120, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
            }

            // Fader de pista
            Slider(value: sliderBinding, in: Double(MixerGainBounds.minimum)...Double(MixerGainBounds.maximum))
                .tint(track.isMuted || isSilencedByOtherSolo ? LiveTheme.textMuted : (isCue ? LiveTheme.accentCue : LiveTheme.accentPlay))

            Button {
                store.setTrackVolume(MixerGainBounds.unity, trackID: track.id)
            } label: {
                Text(TimeFormatting.decibels(forLinearGain: track.volume))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .frame(width: 58, alignment: .trailing)
                    .foregroundStyle(LiveTheme.textSecondary)
            }
            .buttonStyle(.plain)
            .help("Restablecer pista a 0.0 dB")

            // Mute y Solo
            HStack(spacing: 6) {
                Button {
                    Task {
                        await store.setTrackMuted(!track.isMuted, trackID: track.id)
                    }
                } label: {
                    Text("M")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 30, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(track.isMuted ? LiveTheme.accentDanger : LiveTheme.canvasBackground)
                        )
                        .foregroundStyle(track.isMuted ? .white : LiveTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Silenciar pista (Mute)")

                Button {
                    Task {
                        await store.setTrackSolo(!track.isSolo, trackID: track.id)
                    }
                } label: {
                    Text("S")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 30, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(track.isSolo ? LiveTheme.accentWarning : LiveTheme.canvasBackground)
                        )
                        .foregroundStyle(track.isSolo ? .black : LiveTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Escuchar pista en Solo")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LiveTheme.elevatedSurface)
        )
    }

    private func shortBusTitle(_ busID: BusID) -> String {
        switch busID {
        case .click: return "Click"
        case .guide: return "Guía"
        case .drumsAndPercussion: return "Batería y perc."
        case .bassAndLoops: return "Bajo y loops"
        case .keysPadsAndGuitars: return "Teclas, pads y guit."
        case .vocalsEffectsAndOther: return "Voces y efectos"
        }
    }

    private func compactOutputLabel(_ assignment: OutputChannelAssignment, device: AudioOutputDeviceInfo?) -> String {
        switch assignment {
        case .mono(let ch):
            return "Sal. \(ch)"
        case .stereo(let left, let right):
            return "Sal. \(left)–\(right)"
        case .unassigned:
            return "Sin salida"
        }
    }
}
