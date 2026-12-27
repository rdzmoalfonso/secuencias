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

/// Separador horizontal arrastrable entre la forma de onda y el mezclador.
/// Arrastrar arriba o abajo ajusta la proporción dentro de los límites seguros (onda y fader >= 90 pt);
/// doble clic restablece la proporción inicial (~41 % onda / ~45 % mezclador).
struct WaveformMixerSplitterView: View {
    let metrics: LiveLayoutMetrics
    let coordinateSpaceName: String
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void
    let onReset: () -> Void

    @State private var isHovered = false
    @State private var isDragging = false
    @State private var hasPushedCursor = false

    private var isActive: Bool {
        isHovered || isDragging
    }

    var body: some View {
        ZStack {
            LiveTheme.canvasBackground

            Rectangle()
                .fill(isActive ? LiveTheme.accentGreen.opacity(0.85) : LiveTheme.borderSubtle)
                .frame(height: 1)

            Capsule()
                .fill(isActive ? LiveTheme.accentGreen : LiveTheme.borderStrong.opacity(0.75))
                .frame(width: isActive ? 36 : 26, height: 3)
        }
        .frame(maxWidth: .infinity)
        .frame(height: LiveLayoutMetrics.waveformMixerSplitterHeight)
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.14), value: isActive)
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                if !hasPushedCursor {
                    NSCursor.resizeUpDown.push()
                    hasPushedCursor = true
                }
            } else if !isDragging {
                popResizeCursorIfNeeded()
            }
        }
        .onDisappear {
            popResizeCursorIfNeeded()
        }
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .named(coordinateSpaceName))
                .onChanged { value in
                    if !isDragging {
                        isDragging = true
                        if !hasPushedCursor {
                            NSCursor.resizeUpDown.push()
                            hasPushedCursor = true
                        }
                    }
                    onDragChanged(value.translation.height)
                }
                .onEnded { _ in
                    isDragging = false
                    onDragEnded()
                    if !isHovered {
                        popResizeCursorIfNeeded()
                    }
                }
        )
        .highPriorityGesture(
            TapGesture(count: 2)
                .onEnded {
                    isDragging = false
                    onReset()
                }
        )
        .help("Arrastra arriba o abajo para ajustar la proporción entre la forma de onda y el mezclador. Doble clic restablece el valor inicial.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Separador de altura entre forma de onda y mezclador")
        .accessibilityValue("\(Int((metrics.waveformSplitRatio * 100).rounded())) % forma de onda")
        .accessibilityIdentifier("waveform-mixer-splitter")
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = 24
            switch direction {
            case .increment:
                onDragChanged(step)
                onDragEnded()
            case .decrement:
                onDragChanged(-step)
                onDragEnded()
            @unknown default:
                break
            }
        }
    }

    private func popResizeCursorIfNeeded() {
        if hasPushedCursor {
            NSCursor.pop()
            hasPushedCursor = false
        }
    }
}

/// Mezclador plano vertical por instrumento a todo el ancho de la ventana.
/// - Canales sin caja ni fondo separados por una línea vertical de 1 pt; orden unificado (Guía, Indicaciones, Click, resto).
/// - Distribución dinámica en todo el ancho disponible (mínimo 74 pt, sin tope máximo y sin hueco antes del MAESTRO);
///   fader, medidor y botones centrados sin estirarse con pocas pistas.
/// - Grupo de Dirección (Guía, Indicaciones y Click) con fondo continuo sutilmente distinto y 8 pt antes del primer canal musical.
/// - En 1440 pt caben completos 17 canales (incluyendo la separación de 8 pt) + MAESTRO fijo sin desplazamiento horizontal.
/// - En Modo en vivo se ocultan ganancia y selector de salida (todo ese alto pasa al fader) sin reiniciar medidores ni tocar el motor.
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

    /// Nivel de medidor efectivo mostrado en pantalla: una pista muda, silenciada por otro Solo o en silencio marca exactamente cero.
    public static func effectiveMeterPeak(
        rawPeak: Float,
        isMuted: Bool,
        isSilencedByOtherSolo: Bool = false
    ) -> Float {
        guard !isMuted, !isSilencedByOtherSolo, rawPeak.isFinite, rawPeak > 0.0005 else {
            return 0.0
        }
        return rawPeak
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
        let stripWidths = metrics.trackStripWidths(
            forTrackCount: tracks.count,
            hasDirectionGroupSeparator: partition.hasSeparatorBetweenGroups
        )
        let engineIndicesByID = store.engineTrackIndicesByID()
        let anySolo = tracks.contains { $0.isSolo }
        let device = store.engineState.activeDevice
        let invalidTrackIDs = Set(store.engineState.routingValidation?.invalidTracks.map(\.trackID) ?? [])

        VStack(spacing: 0) {
            // Solo aparece al seleccionar varias pistas en Edición; el resto del tiempo el mezclador no lleva encabezado.
            if !store.isLiveModeActive && !store.selectedTrackIDs.isEmpty {
                HStack(spacing: 8) {
                    batchSelectionBar(device: device)
                    Spacer()
                }
                .padding(.horizontal, metrics.outerHorizontalPadding)
                .padding(.top, metrics.consoleCardPadding)
                .padding(.bottom, metrics.consoleHeaderSpacing)

                Rectangle()
                    .fill(LiveTheme.borderSubtle.opacity(0.6))
                    .frame(height: 1)
            }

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
                                    stripWidth: stripWidths[idx]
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
                                    stripWidth: stripWidths[partition.directionTracks.count + idx]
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
                .foregroundStyle(LiveTheme.accentGreen)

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
        .background(LiveTheme.accentGreen.opacity(0.12))
        .overlay(
            Rectangle()
                .strokeBorder(LiveTheme.accentGreen.opacity(0.45), lineWidth: 1)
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
    @State private var showLiveModeCategoryPopover = false

    private var isCueChannel: Bool {
        guard let songID = store.currentSong?.id else { return false }
        return CueTrackSupport.isCueTrack(track, songID: songID)
    }

    private var categoryColor: Color {
        if isCueChannel {
            return LiveTheme.cueTrackColor
        }
        return LiveTheme.categoryColor(for: track.category)
    }

    private var isSilencedByOtherSolo: Bool {
        anySolo && !track.isSolo
    }

    private var showSelectionCheckbox: Bool {
        !store.isLiveModeActive && (isHovered || isSelected || !store.selectedTrackIDs.isEmpty)
    }

    private var volumeDBLabel: some View {
        Text(TimeFormatting.decibels(forLinearGain: track.volume))
            .font(isDraggingFader ? LiveTypography.channelDBActive : LiveTypography.channelDB)
            .foregroundStyle(
                isDraggingFader
                    ? LiveTheme.accentGreen
                    : (track.isMuted || isSilencedByOtherSolo ? LiveTheme.textMuted : LiveTheme.textPrimary)
            )
            .lineLimit(1)
            .frame(height: metrics.dbLabelHeight)
    }

    var body: some View {
        // Identidad estructural estable al cambiar entre Edición y En vivo:
        // el bloque central (fader, escala y medidor), M/S y pie conservan siempre la misma posición
        // en el VStack para que SwiftUI nunca reinicie el medidor ni el estado del fader al cambiar de modo.
        VStack(spacing: metrics.stripSpacing) {
            // Bloque 1: En vivo -> valor de volumen en dB; Edición -> perilla de ganancia + casilla de selección.
            if store.isLiveModeActive {
                volumeDBLabel
            } else {
                gainKnobControl
                    .frame(maxWidth: .infinity)
                    .frame(height: metrics.stripHeaderHeight, alignment: .center)
                    .overlay(alignment: .topLeading) {
                        Button {
                            store.toggleTrackSelection(track.id)
                        } label: {
                            Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isSelected ? LiveTheme.accentGreen : LiveTheme.textMuted)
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

            // Bloque 2 (identidad fija): Fader vertical (-∞ a +6 dB) + Escala + Medidor real centrado en el canal.
            // Ancho interno fijo = 28 + 1 + 22 + 1 + 12 = 64 pt (centrado en stripWidth sin estirarse).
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
                    height: metrics.faderHeight,
                    isMuted: track.isMuted,
                    isSilencedByOtherSolo: isSilencedByOtherSolo
                )
                .frame(width: 12, height: metrics.faderHeight)
            }
            .frame(height: metrics.faderHeight)

            // Bloque 3 (solo en Edición): valor en dB debajo del fader.
            if !store.isLiveModeActive {
                volumeDBLabel
            }

            // Bloque 4 (identidad fija): Botones M y S sin bordes, centrados con ancho acotado.
            HStack(spacing: 4) {
                ConsoleActionButton(
                    title: "M",
                    font: LiveTypography.muteSolo,
                    height: metrics.msButtonHeight,
                    isActive: track.isMuted,
                    activeBackground: LiveTheme.accentDanger,
                    activeForeground: LiveTheme.textPrimary,
                    action: {
                        Task { await store.setTrackMuted(!track.isMuted, trackID: track.id) }
                    }
                )
                .help("Silenciar \(track.name) (Mute)")
                .accessibilityLabel("Silenciar \(track.name)")
                .accessibilityValue(track.isMuted ? "Activado" : "Desactivado")

                ConsoleActionButton(
                    title: "S",
                    font: LiveTypography.muteSolo,
                    height: metrics.msButtonHeight,
                    isActive: track.isSolo,
                    activeBackground: LiveTheme.accentWarning,
                    activeForeground: LiveTheme.canvasBackground,
                    action: {
                        Task { await store.setTrackSolo(!track.isSolo, trackID: track.id) }
                    }
                )
                .help("Escuchar \(track.name) en Solo")
                .accessibilityLabel("Solo de \(track.name)")
                .accessibilityValue(track.isSolo ? "Activado" : "Desactivado")
            }
            .frame(maxWidth: LiveLayoutMetrics.maxChannelControlsWidth)
            .frame(height: metrics.msButtonHeight)

            // Bloque 5 (solo en Edición): Selector de salida compacto centrado.
            if !store.isLiveModeActive {
                outputSelectorControl
                    .frame(maxWidth: LiveLayoutMetrics.maxChannelOutputWidth)
                    .frame(height: metrics.outputButtonHeight)
            }

            // Bloque 6 (identidad fija): Nombre en blanco (13 pt, hasta 2 líneas) + línea inferior de 3 pt con color del instrumento.
            instrumentFooter
                .frame(height: metrics.footerHeight)
        }
        .padding(.horizontal, 3)
        .padding(.vertical, metrics.stripVerticalPadding)
        .frame(width: stripWidth)
        .background(
            hasDiskError
                ? LiveTheme.accentDanger.opacity(0.12)
                : (isSelected ? LiveTheme.accentGreen.opacity(0.10) : Color.clear)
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
                Text("Ganancia, salida, tipo y selección bloqueados en Modo en vivo")
            }
        }
    }

    // MARK: - Perilla de ganancia (solo visible en Edición; sin rótulo GAIN, conservado en ayuda y accesibilidad)

    private var gainKnobControl: some View {
        VStack(spacing: 1) {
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

            Text(TimeFormatting.decibels(fromDB: track.gainDB))
                .font(isDraggingGain ? LiveTypography.microNumericBold : LiveTypography.microNumeric)
                .foregroundStyle(isDraggingGain ? LiveTheme.accentGreen : (abs(track.gainDB) > 0.05 ? LiveTheme.accentWarning : LiveTheme.textMuted))
                .lineLimit(1)
                .help("GAIN de \(track.name): \(TimeFormatting.decibels(fromDB: track.gainDB))")
        }
    }

    // MARK: - Selector de salida (solo visible en Edición)

    private var outputSelectorControl: some View {
        let compactText = LiveMixerView.compactOutputLabel(for: assignment)
        let fullLabel = assignment.formattedLabel(for: device)
        let options = OutputChannelAssignment.availableOptions(for: device?.outputChannelCount ?? 0)
        let fillColor = isInvalidRoute ? LiveTheme.accentDanger.opacity(0.20) : LiveTheme.controlBackground
        let borderColor = isInvalidRoute ? LiveTheme.accentDanger : LiveTheme.borderSubtle
        let foregroundColor = isInvalidRoute ? LiveTheme.accentDanger : LiveTheme.textPrimary

        return Menu {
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
            outputPillContent(text: compactText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 4)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isInvalidRoute ? 1 : 0.5)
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

    private func outputPillContent(text: String) -> some View {
        HStack(spacing: 2) {
            if isInvalidRoute {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(LiveTheme.accentDanger)
            }
            Text(text)
                .font(LiveTypography.microNumericBold)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            Image(systemName: "chevron.down")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(isInvalidRoute ? LiveTheme.accentDanger : LiveTheme.textMuted)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Pie con nombre en blanco (13 pt, hasta 2 líneas; menú de tipo al clic) + línea de 3 pt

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
        VStack(spacing: 3) {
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

            // Línea de 3 pt con el color del instrumento
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(
                    hasDiskError
                        ? LiveTheme.accentDanger
                        : categoryColor.opacity(isSilencedByOtherSolo || track.isMuted ? 0.35 : 1.0)
                )
                .frame(height: 3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Canal vertical del MAESTRO fijo a la derecha (en verde menta, alineado píxel a píxel con los canales)

struct MasterChannelStripView: View {
    @Bindable var store: AppSessionStore
    let meterStore: ConsoleMeterStore
    let metrics: LiveLayoutMetrics
    let device: AudioOutputDeviceInfo?
    let stripWidth: CGFloat

    @State private var isDraggingMaster = false

    private var masterVolumeDBLabel: some View {
        Text(TimeFormatting.decibels(forLinearGain: store.masterVolume))
            .font(isDraggingMaster ? LiveTypography.channelDBActive : LiveTypography.channelDBSemibold)
            .foregroundStyle(store.isMasterMuted ? LiveTheme.accentDanger : LiveTheme.accentGreen)
            .lineLimit(1)
            .frame(height: metrics.dbLabelHeight)
    }

    var body: some View {
        // Identidad estructural estable al cambiar de modo (el fader y medidor maestro jamás se reinician).
        VStack(spacing: metrics.stripSpacing) {
            // Bloque 1: En vivo -> valor dB en verde menta; Edición -> icono de estado (sin repetir «MAESTRO»).
            if store.isLiveModeActive {
                masterVolumeDBLabel
            } else {
                VStack(spacing: 2) {
                    Image(systemName: store.isMasterMuted ? "speaker.slash.fill" : "speaker.wave.3.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(store.isMasterMuted ? LiveTheme.accentDanger : LiveTheme.accentGreen)
                    if store.isMasterMuted {
                        Text("SILENCIO")
                            .font(LiveTypography.microHeavy)
                            .foregroundStyle(LiveTheme.accentDanger)
                            .lineLimit(1)
                    }
                }
                .frame(height: metrics.stripHeaderHeight, alignment: .center)
            }

            // Bloque 2 (identidad fija): Fader maestro + Escala + Medidor real único (sin medidor estéreo falso).
            // Ancho interno = 30 + 2 + 22 + 2 + 14 = 70 pt (centrado en stripWidth = 86).
            HStack(alignment: .top, spacing: 2) {
                VerticalConsoleFader(
                    linearValue: store.masterVolume,
                    accentColor: store.isMasterMuted ? LiveTheme.textMuted : LiveTheme.accentGreen,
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
                    height: metrics.faderHeight,
                    isMuted: store.isMasterMuted
                )
                .frame(width: 14, height: metrics.faderHeight)
            }
            .frame(height: metrics.faderHeight)

            // Bloque 3 (solo en Edición): lectura dB en verde menta debajo del fader.
            if !store.isLiveModeActive {
                masterVolumeDBLabel
            }

            // Bloque 4 (identidad fija): Mute de todo y botón rápido «0 dB» (sin botón Solo inútil).
            HStack(spacing: 4) {
                ConsoleActionButton(
                    title: "M",
                    font: LiveTypography.muteSolo,
                    height: metrics.msButtonHeight,
                    isActive: store.isMasterMuted,
                    activeBackground: LiveTheme.accentDanger,
                    activeForeground: LiveTheme.textPrimary,
                    action: {
                        Task { await store.setMasterMuted(!store.isMasterMuted) }
                    }
                )
                .help(store.isMasterMuted ? "Todo está en silencio. Clic para volver a oír" : "Silenciar todas las salidas (Mute del maestro)")
                .accessibilityLabel("Silenciar todo")
                .accessibilityValue(store.isMasterMuted ? "Activado" : "Desactivado")

                ConsoleActionButton(
                    title: "0 dB",
                    font: LiveTypography.microNumericBold,
                    height: metrics.msButtonHeight,
                    isActive: false,
                    activeBackground: LiveTheme.controlBackground,
                    activeForeground: LiveTheme.textPrimary,
                    action: {
                        Task { await store.setMasterVolumeImmediately(MixerGainBounds.unity) }
                    }
                )
                .help("Restablecer el fader maestro a 0.0 dB (también con doble clic en el fader)")
                .accessibilityLabel("Restablecer fader maestro a 0 decibelios")
            }
            .frame(height: metrics.msButtonHeight)

            // Bloque 5 (solo en Edición): etiqueta de dispositivo (misma altura que selector de salida de pistas).
            if !store.isLiveModeActive {
                Text(device?.name ?? "Sin interfaz")
                    .font(LiveTypography.microMedium)
                    .foregroundStyle(LiveTheme.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, minHeight: metrics.outputButtonHeight, maxHeight: metrics.outputButtonHeight)
                    .help(device?.name ?? "Sin interfaz seleccionada")
            }

            // Bloque 6 (identidad fija): «MAESTRO» una sola vez en verde menta + línea inferior de 3 pt.
            VStack(spacing: 3) {
                Text("MAESTRO")
                    .font(LiveTypography.channelNameBold)
                    .foregroundStyle(LiveTheme.accentGreen)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(LiveTheme.accentGreen.opacity(store.isMasterMuted ? 0.35 : 1.0))
                    .frame(height: 3)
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

// MARK: - Botón plano sin bordes para M, S y 0 dB con realce al pasar el cursor

private struct ConsoleActionButton: View {
    let title: String
    let font: Font
    let height: CGFloat
    let isActive: Bool
    let activeBackground: Color
    let activeForeground: Color
    let action: () -> Void

    @State private var isHovered = false

    private var fillColor: Color {
        if isActive {
            return activeBackground
        }
        return isHovered ? LiveTheme.borderSubtle : LiveTheme.controlBackground
    }

    private var foregroundColor: Color {
        isActive ? activeForeground : LiveTheme.textPrimary
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(font)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(fillColor)
                )
                .foregroundStyle(foregroundColor)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.14), value: isActive)
        .animation(.easeInOut(duration: 0.14), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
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
                            isDragging ? LiveTheme.accentGreen : (isLocked ? LiveTheme.borderSubtle : LiveTheme.borderStrong),
                            lineWidth: isDragging ? 1.5 : 1
                        )
                )

            if abs(gainDB) > 0.1 {
                let startFrac = gainDB >= 0 ? 0.5 : normalized
                let endFrac = gainDB >= 0 ? normalized : 0.5
                Circle()
                    .trim(from: CGFloat(startFrac * 0.75), to: CGFloat(endFrac * 0.75))
                    .stroke(
                        isLocked ? LiveTheme.textMuted : (gainDB > 0 ? LiveTheme.accentWarning : LiveTheme.accentGreen),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(135))
                    .padding(2)
            }

            Capsule()
                .fill(isLocked ? LiveTheme.textMuted : LiveTheme.textPrimary)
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
    @State private var isHovered = false

    private var capHeight: CGFloat { ConsoleFaderMath.faderCapHeight }

    var body: some View {
        GeometryReader { geo in
            let totalHeight = geo.size.height
            let usableHeight = ConsoleFaderMath.usableTravel(forHeight: totalHeight, capHeight: capHeight)
            let capCenterY = ConsoleFaderMath.yCoordinate(forLinearLevel: linearValue, totalHeight: totalHeight, capHeight: capHeight)
            let unityY = ConsoleFaderMath.yCoordinate(forDecibels: 0.0, totalHeight: totalHeight, capHeight: capHeight)
            let trackBottomY = totalHeight - capHeight * 0.5

            ZStack {
                // Carril superior gris oscuro alineado con el recorrido exacto
                Capsule()
                    .fill(LiveTheme.borderSubtle)
                    .frame(width: 5, height: max(4, usableHeight + 4))
                    .position(x: geo.size.width * 0.5, y: totalHeight * 0.5)

                // Marca discreta en 0 dB
                Rectangle()
                    .fill(LiveTheme.textSecondary.opacity(0.45))
                    .frame(width: 18, height: 1)
                    .position(x: geo.size.width * 0.5, y: unityY)

                // Carril inferior con el color del instrumento debajo del capuchón
                let fillHeight = max(0, trackBottomY - capCenterY)
                if fillHeight > 1 {
                    Capsule()
                        .fill(accentColor)
                        .frame(width: 5, height: fillHeight)
                        .position(x: geo.size.width * 0.5, y: trackBottomY - fillHeight * 0.5)
                }

                // Control deslizante blanco minimalista con línea central nítida de referencia exacta
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(LiveTheme.textPrimary.opacity(isHovered || isDragging ? 0.90 : 0.84))
                    .frame(width: 22, height: capHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(
                                isDragging ? LiveTheme.accentGreen : LiveTheme.canvasBackground.opacity(0.45),
                                lineWidth: isDragging ? 1.5 : 1
                            )
                    )
                    .overlay(
                        Rectangle()
                            .fill(LiveTheme.textPrimary)
                            .frame(width: 18, height: 2)
                    )
                    .position(x: geo.size.width * 0.5, y: capCenterY)
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovered = hovering
            }
            .animation(.easeInOut(duration: 0.14), value: isHovered)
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
    let isMuted: Bool
    let isSilencedByOtherSolo: Bool

    var body: some View {
        let rawLevel = meterStore.level(forTrackIndex: trackIndex)
        let level = LiveMixerView.effectiveMeterPeak(
            rawPeak: rawLevel,
            isMuted: isMuted,
            isSilencedByOtherSolo: isSilencedByOtherSolo
        )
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

/// Medidor post-fader aislado del maestro (único medidor real del motor): solo observa `meterStore` (E4).
private struct IsolatedMasterMeterBar: View {
    let meterStore: ConsoleMeterStore
    let height: CGFloat
    let isMuted: Bool

    var body: some View {
        let level = LiveMixerView.effectiveMeterPeak(
            rawPeak: meterStore.masterLevel,
            isMuted: isMuted
        )
        MeterBarVisual(
            linearPeak: level,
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
        let safePeak = (linearPeak.isFinite && linearPeak > 0.0005) ? linearPeak : 0.0
        let fillHeight = safePeak > 0.0
            ? ConsoleFaderMath.meterFillHeight(forLinearPeak: safePeak, totalHeight: height)
            : 0.0
        let zeroMarkYInBar = ConsoleFaderMath.yCoordinate(forDecibels: 0.0, totalHeight: height) - capHalf
        let clipLit = isClipped || MixerGainBounds.isOverZeroDB(safePeak)
        let clipHeight = max(5, capHalf - 1.5)

        ZStack(alignment: .top) {
            // Barra de medidor alineada exactamente de `y = capHalf` (+6 dB) a `y = height - capHalf` (-∞)
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(LiveTheme.controlBackground.opacity(0.65))
                    .frame(height: usable)

                if fillHeight > 0.5 {
                    // Bandas planas de nivel: verde hasta -3 dB, ámbar de -3 a 0 dB, rojo >= 0 dB
                    let minus3YInBar = ConsoleFaderMath.yCoordinate(forDecibels: -3.0, totalHeight: height) - capHalf
                    let redH = max(0, min(usable, zeroMarkYInBar))
                    let amberH = max(0, min(usable - redH, minus3YInBar - redH))
                    let greenH = max(0, usable - redH - amberH)

                    VStack(spacing: 0) {
                        Rectangle()
                            .fill(LiveTheme.accentDanger)
                            .frame(height: redH)
                        Rectangle()
                            .fill(LiveTheme.accentWarning)
                            .frame(height: amberH)
                        Rectangle()
                            .fill(LiveTheme.accentGreen)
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
                        .fill(LiveTheme.textPrimary.opacity(0.40))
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
                    .fill(clipLit ? LiveTheme.accentDanger : LiveTheme.controlBackground.opacity(0.65))
                    .frame(maxWidth: .infinity)
                    .frame(height: clipHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .strokeBorder(clipLit ? LiveTheme.textPrimary.opacity(0.75) : LiveTheme.borderSubtle, lineWidth: 0.75)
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
                                            .foregroundStyle(selected == option.assignment ? LiveTheme.accentGreen : LiveTheme.textMuted)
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
                                            .fill(selected == option.assignment ? LiveTheme.accentGreen.opacity(0.14) : LiveTheme.elevatedSurface)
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
                .tint(LiveTheme.accentGreen)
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
