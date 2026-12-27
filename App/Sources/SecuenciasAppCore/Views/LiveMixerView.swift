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

/// Partición pura de los canales de consola en Grupo de Dirección (Guía, Indicaciones y Click)
/// y canales musicales, basada en categoría/identidad y nunca en posición fija.
public struct ConsoleDirectionGroupPartition: Equatable, Sendable {
    public let directionTracks: [Track]
    public let musicalTracks: [Track]

    public init(directionTracks: [Track], musicalTracks: [Track]) {
        self.directionTracks = directionTracks
        self.musicalTracks = musicalTracks
    }

    /// `true` si la canción contiene al menos un canal de Guía, Indicaciones o Click.
    public var hasDirectionGroup: Bool {
        !directionTracks.isEmpty
    }

    /// `true` cuando existen tanto canales de dirección como musicales y debe insertarse la separación de 8 pt.
    public var hasSeparatorBetweenGroups: Bool {
        !directionTracks.isEmpty && !musicalTracks.isEmpty
    }

    /// Indica si un canal pertenece al Grupo de Dirección (Guía, Indicaciones o Click) por categoría/identidad.
    public static func isDirectionTrack(_ track: Track, songID: UUID?) -> Bool {
        if let songID, CueTrackSupport.isCueTrack(track, songID: songID) {
            return true
        }
        return track.category == .guide || track.category == .click
    }

    /// Separa los canales en Grupo de Dirección y canales musicales conservando el orden relativo de cada grupo.
    public static func partition(_ tracks: [Track], songID: UUID?) -> ConsoleDirectionGroupPartition {
        var direction: [Track] = []
        var musical: [Track] = []
        direction.reserveCapacity(tracks.count)
        musical.reserveCapacity(tracks.count)

        for track in tracks {
            if isDirectionTrack(track, songID: songID) {
                direction.append(track)
            } else {
                musical.append(track)
            }
        }
        return ConsoleDirectionGroupPartition(directionTracks: direction, musicalTracks: musical)
    }
}

/// Mezclador plano vertical por instrumento a todo el ancho de la ventana.
/// - Canales sin caja ni fondo separados por una línea vertical de 1 pt; orden unificado (Guía, Indicaciones, Click, resto).
/// - Grupo de Dirección (Guía, Indicaciones y Click) con fondo continuo sutilmente distinto y 8 pt antes del primer canal musical.
/// - En 1440 pt caben completos 17 canales (incluyendo la separación de 8 pt) + MAESTRO fijo sin desplazamiento horizontal.
/// - Medidores aislados en `ConsoleMeterStore` a <= 30 fps para no redibujar toda la ventana.
/// - Fader vertical con arrastre relativo (mínimo 2 pt), Mayúsculas para ajuste fino y doble clic directo a 0 dB.
public struct LiveMixerView: View {
    @Bindable var store: AppSessionStore
    let metrics: LiveLayoutMetrics
    @State private var meterStore = ConsoleMeterStore()

    private static var masterStripWidth: CGFloat { LiveLayoutMetrics.masterStripWidth }

    /// Etiqueta numérica compacta para el selector de salida de cada canal («1–2», «3», «Sin salida»).
    /// El nombre completo de Core Audio se mantiene en `help`, accesibilidad y el menú desplegable.
    public static func compactOutputLabel(for assignment: OutputChannelAssignment) -> String {
        switch assignment {
        case .mono(let channel):
            return "\(channel)"
        case .stereo(let left, let right):
            return "\(left)–\(right)"
        case .unassigned:
            return "Sin salida"
        }
    }

    public init(store: AppSessionStore, metrics: LiveLayoutMetrics = .minimumCompact()) {
        self.store = store
        self.metrics = metrics
    }

    private var displayedTracks: [Track] {
        store.consoleTracksIncludingCues
    }

    public var body: some View {
        let tracks = displayedTracks
        let partition = ConsoleDirectionGroupPartition.partition(tracks, songID: store.currentSong?.id)
        let trackStripWidth = metrics.trackStripWidth(
            forTrackCount: tracks.count,
            hasDirectionGroupSeparator: partition.hasSeparatorBetweenGroups
        )
        let engineIndicesByID = store.engineTrackIndicesByID()
        let anySolo = tracks.contains { $0.isSolo }
        let device = store.engineState.activeDevice
        let invalidTrackIDs = Set(store.engineState.routingValidation?.invalidTracks.map(\.trackID) ?? [])

        VStack(spacing: 0) {
            // Solo aparece al seleccionar varias pistas; el resto del tiempo el mezclador no lleva encabezado.
            if !store.isLiveModeActive && !store.selectedTrackIDs.isEmpty {
                HStack(spacing: 8) {
                    batchSelectionBar(device: device)
                    Spacer()
                }
                .padding(.horizontal, metrics.outerHorizontalPadding)
                .padding(.top, metrics.consoleCardPadding)
                .padding(.bottom, metrics.consoleHeaderSpacing)
            }

            Rectangle()
                .fill(LiveTheme.borderSubtle.opacity(0.6))
                .frame(height: 1)

            if tracks.isEmpty {
                HStack(spacing: 0) {
                    VStack(spacing: 6) {
                        Text("No hay pistas cargadas")
                            .font(LiveTypography.subheadlineSemibold)
                            .foregroundStyle(LiveTheme.textSecondary)
                        Text("Selecciona una canción en el setlist para mezclar sus instrumentos y asignar sus salidas.")
                            .font(LiveTypography.bodySmallRegular)
                            .foregroundStyle(LiveTheme.textMuted)
                    }
                    .frame(maxWidth: .infinity)

                    masterSeparatorLine

                    masterChannelStrip(device: device)
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(alignment: .top, spacing: 0) {
                            // Una sola fila (sin pilas anidadas): anidar multiplica el costo de cada cálculo de tamaño.
                            // Grupo de Dirección (Guía, Indicaciones y Click): fondo continuo de arriba abajo, sin borde ni color.
                            ForEach(Array(partition.directionTracks.enumerated()), id: \.element.id) { idx, track in
                                makeTrackStrip(
                                    track: track,
                                    engineIndicesByID: engineIndicesByID,
                                    anySolo: anySolo,
                                    device: device,
                                    invalidTrackIDs: invalidTrackIDs,
                                    stripWidth: trackStripWidth
                                )
                                .padding(.leading, idx > 0 ? LiveLayoutMetrics.stripHorizontalSpacing : 0)
                                .overlay(alignment: .leading) {
                                    if idx > 0 { channelVerticalDivider }
                                }
                                .background(LiveTheme.directionGroupSurface)
                            }

                            // Canales musicales: ~8 pt tras el Grupo de Dirección y línea vertical de 1 pt entre canales.
                            ForEach(Array(partition.musicalTracks.enumerated()), id: \.element.id) { idx, track in
                                makeTrackStrip(
                                    track: track,
                                    engineIndicesByID: engineIndicesByID,
                                    anySolo: anySolo,
                                    device: device,
                                    invalidTrackIDs: invalidTrackIDs,
                                    stripWidth: trackStripWidth
                                )
                                .padding(.leading, idx > 0 ? LiveLayoutMetrics.stripHorizontalSpacing : 0)
                                .overlay(alignment: .leading) {
                                    if idx > 0 { channelVerticalDivider }
                                }
                                .padding(
                                    .leading,
                                    idx == 0 && partition.hasSeparatorBetweenGroups
                                        ? LiveLayoutMetrics.directionGroupSpacing : 0
                                )
                            }
                        }
                        .padding(.bottom, 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                    // Línea más marcada separando las pistas del MAESTRO fijo a la derecha
                    masterSeparatorLine

                    // MAESTRO siempre fijo a la derecha fuera del ScrollView horizontal
                    masterChannelStrip(device: device)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(LiveTheme.canvasBackground)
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

    private func makeTrackStrip(
        track: Track,
        engineIndicesByID: [UUID: Int],
        anySolo: Bool,
        device: AudioOutputDeviceInfo?,
        invalidTrackIDs: Set<UUID>,
        stripWidth: CGFloat
    ) -> some View {
        let engineTrackIndex = engineIndicesByID[track.id] ?? AppSessionStore.unloadedTrackMeterIndex
        return TrackChannelStripView(
            store: store,
            meterStore: meterStore,
            metrics: metrics,
            track: track,
            trackIndex: engineTrackIndex,
            anySolo: anySolo,
            device: device,
            assignment: store.outputAssignment(for: track),
            isInvalidRoute: invalidTrackIDs.contains(track.id),
            isSelected: store.selectedTrackIDs.contains(track.id),
            hasDiskError: store.failedTrackNames.contains(track.name),
            stripWidth: stripWidth
        )
    }

    private var channelVerticalDivider: some View {
        Rectangle()
            .fill(LiveTheme.borderSubtle)
            .frame(width: LiveLayoutMetrics.stripHorizontalSpacing)
    }

    private var masterSeparatorLine: some View {
        Rectangle()
            .fill(LiveTheme.masterSeparator)
            .frame(width: LiveLayoutMetrics.masterSeparatorWidth)
    }

    // MARK: - Barra de selección múltiple

    private func batchSelectionBar(device: AudioOutputDeviceInfo?) -> some View {
        let count = store.selectedTrackIDs.count
        let selectedIDs = Array(store.selectedTrackIDs)
        let options = OutputChannelAssignment.availableOptions(for: device?.outputChannelCount ?? 0)

        return HStack(spacing: 6) {
            Text("\(count) \(count == 1 ? "seleccionada" : "seleccionadas")")
                .font(LiveTypography.microNumericBold)
                .foregroundStyle(LiveTheme.accentPlay)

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
                    .font(LiveTypography.microBold)
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .accessibilityLabel("Asignar la misma salida a las \(count) pistas seleccionadas")

            Button("Limpiar") {
                store.clearTrackSelection()
            }
            .buttonStyle(.borderless)
            .font(LiveTypography.microSemibold)
            .foregroundStyle(LiveTheme.textSecondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 1)
        .background(LiveTheme.accentPlay.opacity(0.12))
        .overlay(
            Rectangle()
                .strokeBorder(LiveTheme.accentPlay.opacity(0.45), lineWidth: 1)
        )
    }

    // MARK: - Canal Maestro vertical fijo a la derecha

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

// MARK: - Canal vertical individual de pista (plano, sin caja ni fondo)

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

    @State private var isHovered = false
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
        LiveTheme.categoryColor(for: track.category)
    }

    private var isSilencedByOtherSolo: Bool {
        anySolo && !track.isSolo
    }

    private var showSelectionCheckbox: Bool {
        !store.isLiveModeActive && (isHovered || isSelected || !store.selectedTrackIDs.isEmpty)
    }

    var body: some View {
        VStack(spacing: metrics.stripSpacing) {
            // 1) Perilla de ganancia y su valor en dB (sin texto GAIN; casilla de selección superpuesta sin mover nada)
            gainKnobControl
                .frame(maxWidth: .infinity)
                .frame(height: metrics.stripHeaderHeight, alignment: .center)
                .overlay(alignment: .topLeading) {
                    if !store.isLiveModeActive {
                        Button {
                            store.toggleTrackSelection(track.id)
                        } label: {
                            Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isSelected ? LiveTheme.accentPlay : LiveTheme.textMuted)
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity(showSelectionCheckbox ? 1 : 0)
                        .allowsHitTesting(showSelectionCheckbox)
                        .help("Seleccionar pista para asignar salida a varias a la vez")
                        .accessibilityLabel(isSelected ? "Quitar \(track.name) de la selección" : "Seleccionar \(track.name)")
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if store.isLiveModeActive {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(LiveTheme.textMuted.opacity(0.75))
                            .padding(.top, 1)
                            .allowsHitTesting(false)
                    }
                }

            // 2) Fader vertical (-∞ a +6 dB) con capuchón blanco y color del instrumento debajo + Escala + Medidor
            //    Ancho interno = 28 + 1 + 22 + 1 + 12 = 64 pt (centrado en stripWidth -> ejes exactos).
            HStack(alignment: .top, spacing: 1) {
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

                FaderScaleColumn(height: metrics.faderHeight, columnWidth: 22)
                    .frame(width: 22, height: metrics.faderHeight)

                IsolatedTrackMeterBar(
                    meterStore: meterStore,
                    trackIndex: trackIndex,
                    trackName: track.name,
                    height: metrics.faderHeight
                )
                .frame(width: 12, height: metrics.faderHeight)
            }
            .frame(height: metrics.faderHeight)

            // Valor en dB del fader (12 pt, SF Pro + monospacedDigit)
            Text(TimeFormatting.decibels(forLinearGain: track.volume))
                .font(isDraggingFader ? LiveTypography.channelDBActive : LiveTypography.channelDB)
                .foregroundStyle(isDraggingFader ? LiveTheme.accentPlay : (track.isMuted ? LiveTheme.textMuted : LiveTheme.textSecondary))
                .lineLimit(1)
                .frame(height: metrics.dbLabelHeight)

            // 3) Botones M y S (13 pt bold, activos en Modo en vivo)
            HStack(spacing: 4) {
                Button {
                    Task { await store.setTrackMuted(!track.isMuted, trackID: track.id) }
                } label: {
                    Text("M")
                        .font(LiveTypography.muteSolo)
                        .frame(maxWidth: .infinity, minHeight: metrics.msButtonHeight, maxHeight: metrics.msButtonHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(track.isMuted ? LiveTheme.accentDanger : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(track.isMuted ? LiveTheme.accentDanger : LiveTheme.borderSubtle, lineWidth: 1)
                        )
                        .foregroundStyle(track.isMuted ? .white : LiveTheme.textSecondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Silenciar \(track.name) (Mute)")
                .accessibilityLabel("Silenciar \(track.name)")
                .accessibilityValue(track.isMuted ? "Activado" : "Desactivado")

                Button {
                    Task { await store.setTrackSolo(!track.isSolo, trackID: track.id) }
                } label: {
                    Text("S")
                        .font(LiveTypography.muteSolo)
                        .frame(maxWidth: .infinity, minHeight: metrics.msButtonHeight, maxHeight: metrics.msButtonHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(track.isSolo ? LiveTheme.accentWarning : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(track.isSolo ? LiveTheme.accentWarning : LiveTheme.borderSubtle, lineWidth: 1)
                        )
                        .foregroundStyle(track.isSolo ? .black : LiveTheme.textSecondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Escuchar \(track.name) en Solo")
                .accessibilityLabel("Solo de \(track.name)")
                .accessibilityValue(track.isSolo ? "Activado" : "Desactivado")
            }
            .frame(height: metrics.msButtonHeight)

            // 4) Selector de salida con borde fino («1–2», «3», «Sin salida»; nombre completo en help)
            outputSelectorControl
                .frame(height: metrics.outputButtonHeight)

            // 5) Nombre en blanco (13 pt, hasta 2 líneas; menú de tipo al clic) + línea de 4 pt con color del instrumento
            instrumentFooter
                .frame(height: metrics.footerHeight)
        }
        .padding(.horizontal, 3)
        .padding(.vertical, metrics.stripVerticalPadding)
        .frame(width: stripWidth)
        .background(
            hasDiskError
                ? LiveTheme.accentDanger.opacity(0.12)
                : (isSelected ? LiveTheme.accentPlay.opacity(0.10) : Color.clear)
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            if !store.isLiveModeActive {
                Button(isSelected ? "Quitar de la selección" : "Seleccionar pista") {
                    store.toggleTrackSelection(track.id)
                }

                Divider()

                if isCueChannel {
                    Text("Tipo: Guía • Voz (canal de Indicaciones)")
                } else if let songID = store.currentSong?.id {
                    Menu("Tipo de pista (\(track.category.displayNameES))") {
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
                    }
                }
            } else {
                Text("Tipo: \(isCueChannel ? "Guía • Voz" : track.category.displayNameES)")
                Text("Tipo de pista y selección bloqueados en Modo en vivo")
            }
        }
    }

    // MARK: - Perilla de ganancia (sin rótulo visible GAIN; conservado en ayuda y accesibilidad)

    private var gainKnobControl: some View {
        VStack(spacing: 1) {
            if store.isLiveModeActive {
                Button {
                    showLiveModeGainPopover = true
                } label: {
                    RotaryGainKnobVisual(gainDB: track.gainDB, isLocked: true, isDragging: false)
                        .frame(width: metrics.gainKnobSize, height: metrics.gainKnobSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showLiveModeGainPopover) {
                    Text("GAIN bloqueado en Modo en vivo.\nDesactiva «Modo en vivo» para ajustar la ganancia previa.")
                        .font(LiveTypography.bodySmallRegular)
                        .padding(10)
                        .frame(width: 230)
                }
                .help("GAIN bloqueado en Modo en vivo")
                .accessibilityLabel("Ganancia (GAIN) de \(track.name) bloqueada en Modo en vivo")
                .accessibilityValue(TimeFormatting.decibels(fromDB: track.gainDB))
            } else {
                RotaryGainKnob(
                    gainDB: track.gainDB,
                    isDragging: $isDraggingGain,
                    accessibilityLabel: "Ganancia (GAIN) de \(track.name)",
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
                .font(isDraggingGain ? LiveTypography.microNumericBold : LiveTypography.microNumeric)
                .foregroundStyle(isDraggingGain ? LiveTheme.accentPlay : (abs(track.gainDB) > 0.05 ? LiveTheme.accentWarning : LiveTheme.textMuted))
                .lineLimit(1)
                .help("GAIN de \(track.name): \(TimeFormatting.decibels(fromDB: track.gainDB))")
        }
    }

    // MARK: - Selector de salida con borde fino

    private var outputSelectorControl: some View {
        let compactText = LiveMixerView.compactOutputLabel(for: assignment)
        let fullLabel = assignment.formattedLabel(for: device)
        let options = OutputChannelAssignment.availableOptions(for: device?.outputChannelCount ?? 0)
        let fillColor = isInvalidRoute ? LiveTheme.accentDanger.opacity(0.20) : Color.clear
        let borderColor = isInvalidRoute ? LiveTheme.accentDanger : LiveTheme.borderSubtle
        let foregroundColor = isInvalidRoute
            ? LiveTheme.accentDanger
            : (store.isLiveModeActive ? LiveTheme.textSecondary : LiveTheme.textPrimary)

        return Group {
            if store.isLiveModeActive {
                Button {
                    showLiveModeOutputPopover = true
                } label: {
                    outputPillContent(text: compactText, isLocked: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(fillColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 1)
                    )
                    .foregroundStyle(foregroundColor)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showLiveModeOutputPopover) {
                    Text("Salida bloqueada en Modo en vivo.\nDesactiva «Modo en vivo» para cambiar la ruta de «\(track.name)».")
                        .font(LiveTypography.bodySmallRegular)
                        .padding(10)
                        .frame(width: 240)
                }
                .help("Salida bloqueada en Modo en vivo: \(fullLabel)")
                .accessibilityLabel("Salida de \(track.name) bloqueada en Modo en vivo")
                .accessibilityValue(fullLabel)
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
                    outputPillContent(text: compactText, isLocked: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(fillColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 1)
                    )
                    .foregroundStyle(foregroundColor)
                    .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help(
                    isInvalidRoute
                        ? "La salida «\(fullLabel)» no existe en esta interfaz; la pista queda en silencio. Pulsa para elegir otra salida."
                        : "Salida de \(track.name): \(fullLabel). Pulsa para cambiar."
                )
                .accessibilityLabel("Salida de \(track.name)")
                .accessibilityValue(fullLabel)
            }
        }
    }

    private func outputPillContent(text: String, isLocked: Bool) -> some View {
        HStack(spacing: 1.5) {
            if isInvalidRoute {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(LiveTheme.accentDanger)
            } else if isLocked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 8.5))
                    .foregroundStyle(LiveTheme.textMuted)
            }
            Text(text)
                .font(LiveTypography.microNumericBold)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if !isLocked {
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(isInvalidRoute ? LiveTheme.accentDanger : LiveTheme.textMuted)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Pie con nombre en blanco (13 pt, hasta 2 líneas; menú de tipo al clic) + barra de 4 pt

    /// Una palabra larga («Indicaciones») no cabe en un canal angosto y se partiría en dos líneas: conserva la letra condensada.
    private var nameNeedsCondensedFont: Bool {
        stripWidth < 90 && track.name.split(separator: " ").contains { $0.count > 10 }
    }

    private var trackNameText: some View {
        Text(track.name)
            .font(nameNeedsCondensedFont ? LiveTypography.microSemibold.width(.condensed) : LiveTypography.channelName)
            .allowsTightening(true)
            .foregroundStyle(LiveTheme.textPrimary)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var instrumentFooter: some View {
        VStack(spacing: 2) {
            if isCueChannel {
                trackNameText
                    .help("\(track.name) — Tipo: Guía • Voz. Canal de Indicaciones: cuenta como Guía y sigue sonando durante el fade musical.")
                    .accessibilityLabel("\(track.name). Tipo: Guía y Voz")
            } else if store.isLiveModeActive {
                Button {
                    showLiveModeCategoryPopover = true
                } label: {
                    trackNameText
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showLiveModeCategoryPopover) {
                    Text("Tipo de instrumento bloqueado en Modo en vivo.\nDesactiva «Modo en vivo» para corregirlo.")
                        .font(LiveTypography.bodySmallRegular)
                        .padding(10)
                        .frame(width: 230)
                }
                .help("\(track.name) — Tipo: \(track.category.displayNameES) (bloqueado en Modo en vivo)")
                .accessibilityLabel("Tipo de instrumento de \(track.name): \(track.category.displayNameES). Bloqueado en Modo en vivo")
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
                    trackNameText
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .help("\(track.name) — Tipo: \(track.category.displayNameES). Haz clic para cambiar el tipo (no modifica la salida asignada).")
                .accessibilityLabel("Tipo de instrumento de \(track.name): \(track.category.displayNameES)")
            } else {
                trackNameText
            }

            // Línea de 4 pt con el color del instrumento
            Rectangle()
                .fill(
                    hasDiskError
                        ? LiveTheme.accentDanger
                        : categoryColor.opacity(isSilencedByOtherSolo || track.isMuted ? 0.35 : 1.0)
                )
                .frame(height: 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Canal vertical del MAESTRO fijo a la derecha (en verde, alineado píxel a píxel con los canales)

struct MasterChannelStripView: View {
    @Bindable var store: AppSessionStore
    let meterStore: ConsoleMeterStore
    let metrics: LiveLayoutMetrics
    let device: AudioOutputDeviceInfo?
    let stripWidth: CGFloat

    @State private var isDraggingMaster = false

    var body: some View {
        VStack(spacing: metrics.stripSpacing) {
            // 1) Encabezado de altura exactamente igual al bloque de ganancia de las pistas
            VStack(spacing: 1) {
                Text(store.isMasterMuted ? "SILENCIO" : "MAESTRO")
                    .font(LiveTypography.microHeavy)
                    .foregroundStyle(store.isMasterMuted ? LiveTheme.accentDanger : LiveTheme.accentPlay)
                    .lineLimit(1)
                Image(systemName: store.isMasterMuted ? "speaker.slash.fill" : "speaker.wave.3.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(store.isMasterMuted ? LiveTheme.accentDanger : LiveTheme.accentPlay)
            }
            .frame(height: metrics.stripHeaderHeight, alignment: .center)

            // 2) Fader maestro + Escala + Medidor (exactamente alineados con los faders de pista)
            //    Ancho interno = 30 + 2 + 22 + 2 + 14 = 70 pt (centrado en stripWidth = 86).
            HStack(alignment: .top, spacing: 2) {
                VerticalConsoleFader(
                    linearValue: store.masterVolume,
                    accentColor: store.isMasterMuted ? LiveTheme.textMuted : LiveTheme.accentPlay,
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

                FaderScaleColumn(height: metrics.faderHeight, columnWidth: 22)
                    .frame(width: 22, height: metrics.faderHeight)

                IsolatedMasterMeterBar(
                    meterStore: meterStore,
                    height: metrics.faderHeight
                )
                .frame(width: 14, height: metrics.faderHeight)
            }
            .frame(height: metrics.faderHeight)

            // 3) Lectura dB (12 pt, misma altura que pistas)
            Text(TimeFormatting.decibels(forLinearGain: store.masterVolume))
                .font(isDraggingMaster ? LiveTypography.channelDBActive : LiveTypography.channelDBSemibold)
                .foregroundStyle(isDraggingMaster ? LiveTheme.accentPlay : LiveTheme.textPrimary)
                .lineLimit(1)
                .frame(height: metrics.dbLabelHeight)

            // 4) Mute de todo + botón rápido 0 dB (misma altura que M/S; ambos activos en Modo en vivo)
            HStack(spacing: 4) {
                Button {
                    Task { await store.setMasterMuted(!store.isMasterMuted) }
                } label: {
                    Text("M")
                        .font(LiveTypography.muteSolo)
                        .frame(maxWidth: .infinity, minHeight: metrics.msButtonHeight, maxHeight: metrics.msButtonHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(store.isMasterMuted ? LiveTheme.accentDanger : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(store.isMasterMuted ? LiveTheme.accentDanger : LiveTheme.borderSubtle, lineWidth: 1)
                        )
                        .foregroundStyle(store.isMasterMuted ? .white : LiveTheme.textSecondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(store.isMasterMuted ? "Todo está en silencio. Clic para volver a oír" : "Silenciar todas las salidas (Mute del maestro)")
                .accessibilityLabel("Silenciar todo")
                .accessibilityValue(store.isMasterMuted ? "Activado" : "Desactivado")

                Button {
                    Task { await store.setMasterVolumeImmediately(MixerGainBounds.unity) }
                } label: {
                    Text("0 dB")
                        .font(LiveTypography.channelDBActive)
                        .frame(maxWidth: .infinity, minHeight: metrics.msButtonHeight, maxHeight: metrics.msButtonHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                        )
                        .foregroundStyle(LiveTheme.textSecondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(height: metrics.msButtonHeight)
                .help("Restablecer el fader maestro a 0.0 dB (también con doble clic en el fader)")
                .accessibilityLabel("Restablecer fader maestro a 0 decibelios")
            }
            .frame(height: metrics.msButtonHeight)

            // 5) Etiqueta de dispositivo (misma altura que selector de salida)
            Text(device?.name ?? "Sin interfaz")
                .font(LiveTypography.microMedium)
                .foregroundStyle(LiveTheme.textMuted)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, minHeight: metrics.outputButtonHeight, maxHeight: metrics.outputButtonHeight)
                .help(device?.name ?? "Sin interfaz seleccionada")

            // 6) Pie del maestro en verde con línea inferior de 4 pt (misma altura que pie de pista)
            VStack(spacing: 2) {
                VStack(spacing: 0) {
                    Text("MAESTRO")
                        .font(LiveTypography.channelNameBold)
                        .foregroundStyle(LiveTheme.accentPlay)
                        .lineLimit(1)
                    Text("Todas")
                        .font(LiveTypography.microMedium)
                        .foregroundStyle(LiveTheme.textMuted)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

                Rectangle()
                    .fill(LiveTheme.accentPlay)
                    .frame(height: 4)
            }
            .frame(maxWidth: .infinity, minHeight: metrics.footerHeight, maxHeight: metrics.footerHeight)
            .help("Fader maestro: controla el nivel de todas las salidas")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, metrics.stripVerticalPadding)
        .frame(width: stripWidth)
        .background(LiveTheme.canvasBackground)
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

// MARK: - Controles propios de consola (perilla de ganancia, fader plano con capuchón blanco, escala y medidores)

private struct RotaryGainKnobVisual: View {
    let gainDB: Float
    let isLocked: Bool
    let isDragging: Bool

    var body: some View {
        let normalized = Double((MixerGainBounds.clampGainDB(gainDB) - MixerGainBounds.minGainDB) / (MixerGainBounds.maxGainDB - MixerGainBounds.minGainDB))
        let angleDeg = -135.0 + normalized * 270.0

        ZStack {
            Circle()
                .fill(LiveTheme.panelBackground)
                .overlay(
                    Circle()
                        .strokeBorder(
                            isDragging ? LiveTheme.accentPlay : (isLocked ? LiveTheme.borderSubtle : LiveTheme.borderStrong),
                            lineWidth: isDragging ? 1.5 : 1
                        )
                )

            if abs(gainDB) > 0.1 {
                let startFrac = gainDB >= 0 ? 0.5 : normalized
                let endFrac = gainDB >= 0 ? normalized : 0.5
                Circle()
                    .trim(from: CGFloat(startFrac * 0.75), to: CGFloat(endFrac * 0.75))
                    .stroke(
                        isLocked ? LiveTheme.textMuted : (gainDB > 0 ? LiveTheme.accentWarning : LiveTheme.accentPlay),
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
                // Carril plano alineado con el recorrido exacto
                Capsule()
                    .fill(Color.white.opacity(0.11))
                    .frame(width: 5, height: max(4, usableHeight + 4))
                    .position(x: geo.size.width * 0.5, y: totalHeight * 0.5)

                // Marca sutil en 0 dB
                Rectangle()
                    .fill(LiveTheme.textSecondary.opacity(0.55))
                    .frame(width: 18, height: 1)
                    .position(x: geo.size.width * 0.5, y: unityY)

                // Color del instrumento debajo del capuchón
                let fillHeight = max(0, trackBottomY - capCenterY)
                if fillHeight > 1 {
                    Capsule()
                        .fill(accentColor)
                        .frame(width: 5, height: fillHeight)
                        .position(x: geo.size.width * 0.5, y: trackBottomY - fillHeight * 0.5)
                }

                // Capuchón blanco plano con línea central blanca pura para referencia exacta de posición
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(Color(white: 0.84))
                    .frame(width: 22, height: capHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(isDragging ? LiveTheme.accentPlay : Color.black.opacity(0.35), lineWidth: isDragging ? 1.5 : 1)
                    )
                    .overlay(
                        Rectangle()
                            .fill(Color.white)
                            .frame(width: 18, height: 2)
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
    let columnWidth: CGFloat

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
                    .font(mark.db == 0 ? LiveTypography.microNumericBold : LiveTypography.microNumeric)
                    .foregroundStyle(mark.db == 0 ? LiveTheme.textSecondary : LiveTheme.textMuted)
                    .fixedSize()
                    .position(x: columnWidth * 0.5, y: y)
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
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .frame(height: usable)

                if fillHeight > 0.5 {
                    // Bandas planas de nivel: verde hasta -3 dB, naranja de -3 a 0 dB, rojo >= 0 dB
                    let minus3YInBar = ConsoleFaderMath.yCoordinate(forDecibels: -3.0, totalHeight: height) - capHalf
                    let redH = max(0, min(usable, zeroMarkYInBar))
                    let orangeH = max(0, min(usable - redH, minus3YInBar - redH))
                    let greenH = max(0, usable - redH - orangeH)

                    VStack(spacing: 0) {
                        Rectangle()
                            .fill(LiveTheme.accentDanger)
                            .frame(height: redH)
                        Rectangle()
                            .fill(LiveTheme.accentWarning)
                            .frame(height: orangeH)
                        Rectangle()
                            .fill(LiveTheme.accentPlay)
                            .frame(height: greenH)
                    }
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
                        .fill(Color.white.opacity(0.40))
                        .frame(height: 1)
                    Spacer(minLength: 0)
                }
                .frame(height: usable)
            }
            .frame(height: usable)
            .overlay(
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .strokeBorder(LiveTheme.borderSubtle, lineWidth: 0.75)
            )
            .offset(y: capHalf)
            .allowsHitTesting(false)

            // Indicador de saturación (> 0 dB) encima de la barra sin desplazar la escala
            Button {
                onClearClip()
            } label: {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(clipLit ? LiveTheme.accentDanger : Color.white.opacity(0.06))
                    .frame(maxWidth: .infinity)
                    .frame(height: clipHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .strokeBorder(clipLit ? Color.white.opacity(0.75) : LiveTheme.borderSubtle, lineWidth: 0.75)
                    )
                    .contentShape(Rectangle())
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
                .font(LiveTypography.bodySmallRegular)
                .foregroundStyle(LiveTheme.textSecondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(conflicts) { conflict in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(conflict.category.displayNameES)
                                .font(LiveTypography.bodyBold)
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
                                            .font(LiveTypography.bodySmallNumeric)
                                        Text("(\(option.trackNames.joined(separator: ", ")))")
                                            .font(LiveTypography.microRegular)
                                            .foregroundStyle(LiveTheme.textSecondary)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(selected == option.assignment ? LiveTheme.accentPlay.opacity(0.14) : LiveTheme.elevatedSurface)
                                    )
                                    .contentShape(Rectangle())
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
