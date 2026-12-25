import AppKit
import SequenceCore
import SwiftUI

/// Clave de preferencia para leer en pruebas el marco real de la tira MAESTRO dentro del contenido de la ventana.
public struct MasterStripFramePreferenceKey: PreferenceKey {
    public static let coordinateSpaceName = "SecuenciasMainLiveContent"
    public static let defaultValue: CGRect = .zero
    public static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

/// Consola vertical por instrumento a todo el ancho de la ventana (Entrega 3B: puntos A, D, E).
/// - Un canal vertical por pista + fader maestro al final de la fila, perfectamente alineados.
/// - En una ventana de 1440 pt caben 16 pistas + maestro sin desplazamiento horizontal;
///   si hay más pistas o la ventana es más angosta, se desplaza horizontalmente solo la consola.
/// - Medidores aislados en `ConsoleMeterStore` a <= 30 fps para no redibujar toda la ventana.
/// - Fader vertical con arrastre relativo (mínimo 2 pt), Mayúsculas para ajuste fino y doble clic directo a 0 dB.
public struct LiveMixerView: View {
    @Bindable var store: AppSessionStore
    let metrics: LiveLayoutMetrics
    @State private var meterStore = ConsoleMeterStore()

    private static let trackStripWidth: CGFloat = 75
    private static let masterStripWidth: CGFloat = 86
    private static let stripSpacing: CGFloat = 5

    public init(store: AppSessionStore, metrics: LiveLayoutMetrics = .minimumCompact()) {
        self.store = store
        self.metrics = metrics
    }

    private var displayedTracks: [Track] {
        store.consoleTracksIncludingCues
    }

    public var body: some View {
        let tracks = displayedTracks
        let anySolo = tracks.contains { $0.isSolo }
        let device = store.engineState.activeDevice
        let invalidTrackIDs = Set(store.engineState.routingValidation?.invalidTracks.map(\.trackID) ?? [])

        VStack(spacing: metrics.consoleHeaderSpacing) {
            consoleHeader(tracks: tracks, device: device)

            if tracks.isEmpty {
                HStack(spacing: 12) {
                    VStack(spacing: 6) {
                        Text("No hay pistas cargadas")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(LiveTheme.textSecondary)
                        Text("Selecciona una canción en el setlist para mezclar sus instrumentos y asignar sus salidas.")
                            .font(.system(size: 12))
                            .foregroundStyle(LiveTheme.textMuted)
                    }
                    .frame(maxWidth: .infinity)

                    masterChannelStrip(device: device)
                }
            } else {
                HStack(alignment: .top, spacing: Self.stripSpacing) {
                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(alignment: .top, spacing: Self.stripSpacing) {
                            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                                TrackChannelStripView(
                                    store: store,
                                    meterStore: meterStore,
                                    metrics: metrics,
                                    track: track,
                                    trackIndex: index,
                                    anySolo: anySolo,
                                    device: device,
                                    assignment: store.outputAssignment(for: track),
                                    isInvalidRoute: invalidTrackIDs.contains(track.id),
                                    isSelected: store.selectedTrackIDs.contains(track.id),
                                    hasDiskError: store.failedTrackNames.contains(track.name),
                                    stripWidth: Self.trackStripWidth
                                )
                            }
                        }
                        .padding(.bottom, 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                    // Fader maestro fijo a la derecha fuera del ScrollView horizontal: siempre visible en vivo.
                    masterChannelStrip(device: device)
                        .padding(.leading, Self.stripSpacing + 1)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(LiveTheme.borderStrong)
                                .frame(width: 1)
                                .padding(.vertical, 6)
                        }
                }
            }
        }
        .stageCard(padding: metrics.consoleCardPadding)
        .onAppear {
            meterStore.start(with: store.engineController)
        }
        .onDisappear {
            meterStore.stop()
        }
        .sheet(
            isPresented: Binding(
                get: { store.pendingTemplateConflicts != nil },
                set: { if !$0 { store.pendingTemplateConflicts = nil } }
            )
        ) {
            if let conflicts = store.pendingTemplateConflicts {
                TemplateConflictResolutionSheet(
                    store: store,
                    conflicts: conflicts,
                    device: store.engineState.activeDevice
                )
            }
        }
    }

    // MARK: - Encabezado de consola + barra de selección múltiple (A3) y plantilla (A6)

    private func consoleHeader(tracks: [Track], device: AudioOutputDeviceInfo?) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text("CONSOLA")
                    .font(.system(size: 10.5, weight: .black))
                    .foregroundStyle(LiveTheme.textMuted)
                Text("\(tracks.count) \(tracks.count == 1 ? "pista" : "pistas")")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(LiveTheme.textSecondary)
            }

            if !store.isLiveModeActive && !store.selectedTrackIDs.isEmpty {
                batchSelectionBar(device: device)
            }

            Spacer()

            if store.isLiveModeActive {
                Label(
                    "Modo en vivo: faders, maestro, M y S activos • GAIN, salidas y tipo bloqueados",
                    systemImage: "lock.fill"
                )
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(LiveTheme.textSecondary)
                .lineLimit(1)
            } else if store.currentSong != nil && device != nil {
                Button {
                    store.requestSaveDeviceTemplateFromCurrentSong()
                } label: {
                    Label("Usar estas salidas para canciones nuevas", systemImage: "square.and.arrow.down.on.square")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Guarda la salida de cada tipo de instrumento como plantilla para canciones nuevas en esta interfaz. No cambia canciones que ya tienen rutas.")
            }

            Button {
                store.isRoutingSheetPresented = true
            } label: {
                Label("Salidas y tono", systemImage: "slider.horizontal.3")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Abrir panel de salidas de audio y tono de prueba")
        }
    }

    private func batchSelectionBar(device: AudioOutputDeviceInfo?) -> some View {
        let count = store.selectedTrackIDs.count
        let selectedIDs = Array(store.selectedTrackIDs)
        let options = OutputChannelAssignment.availableOptions(for: device?.outputChannelCount ?? 0)

        return HStack(spacing: 6) {
            Text("\(count) \(count == 1 ? "seleccionada" : "seleccionadas")")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(LiveTheme.accentCue)

            Menu {
                if !options.stereoPairs.isEmpty {
                    Section("Pares estéreo") {
                        ForEach(options.stereoPairs, id: \.self) { assignment in
                            Button(assignment.formattedLabel(for: device)) {
                                Task {
                                    await store.setTrackOutputs(assignment, forTrackIDs: selectedIDs)
                                }
                            }
                        }
                    }
                }
                if !options.monoChannels.isEmpty {
                    Section("Salidas mono") {
                        ForEach(options.monoChannels, id: \.self) { assignment in
                            Button(assignment.formattedLabel(for: device)) {
                                Task {
                                    await store.setTrackOutputs(assignment, forTrackIDs: selectedIDs)
                                }
                            }
                        }
                    }
                }
                Divider()
                Button("Sin salida") {
                    Task {
                        await store.setTrackOutputs(.unassigned, forTrackIDs: selectedIDs)
                    }
                }
            } label: {
                Label("Asignar salida a selección", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 10.5, weight: .bold))
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .accessibilityLabel("Asignar la misma salida a las \(count) pistas seleccionadas")

            Button("Limpiar") {
                store.clearTrackSelection()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(LiveTheme.textSecondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LiveTheme.accentCue.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(LiveTheme.accentCue.opacity(0.45), lineWidth: 1)
        )
    }

    // MARK: - Canal Maestro vertical al final de la fila (E5)

    private func masterChannelStrip(device: AudioOutputDeviceInfo?) -> some View {
        MasterChannelStripView(
            store: store,
            meterStore: meterStore,
            metrics: metrics,
            device: device,
            stripWidth: Self.masterStripWidth
        )
    }
}

// MARK: - Canal vertical individual de pista (E2, E3, E9, D)

struct TrackChannelStripView: View {
    @Bindable var store: AppSessionStore
    let meterStore: ConsoleMeterStore
    let metrics: LiveLayoutMetrics
    let track: Track
    let trackIndex: Int
    let anySolo: Bool
    let device: AudioOutputDeviceInfo?
    let assignment: OutputChannelAssignment
    let isInvalidRoute: Bool
    let isSelected: Bool
    let hasDiskError: Bool
    let stripWidth: CGFloat

    @State private var isDraggingFader = false
    @State private var isDraggingGain = false
    @State private var showLiveModeOutputPopover = false
    @State private var showLiveModeGainPopover = false
    @State private var showLiveModeCategoryPopover = false

    private var isCueChannel: Bool {
        guard let songID = store.currentSong?.id else { return false }
        return CueTrackSupport.isCueTrack(track, songID: songID)
    }

    private var categoryColor: Color {
        if isCueChannel {
            return LiveTheme.accentCue
        }
        return LiveTheme.categoryColor(for: track.category)
    }

    private var isSilencedByOtherSolo: Bool {
        anySolo && !track.isSolo
    }

    var body: some View {
        VStack(spacing: metrics.stripSpacing) {
            // 1) Selección múltiple (A3) + Perilla GAIN (-12 a +12 dB, altura exacta compartida con Maestro)
            VStack(spacing: 2) {
                HStack(spacing: 2) {
                    if !store.isLiveModeActive {
                        Button {
                            store.toggleTrackSelection(track.id)
                        } label: {
                            Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(isSelected ? LiveTheme.accentCue : LiveTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                        .help("Seleccionar pista para asignar salida a varias a la vez")
                        .accessibilityLabel("Seleccionar \(track.name)")
                    }
                    Spacer(minLength: 0)
                    Text("GAIN")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Spacer(minLength: 0)
                    if store.isLiveModeActive {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(LiveTheme.textMuted)
                    }
                }
                .padding(.horizontal, 2)

                gainKnobControl
            }
            .frame(height: metrics.stripHeaderHeight, alignment: .center)

            // 2) Fader vertical (-∞ a +6 dB) + Escala + Medidor post-fader alineados en la misma función de posición
            HStack(alignment: .top, spacing: 3) {
                VerticalConsoleFader(
                    linearValue: track.volume,
                    accentColor: (track.isMuted || isSilencedByOtherSolo) ? LiveTheme.textMuted : categoryColor,
                    isDragging: $isDraggingFader,
                    accessibilityLabel: "Fader de \(track.name)",
                    onChange: { newLinear in
                        store.setTrackVolume(newLinear, trackID: track.id)
                    },
                    onResetToUnity: {
                        store.setTrackVolume(MixerGainBounds.unity, trackID: track.id)
                    }
                )
                .frame(width: 28, height: metrics.faderHeight)

                FaderScaleColumn(height: metrics.faderHeight)
                    .frame(width: 18, height: metrics.faderHeight)

                IsolatedTrackMeterBar(
                    meterStore: meterStore,
                    trackIndex: trackIndex,
                    trackName: track.name,
                    height: metrics.faderHeight
                )
                .frame(width: 12, height: metrics.faderHeight)
            }
            .frame(height: metrics.faderHeight)

            // Valor en dB del fader (siempre legible y resaltado al moverlo, E3)
            Text(TimeFormatting.decibels(forLinearGain: track.volume))
                .font(.system(size: 9, weight: isDraggingFader ? .bold : .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(isDraggingFader ? LiveTheme.accentCue : (track.isMuted ? LiveTheme.textMuted : LiveTheme.textSecondary))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(height: metrics.dbLabelHeight)

            // 3) Botones M y S (activos en Modo en vivo, E9)
            HStack(spacing: 4) {
                Button {
                    Task { await store.setTrackMuted(!track.isMuted, trackID: track.id) }
                } label: {
                    Text("M")
                        .font(.system(size: 10, weight: .black))
                        .frame(maxWidth: .infinity, minHeight: metrics.msButtonHeight, maxHeight: metrics.msButtonHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(track.isMuted ? LiveTheme.accentDanger : LiveTheme.canvasBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(track.isMuted ? LiveTheme.accentDanger : LiveTheme.borderSubtle, lineWidth: 1)
                        )
                        .foregroundStyle(track.isMuted ? .white : LiveTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Silenciar \(track.name) (Mute)")
                .accessibilityLabel("Silenciar \(track.name)")
                .accessibilityValue(track.isMuted ? "Activado" : "Desactivado")

                Button {
                    Task { await store.setTrackSolo(!track.isSolo, trackID: track.id) }
                } label: {
                    Text("S")
                        .font(.system(size: 10, weight: .black))
                        .frame(maxWidth: .infinity, minHeight: metrics.msButtonHeight, maxHeight: metrics.msButtonHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(track.isSolo ? LiveTheme.accentWarning : LiveTheme.canvasBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(track.isSolo ? LiveTheme.accentWarning : LiveTheme.borderSubtle, lineWidth: 1)
                        )
                        .foregroundStyle(track.isSolo ? .black : LiveTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Escuchar \(track.name) en Solo")
                .accessibilityLabel("Solo de \(track.name)")
                .accessibilityValue(track.isSolo ? "Activado" : "Desactivado")
            }
            .frame(height: metrics.msButtonHeight)

            // 4) Selector de salida en la propia pista (botón con fondo, borde y todo el ancho, Punto 5)
            outputSelectorControl
                .frame(height: metrics.outputButtonHeight)

            // 5) Nombre del instrumento abajo + selector de tipo con fondo y borde sobre color de categoría
            instrumentFooter
                .frame(height: metrics.footerHeight)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, metrics.stripVerticalPadding)
        .frame(width: stripWidth)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? LiveTheme.accentCue.opacity(0.12) : LiveTheme.elevatedSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    hasDiskError ? LiveTheme.accentDanger :
                        (isInvalidRoute ? LiveTheme.accentDanger.opacity(0.85) :
                            (isSelected ? LiveTheme.accentCue : LiveTheme.borderSubtle)),
                    lineWidth: (isSelected || isInvalidRoute || hasDiskError) ? 1.5 : 1
                )
        )
    }

    // MARK: - Perilla GAIN

    private var gainKnobControl: some View {
        VStack(spacing: 1) {
            if store.isLiveModeActive {
                Button {
                    showLiveModeGainPopover = true
                } label: {
                    RotaryGainKnobVisual(gainDB: track.gainDB, isLocked: true, isDragging: false)
                        .frame(width: metrics.gainKnobSize, height: metrics.gainKnobSize)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showLiveModeGainPopover) {
                    Text("GAIN bloqueado en Modo en vivo.\nDesactiva «Modo en vivo» para ajustar la ganancia previa.")
                        .font(.system(size: 12))
                        .padding(10)
                        .frame(width: 230)
                }
                .help("GAIN bloqueado en Modo en vivo")
                .accessibilityLabel("Ganancia de \(track.name) bloqueada en Modo en vivo")
                .accessibilityValue(TimeFormatting.decibels(fromDB: track.gainDB))
            } else {
                RotaryGainKnob(
                    gainDB: track.gainDB,
                    isDragging: $isDraggingGain,
                    accessibilityLabel: "Ganancia de \(track.name)",
                    onChange: { newDB in
                        store.setTrackGainDB(newDB, trackID: track.id)
                    },
                    onResetToZero: {
                        store.setTrackGainDB(MixerGainBounds.defaultGainDB, trackID: track.id)
                    }
                )
                .frame(width: metrics.gainKnobSize, height: metrics.gainKnobSize)
            }

            Text(TimeFormatting.decibels(fromDB: track.gainDB))
                .font(.system(size: 8.5, weight: isDraggingGain ? .bold : .regular, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(isDraggingGain ? LiveTheme.accentCue : (abs(track.gainDB) > 0.05 ? LiveTheme.accentWarning : LiveTheme.textMuted))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    // MARK: - Selector de salida (Punto 5: fondo, borde y todo el ancho aplicados fuera de Menu)

    private var outputSelectorControl: some View {
        let labelText = assignment.formattedLabel(for: device)
        let options = OutputChannelAssignment.availableOptions(for: device?.outputChannelCount ?? 0)
        let fillColor = isInvalidRoute
            ? LiveTheme.accentDanger.opacity(0.24)
            : (store.isLiveModeActive ? LiveTheme.canvasBackground.opacity(0.75) : LiveTheme.canvasBackground)
        let borderColor = isInvalidRoute
            ? LiveTheme.accentDanger
            : (store.isLiveModeActive ? LiveTheme.borderSubtle : LiveTheme.accentCue.opacity(0.65))
        let foregroundColor = isInvalidRoute
            ? LiveTheme.accentDanger
            : (store.isLiveModeActive ? LiveTheme.textSecondary : LiveTheme.textPrimary)

        return Group {
            if store.isLiveModeActive {
                Button {
                    showLiveModeOutputPopover = true
                } label: {
                    outputPillContent(text: labelText, isLocked: true)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 1)
                )
                .foregroundStyle(foregroundColor)
                .popover(isPresented: $showLiveModeOutputPopover) {
                    Text("Salida bloqueada en Modo en vivo.\nDesactiva «Modo en vivo» para cambiar la ruta de «\(track.name)».")
                        .font(.system(size: 12))
                        .padding(10)
                        .frame(width: 240)
                }
                .help("Salida bloqueada en Modo en vivo: \(labelText)")
                .accessibilityLabel("Salida de \(track.name) bloqueada en Modo en vivo: \(labelText)")
            } else {
                Menu {
                    if !options.stereoPairs.isEmpty {
                        Section("Pares estéreo") {
                            ForEach(options.stereoPairs, id: \.self) { opt in
                                Button {
                                    Task { await store.setTrackOutput(opt, for: track.id) }
                                } label: {
                                    if opt == assignment {
                                        Label(opt.formattedLabel(for: device), systemImage: "checkmark")
                                    } else {
                                        Text(opt.formattedLabel(for: device))
                                    }
                                }
                            }
                        }
                    }

                    if !options.monoChannels.isEmpty {
                        Section("Salidas mono") {
                            ForEach(options.monoChannels, id: \.self) { opt in
                                Button {
                                    Task { await store.setTrackOutput(opt, for: track.id) }
                                } label: {
                                    if opt == assignment {
                                        Label(opt.formattedLabel(for: device), systemImage: "checkmark")
                                    } else {
                                        Text(opt.formattedLabel(for: device))
                                    }
                                }
                            }
                        }
                    }

                    Divider()

                    Button {
                        Task { await store.setTrackOutput(.unassigned, for: track.id) }
                    } label: {
                        if assignment == .unassigned {
                            Label("Sin salida", systemImage: "checkmark")
                        } else {
                            Text("Sin salida")
                        }
                    }
                } label: {
                    outputPillContent(text: labelText, isLocked: false)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 1)
                )
                .foregroundStyle(foregroundColor)
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .help(
                    isInvalidRoute
                        ? "La salida «\(labelText)» no existe en esta interfaz; la pista queda en silencio. Pulsa para elegir otra salida."
                        : "Salida de \(track.name): \(labelText). Pulsa para cambiar."
                )
                .accessibilityLabel("Salida de \(track.name)")
                .accessibilityValue(labelText)
            }
        }
    }

    private func outputPillContent(text: String, isLocked: Bool) -> some View {
        HStack(spacing: 2) {
            if isInvalidRoute {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 8.5))
                    .foregroundStyle(LiveTheme.accentDanger)
            } else if isLocked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(LiveTheme.textMuted)
            }
            Text(text)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if !isLocked {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(isInvalidRoute ? LiveTheme.accentDanger : LiveTheme.accentCue)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Pie con nombre y tipo sobre color de instrumento (Punto 5: tipo también con botón visible)

    private var instrumentFooter: some View {
        VStack(spacing: 2) {
            Text(track.name)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)

            if isCueChannel {
                Text("Guía • Indic.")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1.5)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.black.opacity(0.24))
                    )
                    .help("Canal de Indicaciones: cuenta como Guía y sigue sonando durante el fade musical")
            } else if store.isLiveModeActive {
                Button {
                    showLiveModeCategoryPopover = true
                } label: {
                    Text(track.category.displayNameES)
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 3)
                .padding(.vertical, 1.5)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.black.opacity(0.18))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                )
                .popover(isPresented: $showLiveModeCategoryPopover) {
                    Text("Tipo de instrumento bloqueado en Modo en vivo.\nDesactiva «Modo en vivo» para corregirlo.")
                        .font(.system(size: 12))
                        .padding(10)
                        .frame(width: 230)
                }
            } else if let songID = store.currentSong?.id {
                Menu {
                    ForEach(TrackCategory.allCases, id: \.self) { cat in
                        Button {
                            Task {
                                await store.updateTrackCategory(songID: songID, trackID: track.id, category: cat)
                            }
                        } label: {
                            if cat == track.category {
                                Label(cat.displayNameES, systemImage: "checkmark")
                            } else {
                                Text(cat.displayNameES)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text(track.category.displayNameES)
                            .font(.system(size: 7.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 6.5, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .padding(.horizontal, 3)
                .padding(.vertical, 1.5)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.black.opacity(0.28))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75)
                )
                .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .help("Cambiar tipo de instrumento (no modifica la salida asignada)")
                .accessibilityLabel("Tipo de instrumento de \(track.name): \(track.category.displayNameES)")
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    hasDiskError
                        ? LiveTheme.accentDanger.opacity(0.85)
                        : categoryColor.opacity(isSilencedByOtherSolo || track.isMuted ? 0.35 : 0.78)
                )
        )
    }
}

// MARK: - Canal vertical del Maestro (E5, alineado píxel a píxel con los canales de pista)

struct MasterChannelStripView: View {
    @Bindable var store: AppSessionStore
    let meterStore: ConsoleMeterStore
    let metrics: LiveLayoutMetrics
    let device: AudioOutputDeviceInfo?
    let stripWidth: CGFloat

    @State private var isDraggingMaster = false

    var body: some View {
        VStack(spacing: metrics.stripSpacing) {
            // 1) Encabezado de altura exactamente igual al bloque GAIN de las pistas
            VStack(spacing: 2) {
                Text("MAESTRO")
                    .font(.system(size: 8.5, weight: .black))
                    .foregroundStyle(LiveTheme.accentPlay)
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(LiveTheme.accentPlay)
                Text("Todas")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(LiveTheme.textMuted)
            }
            .frame(height: metrics.stripHeaderHeight, alignment: .center)

            // 2) Fader maestro + Escala + Medidor (exactamente alineados con los faders de pista)
            HStack(alignment: .top, spacing: 4) {
                VerticalConsoleFader(
                    linearValue: store.masterVolume,
                    accentColor: LiveTheme.accentPlay,
                    isDragging: $isDraggingMaster,
                    accessibilityLabel: "Fader maestro",
                    onChange: { newLinear in
                        store.setMasterVolume(newLinear)
                    },
                    onResetToUnity: {
                        Task { await store.setMasterVolumeImmediately(MixerGainBounds.unity) }
                    }
                )
                .frame(width: 30, height: metrics.faderHeight)

                FaderScaleColumn(height: metrics.faderHeight)
                    .frame(width: 18, height: metrics.faderHeight)

                IsolatedMasterMeterBar(
                    meterStore: meterStore,
                    height: metrics.faderHeight
                )
                .frame(width: 14, height: metrics.faderHeight)
            }
            .frame(height: metrics.faderHeight)

            // 3) Lectura dB (misma altura que pistas)
            Text(TimeFormatting.decibels(forLinearGain: store.masterVolume))
                .font(.system(size: 9.5, weight: isDraggingMaster ? .bold : .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(isDraggingMaster ? LiveTheme.accentCue : LiveTheme.textPrimary)
                .lineLimit(1)
                .frame(height: metrics.dbLabelHeight)

            // 4) Botón rápido 0 dB (misma altura que M/S)
            Button {
                Task { await store.setMasterVolumeImmediately(MixerGainBounds.unity) }
            } label: {
                Text("0 dB")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .frame(maxWidth: .infinity, minHeight: metrics.msButtonHeight, maxHeight: metrics.msButtonHeight)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(LiveTheme.canvasBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                    )
                    .foregroundStyle(LiveTheme.textSecondary)
            }
            .buttonStyle(.plain)
            .frame(height: metrics.msButtonHeight)
            .help("Restablecer el fader maestro a 0.0 dB (también con doble clic en el fader)")
            .accessibilityLabel("Restablecer fader maestro a 0 decibelios")

            // 5) Etiqueta de dispositivo (misma altura que selector de salida)
            Text(device?.name ?? "Sin interfaz")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(LiveTheme.textMuted)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, minHeight: metrics.outputButtonHeight, maxHeight: metrics.outputButtonHeight)

            // 6) Base destacada del maestro (misma altura que pie de instrumento)
            VStack(spacing: 1) {
                Text("MAESTRO")
                    .font(.system(size: 9.5, weight: .black))
                    .foregroundStyle(.black)
                Text("Todas las salidas")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.75))
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: metrics.footerHeight, maxHeight: metrics.footerHeight)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(LiveTheme.accentPlay)
            )
        }
        .padding(.horizontal, 6)
        .padding(.vertical, metrics.stripVerticalPadding)
        .frame(width: stripWidth)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(LiveTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(LiveTheme.accentPlay.opacity(0.55), lineWidth: 1.5)
        )
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: MasterStripFramePreferenceKey.self,
                    value: proxy.frame(in: .named(MasterStripFramePreferenceKey.coordinateSpaceName))
                )
            }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("console-master-strip")
    }
}

// MARK: - Controles propios de consola (perilla GAIN, fader vertical relativo, escala y medidores alineados)

private struct RotaryGainKnobVisual: View {
    let gainDB: Float
    let isLocked: Bool
    let isDragging: Bool

    var body: some View {
        let normalized = Double((MixerGainBounds.clampGainDB(gainDB) - MixerGainBounds.minGainDB) / (MixerGainBounds.maxGainDB - MixerGainBounds.minGainDB))
        let angleDeg = -135.0 + normalized * 270.0

        ZStack {
            Circle()
                .fill(LiveTheme.canvasBackground)
                .overlay(
                    Circle()
                        .strokeBorder(
                            isDragging ? LiveTheme.accentCue : (isLocked ? LiveTheme.borderSubtle : LiveTheme.borderStrong),
                            lineWidth: isDragging ? 1.5 : 1
                        )
                )

            if abs(gainDB) > 0.1 {
                let startFrac = gainDB >= 0 ? 0.5 : normalized
                let endFrac = gainDB >= 0 ? normalized : 0.5
                Circle()
                    .trim(from: CGFloat(startFrac * 0.75), to: CGFloat(endFrac * 0.75))
                    .stroke(
                        isLocked ? LiveTheme.textMuted : (gainDB > 0 ? LiveTheme.accentWarning : LiveTheme.accentCue),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(135))
                    .padding(2)
            }

            Capsule()
                .fill(isLocked ? LiveTheme.textMuted : Color.white)
                .frame(width: 2, height: 8)
                .offset(y: -5)
                .rotationEffect(.degrees(angleDeg))
        }
        .opacity(isLocked ? 0.55 : 1.0)
    }
}

private struct RotaryGainKnob: View {
    let gainDB: Float
    @Binding var isDragging: Bool
    let accessibilityLabel: String
    let onChange: (Float) -> Void
    let onResetToZero: () -> Void

    @State private var currentDragDB: Float?
    @State private var lastTranslationY: CGFloat = 0

    var body: some View {
        RotaryGainKnobVisual(gainDB: gainDB, isLocked: false, isDragging: isDragging)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: ConsoleFaderMath.minimumDragDistance)
                    .onChanged { value in
                        let isFine = NSEvent.modifierFlags.contains(.shift)
                        let baseDB: Float
                        if let existing = currentDragDB {
                            baseDB = existing
                        } else {
                            baseDB = gainDB
                            lastTranslationY = 0
                            isDragging = true
                        }
                        let deltaY = value.translation.height - lastTranslationY
                        lastTranslationY = value.translation.height
                        let scale: Float = isFine ? Float(ConsoleFaderMath.fineAdjustmentScale) : 1.0
                        let deltaDB = Float(-deltaY / 120.0) * 24.0 * scale
                        let next = MixerGainBounds.clampGainDB(baseDB + deltaDB)
                        currentDragDB = next
                        onChange(next)
                    }
                    .onEnded { _ in
                        currentDragDB = nil
                        lastTranslationY = 0
                        isDragging = false
                    }
            )
            .highPriorityGesture(
                TapGesture(count: 2)
                    .onEnded {
                        currentDragDB = nil
                        lastTranslationY = 0
                        isDragging = false
                        onResetToZero()
                    }
            )
            .help("Arrastra arriba/abajo para ajustar GAIN (-12 a +12 dB; Mayúsculas = ajuste fino). Doble clic vuelve a 0 dB.")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(TimeFormatting.decibels(fromDB: gainDB))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    onChange(MixerGainBounds.clampGainDB(gainDB + 1.0))
                case .decrement:
                    onChange(MixerGainBounds.clampGainDB(gainDB - 1.0))
                @unknown default:
                    break
                }
            }
    }
}

private struct VerticalConsoleFader: View {
    let linearValue: Float
    let accentColor: Color
    @Binding var isDragging: Bool
    let accessibilityLabel: String
    let onChange: (Float) -> Void
    let onResetToUnity: () -> Void

    @State private var dragPosition: Double?
    @State private var lastTranslationY: CGFloat = 0

    private var capHeight: CGFloat { ConsoleFaderMath.faderCapHeight }

    var body: some View {
        GeometryReader { geo in
            let totalHeight = geo.size.height
            let usableHeight = ConsoleFaderMath.usableTravel(forHeight: totalHeight, capHeight: capHeight)
            let capCenterY = ConsoleFaderMath.yCoordinate(forLinearLevel: linearValue, totalHeight: totalHeight, capHeight: capHeight)
            let unityY = ConsoleFaderMath.yCoordinate(forDecibels: 0.0, totalHeight: totalHeight, capHeight: capHeight)
            let trackBottomY = totalHeight - capHeight * 0.5

            ZStack {
                // Carril empotrado alineado con el recorrido exacto
                Capsule()
                    .fill(LiveTheme.canvasBackground)
                    .frame(width: 6, height: max(4, usableHeight + 4))
                    .overlay(
                        Capsule()
                            .strokeBorder(LiveTheme.borderSubtle, lineWidth: 0.75)
                    )
                    .position(x: geo.size.width * 0.5, y: totalHeight * 0.5)

                // Marca sutil en 0 dB
                Rectangle()
                    .fill(LiveTheme.textSecondary.opacity(0.5))
                    .frame(width: 18, height: 1)
                    .position(x: geo.size.width * 0.5, y: unityY)

                // Relleno de nivel desde la base del recorrido hasta el centro de la tapa
                let fillHeight = max(0, trackBottomY - capCenterY)
                if fillHeight > 1 {
                    Capsule()
                        .fill(accentColor.opacity(0.65))
                        .frame(width: 4, height: fillHeight)
                        .position(x: geo.size.width * 0.5, y: trackBottomY - fillHeight * 0.5)
                }

                // Tapa del fader (diseño propio de alto contraste)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.30, green: 0.34, blue: 0.41),
                                Color(red: 0.18, green: 0.21, blue: 0.26)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 22, height: capHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(isDragging ? LiveTheme.accentCue : Color.white.opacity(0.32), lineWidth: isDragging ? 1.5 : 1)
                    )
                    .overlay(
                        Rectangle()
                            .fill(isDragging ? LiveTheme.accentCue : Color.white)
                            .frame(width: 14, height: 2)
                    )
                    .position(x: geo.size.width * 0.5, y: capCenterY)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: ConsoleFaderMath.minimumDragDistance)
                    .onChanged { value in
                        let isFine = NSEvent.modifierFlags.contains(.shift)
                        let basePos: Double
                        if let existing = dragPosition {
                            basePos = existing
                        } else {
                            basePos = MixerGainBounds.faderPosition(forLinearGain: linearValue)
                            lastTranslationY = 0
                            isDragging = true
                        }
                        let deltaY = value.translation.height - lastTranslationY
                        lastTranslationY = value.translation.height
                        let step = ConsoleFaderMath.applyRelativeStep(
                            currentPosition: basePos,
                            deltaY: deltaY,
                            usableHeight: usableHeight,
                            isFineAdjustment: isFine
                        )
                        dragPosition = step.position
                        onChange(step.linearGain)
                    }
                    .onEnded { _ in
                        dragPosition = nil
                        lastTranslationY = 0
                        isDragging = false
                    }
            )
            .highPriorityGesture(
                TapGesture(count: 2)
                    .onEnded {
                        dragPosition = nil
                        lastTranslationY = 0
                        isDragging = false
                        onResetToUnity()
                    }
            )
        }
        .help("Arrastra arriba/abajo desde cualquier punto (-∞ a +6 dB; Mayúsculas = movimiento fino). Doble clic vuelve a 0 dB.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(TimeFormatting.decibels(forLinearGain: linearValue))
        .accessibilityAdjustableAction { direction in
            let currentPos = MixerGainBounds.faderPosition(forLinearGain: linearValue)
            switch direction {
            case .increment:
                onChange(MixerGainBounds.linearGain(forFaderPosition: min(1.0, currentPos + 0.05)))
            case .decrement:
                onChange(MixerGainBounds.linearGain(forFaderPosition: max(0.0, currentPos - 0.05)))
            @unknown default:
                break
            }
        }
    }
}

private struct FaderScaleColumn: View {
    let height: CGFloat

    private let marks: [(label: String, db: Float)] = [
        ("0", 0.0),
        ("-12", -12.0),
        ("-24", -24.0),
        ("-48", -48.0)
    ]

    var body: some View {
        ZStack {
            ForEach(marks, id: \.label) { mark in
                let y = ConsoleFaderMath.yCoordinate(forDecibels: mark.db, totalHeight: height)
                Text(mark.label)
                    .font(.system(size: 7.5, weight: mark.db == 0 ? .bold : .regular, design: .monospaced))
                    .foregroundStyle(mark.db == 0 ? LiveTheme.textSecondary : LiveTheme.textMuted)
                    .position(x: 9, y: y)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Medidor post-fader aislado por pista: solo observa `meterStore` (E4).
private struct IsolatedTrackMeterBar: View {
    let meterStore: ConsoleMeterStore
    let trackIndex: Int
    let trackName: String
    let height: CGFloat

    var body: some View {
        let level = meterStore.level(forTrackIndex: trackIndex)
        let clipped = meterStore.isClipped(trackIndex: trackIndex)
        MeterBarVisual(
            linearPeak: level,
            isClipped: clipped,
            height: height,
            clipAccessibilityLabel: "Indicador de saturación de \(trackName)",
            onClearClip: {
                meterStore.clearTrackClip(index: trackIndex)
            }
        )
    }
}

/// Medidor post-fader aislado del maestro: solo observa `meterStore` (E4).
private struct IsolatedMasterMeterBar: View {
    let meterStore: ConsoleMeterStore
    let height: CGFloat

    var body: some View {
        MeterBarVisual(
            linearPeak: meterStore.masterLevel,
            isClipped: meterStore.masterClipped,
            height: height,
            clipAccessibilityLabel: "Indicador de saturación del maestro",
            onClearClip: {
                meterStore.clearMasterClip()
            }
        )
    }
}

/// Medidor vertical que comparte EXACTAMENTE el mismo origen, altura útil y función de posición
/// (`ConsoleFaderMath.yCoordinate` / `MixerGainBounds.consoleScalePosition`) que la escala y el fader (Punto 4).
struct MeterBarVisual: View {
    let linearPeak: Float
    let isClipped: Bool
    let height: CGFloat
    let clipAccessibilityLabel: String
    let onClearClip: () -> Void

    var body: some View {
        let capHalf = ConsoleFaderMath.faderCapHeight * 0.5
        let usable = ConsoleFaderMath.usableTravel(forHeight: height)
        let fillHeight = ConsoleFaderMath.meterFillHeight(forLinearPeak: linearPeak, totalHeight: height)
        let zeroMarkYInBar = ConsoleFaderMath.yCoordinate(forDecibels: 0.0, totalHeight: height) - capHalf
        let clipLit = isClipped || MixerGainBounds.isOverZeroDB(linearPeak)
        let clipHeight = max(5, capHalf - 1.5)

        ZStack(alignment: .top) {
            // Barra de medidor alineada exactamente de `y = capHalf` (+6 dB) a `y = height - capHalf` (-∞)
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(LiveTheme.canvasBackground)
                    .frame(height: usable)

                if fillHeight > 0.5 {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: LiveTheme.accentPlay, location: 0.0),
                                    .init(color: LiveTheme.accentPlay, location: 0.56),   // -12 dB
                                    .init(color: LiveTheme.accentWarning, location: 0.78), // acercándose a 0 dB
                                    .init(color: LiveTheme.accentDanger, location: 0.80),  // 0 dB exacto
                                    .init(color: LiveTheme.accentDanger, location: 1.0)    // +6 dB
                                ],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        )
                        .frame(height: usable)
                        .mask(alignment: .bottom) {
                            Rectangle()
                                .frame(height: min(usable, fillHeight))
                        }
                }

                // Marca fina en 0 dB dentro del propio medidor
                VStack(spacing: 0) {
                    Color.clear.frame(height: max(0, zeroMarkYInBar - 0.5))
                    Rectangle()
                        .fill(Color.white.opacity(0.35))
                        .frame(height: 1)
                    Spacer(minLength: 0)
                }
                .frame(height: usable)
            }
            .frame(height: usable)
            .overlay(
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .strokeBorder(LiveTheme.borderSubtle, lineWidth: 0.75)
            )
            .offset(y: capHalf)
            .allowsHitTesting(false)

            // Indicador de saturación (> 0 dB) encima de la barra sin desplazar la escala
            Button {
                onClearClip()
            } label: {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(clipLit ? LiveTheme.accentDanger : LiveTheme.canvasBackground)
                    .frame(maxWidth: .infinity)
                    .frame(height: clipHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .strokeBorder(clipLit ? Color.white.opacity(0.75) : LiveTheme.borderSubtle, lineWidth: 0.75)
                    )
            }
            .buttonStyle(.plain)
            .help(clipLit ? "Saturación detectada (> 0 dBFS). Pulsa para apagar." : "Sin saturación")
            .accessibilityLabel(clipAccessibilityLabel)
            .accessibilityValue(clipLit ? "Saturado. Pulsa para apagar" : "Normal")
        }
        .frame(height: height, alignment: .top)
    }
}

// MARK: - Diálogo de resolución de conflictos al guardar plantilla de dispositivo (A6)

private struct TemplateConflictResolutionSheet: View {
    @Bindable var store: AppSessionStore
    let conflicts: [CategoryTemplateConflict]
    let device: AudioOutputDeviceInfo?
    @Environment(\.dismiss) private var dismiss

    @State private var chosenByCategory: [TrackCategory: OutputChannelAssignment] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Elegir salida por tipo de instrumento")
                .font(.title3.bold())

            Text("En la canción actual hay varios instrumentos del mismo tipo con salidas distintas. Elige qué salida guardar en la plantilla de «\(device?.name ?? "esta interfaz")» para canciones nuevas. Las canciones que ya tienen rutas no cambiarán.")
                .font(.system(size: 12))
                .foregroundStyle(LiveTheme.textSecondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(conflicts) { conflict in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(conflict.category.displayNameES)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(LiveTheme.categoryColor(for: conflict.category))

                            let selected = chosenByCategory[conflict.category] ?? conflict.options.first?.assignment ?? .unassigned
                            ForEach(conflict.options) { option in
                                Button {
                                    chosenByCategory[conflict.category] = option.assignment
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: selected == option.assignment ? "largecircle.fill.circle" : "circle")
                                            .foregroundStyle(selected == option.assignment ? LiveTheme.accentPlay : LiveTheme.textMuted)
                                        Text(option.assignment.formattedLabel(for: device))
                                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                                        Text("(\(option.trackNames.joined(separator: ", ")))")
                                            .font(.system(size: 11))
                                            .foregroundStyle(LiveTheme.textSecondary)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(selected == option.assignment ? LiveTheme.accentPlay.opacity(0.14) : LiveTheme.elevatedSurface)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .stageCard(padding: 10)
                    }
                }
            }
            .frame(maxHeight: 300)

            HStack {
                Spacer()
                Button("Cancelar") {
                    store.pendingTemplateConflicts = nil
                    dismiss()
                }
                Button("Guardar plantilla") {
                    var finalChoices: [TrackCategory: OutputChannelAssignment] = [:]
                    for conflict in conflicts {
                        if let chosen = chosenByCategory[conflict.category] ?? conflict.options.first?.assignment {
                            finalChoices[conflict.category] = chosen
                        }
                    }
                    Task {
                        await store.confirmSaveDeviceTemplate(resolvedConflicts: finalChoices)
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(LiveTheme.accentPlay)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
        .onAppear {
            for conflict in conflicts {
                if let first = conflict.options.first {
                    chosenByCategory[conflict.category] = first.assignment
                }
            }
        }
    }
}
