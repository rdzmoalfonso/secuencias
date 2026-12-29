import AppKit
import SequenceCore
import SwiftUI

// MARK: - Regla de tiempo pura sobre la forma de onda (preparada para zoom futuro)

/// Una marca individual de la regla de tiempo sobre la forma de onda.
public struct WaveformRulerTick: Equatable, Sendable {
    /// Posición exacta en frames de audio desde el inicio de la canción.
    public let frame: Int64
    /// Posición en segundos desde el inicio de la canción.
    public let seconds: TimeInterval
    /// Posición horizontal normalizada en `[0, 1]` dentro del rango visible.
    public let normalizedX: Double
    /// Coordenada X en puntos dentro del ancho visible.
    public let x: CGFloat
    /// `true` para marcas mayores (candidatas a mostrar etiqueta de tiempo); `false` para marcas menores.
    public let isMajor: Bool
    /// Etiqueta formateada (`"0:00"`, `"1:00"`, `"0:30"`, `"1:00:00"`…), o `nil` en marcas menores o suprimidas para evitar solapamiento.
    public let label: String?
    /// Rectángulo estimado de la etiqueta dentro de `[0, width]` cuando `label != nil`.
    public let labelRect: CGRect?

    public init(
        frame: Int64,
        seconds: TimeInterval,
        normalizedX: Double,
        x: CGFloat,
        isMajor: Bool,
        label: String?,
        labelRect: CGRect?
    ) {
        self.frame = frame
        self.seconds = seconds
        self.normalizedX = normalizedX
        self.x = x
        self.isMajor = isMajor
        self.label = label
        self.labelRect = labelRect
    }
}

/// Cálculo puro de marcas y etiquetas para la regla de tiempo sobre la forma de onda.
/// Recibe el rango de frames visibles (`visibleStartFrame` a `visibleEndFrame`), la frecuencia de muestreo
/// y el ancho disponible, de modo que funcionará sin cambios al añadir zoom horizontal.
public enum WaveformTimeRuler {
    /// Intervalos candidatos en segundos para marcas mayores.
    public static let candidateMajorIntervals: [TimeInterval] = [
        1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800
    ]

    /// Separación mínima en puntos entre marcas mayores para que las etiquetas sean holgadas y nunca se encimen.
    public static let minimumMajorLabelSpacing: CGFloat = 72

    /// Separación mínima horizontal entre rectángulos de etiquetas adyacentes.
    public static let minimumLabelGap: CGFloat = 8

    /// Formatea segundos como `M:SS` (p. ej. `0:00`, `1:00`, `8:00`) o `H:MM:SS` si supera una hora.
    public static func formatTickTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let total = Int(clamped.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Calcula las marcas mayores y menores de la regla para el rango visible `[visibleStartFrame, visibleEndFrame]`.
    /// Devuelve `[]` si la duración visible es `<= 0`, la frecuencia no es válida o el ancho es `<= 0`.
    public static func computeTicks(
        visibleStartFrame: Int64,
        visibleEndFrame: Int64,
        sampleRate: Double,
        width: CGFloat,
        minimumLabelSpacing: CGFloat = minimumMajorLabelSpacing
    ) -> [WaveformRulerTick] {
        guard visibleEndFrame > visibleStartFrame,
              sampleRate.isFinite,
              sampleRate > 0,
              width.isFinite,
              width > 0 else {
            return []
        }

        let visibleFrames = Double(visibleEndFrame - visibleStartFrame)
        let startSeconds = Double(visibleStartFrame) / sampleRate
        let endSeconds = Double(visibleEndFrame) / sampleRate
        let visibleDuration = visibleFrames / sampleRate
        guard visibleDuration > 0 else { return [] }

        let pixelsPerSecond = Double(width) / visibleDuration
        guard pixelsPerSecond.isFinite, pixelsPerSecond > 0 else { return [] }

        let effectiveMinSpacing = max(36.0, Double(minimumLabelSpacing))
        let majorInterval = selectMajorInterval(
            pixelsPerSecond: pixelsPerSecond,
            minimumSpacing: effectiveMinSpacing
        )
        let minorDivisions = selectMinorDivisions(
            majorInterval: majorInterval,
            pixelsPerSecond: pixelsPerSecond
        )
        let minorInterval = majorInterval / Double(minorDivisions)

        let firstStep = Int(ceil((startSeconds - 1e-9) / minorInterval))
        let lastStep = Int(floor((endSeconds + 1e-9) / minorInterval))
        guard firstStep <= lastStep else { return [] }

        var ticks: [WaveformRulerTick] = []
        ticks.reserveCapacity(min(2_000, lastStep - firstStep + 1))

        var lastLabelRightX: CGFloat = -.greatestFiniteMagnitude
        let labelHeight: CGFloat = 13

        for step in firstStep...lastStep {
            let seconds = Double(step) * minorInterval
            let frame = Int64((seconds * sampleRate).rounded())
            guard frame >= visibleStartFrame, frame <= visibleEndFrame else { continue }

            let normX = max(0.0, min(1.0, Double(frame - visibleStartFrame) / visibleFrames))
            let x = CGFloat(normX) * width
            let isMajor = (step % minorDivisions == 0)

            var label: String?
            var labelRect: CGRect?

            if isMajor {
                let text = formatTickTime(seconds)
                let estWidth = estimatedLabelWidth(for: text)
                let preferredLeft = x + 3
                let minAllowedLeft = lastLabelRightX + minimumLabelGap

                if preferredLeft >= minAllowedLeft, preferredLeft + estWidth <= width - 2 {
                    label = text
                    let rect = CGRect(x: preferredLeft, y: 0, width: estWidth, height: labelHeight)
                    labelRect = rect
                    lastLabelRightX = rect.maxX
                } else {
                    // Si está cerca del borde derecho, alinear a la derecha solo si no se encima con la etiqueta previa.
                    let rightAlignedLeft = width - estWidth - 2
                    if rightAlignedLeft >= max(2, minAllowedLeft), rightAlignedLeft + estWidth <= width {
                        label = text
                        let rect = CGRect(x: rightAlignedLeft, y: 0, width: estWidth, height: labelHeight)
                        labelRect = rect
                        lastLabelRightX = rect.maxX
                    }
                }
            }

            ticks.append(
                WaveformRulerTick(
                    frame: frame,
                    seconds: seconds,
                    normalizedX: normX,
                    x: x,
                    isMajor: isMajor,
                    label: label,
                    labelRect: labelRect
                )
            )
        }

        return ticks
    }

    private static func selectMajorInterval(pixelsPerSecond: Double, minimumSpacing: Double) -> TimeInterval {
        for candidate in candidateMajorIntervals {
            if candidate * pixelsPerSecond >= minimumSpacing {
                return candidate
            }
        }
        var interval = candidateMajorIntervals.last ?? 1800
        var guardCount = 0
        while interval * pixelsPerSecond < minimumSpacing && guardCount < 16 {
            interval *= 2
            guardCount += 1
        }
        return interval
    }

    private static func selectMinorDivisions(majorInterval: TimeInterval, pixelsPerSecond: Double) -> Int {
        let preferred: [Int]
        switch Int(majorInterval.rounded()) {
        case 1:
            preferred = [2]
        case 2:
            preferred = [2]
        case 5:
            preferred = [5]
        case 10:
            preferred = [5, 2]
        case 15:
            preferred = [3]
        case 30:
            preferred = [3, 2]
        default:
            preferred = [4, 2]
        }

        let minMinorSpacing = 14.0
        for count in preferred {
            if (majorInterval / Double(count)) * pixelsPerSecond >= minMinorSpacing {
                return count
            }
        }
        return 1
    }

    /// Ancho conservador en puntos para texto de 11 pt con dígitos tabulares (sin dependencia de AppKit).
    private static func estimatedLabelWidth(for text: String) -> CGFloat {
        max(32, CGFloat(text.count) * 7.2 + 6)
    }
}

// MARK: - Vista principal de regla, franja de indicaciones, forma de onda y barra de acciones

/// Regla de tiempo, franja dedicada de indicaciones (hasta 2 filas + abreviación + grupos «+N»),
/// forma de onda dual (gris pendiente + verde menta reproducida con máscara aislada sin redibujar)
/// con cabezal blanco de 2 pt y `cueActionsToolbar` (solo en Modo edición).
/// Ninguna vista grande observa `store.playbackPosition`: solo las subvistas aisladas de máscara,
/// cabezal, estado de salto/fade, seguimiento de página y puente de indicación actual/próxima.
public struct WaveformTimelineView: View {
    @Bindable var store: AppSessionStore
    let metrics: LiveLayoutMetrics
    /// Falso mientras un panel tapa la onda: la rueda debe mover el panel, no el zoom.
    let isGestureInputEnabled: Bool
    @State private var isDragging = false
    @State private var dragNormalizedPosition: Double?
    @State private var draggingCueID: UUID?
    @State private var draggingCueFrame: Int64?
    @State private var showCueWarningsPopover = false
    @State private var viewport: WaveformViewport = .empty
    @State private var viewportSongID: UUID?
    @State private var isFollowPausedByManualScroll = false
    @State private var isDraggingScrollbar = false

    public init(
        store: AppSessionStore,
        metrics: LiveLayoutMetrics = .minimumCompact(),
        isGestureInputEnabled: Bool = true
    ) {
        self.store = store
        self.metrics = metrics
        self.isGestureInputEnabled = isGestureInputEnabled
    }

    private var effectiveViewport: WaveformViewport {
        guard let song = store.currentSong else { return .empty }
        if viewportSongID == song.id
            && viewport.durationFrames == song.durationFrames
            && viewport.sampleRate == song.sampleRate {
            return viewport
        }
        return .full(durationFrames: song.durationFrames, sampleRate: song.sampleRate)
    }

    private var displayedWaveform: SongWaveformData? {
        if effectiveViewport.isZoomed,
           let detail = store.activeDetailWaveform,
           detail.songID == store.currentSong?.id {
            return detail
        }
        return store.activeWaveform
    }

    public var body: some View {
        let activeViewport = effectiveViewport
        let cues = store.activeCueDocument?.cues ?? []
        let hasCues = !cues.isEmpty
        let warnings = store.activeCuePlan?.warnings ?? []
        let reservedCueHeight: CGFloat = hasCues ? CueMarkerLayout.singleRowStripHeight : 0

        VStack(spacing: metrics.waveformInnerSpacing) {
            // Regla de tiempo + franja dedicada de indicaciones + forma de onda dual + cabezal blanco
            GeometryReader { geometry in
                let width = max(1, geometry.size.width)
                let rulerHeight = LiveLayoutMetrics.waveformRulerHeight
                let cueStripHeight = computedCueStripHeight(
                    cues: cues,
                    warnings: warnings,
                    viewport: activeViewport,
                    width: width
                )
                let waveformInnerHeight = max(1, geometry.size.height - rulerHeight - 1 - cueStripHeight)

                VStack(spacing: 0) {
                    WaveformTimeRulerView(
                        song: store.currentSong,
                        viewport: activeViewport,
                        width: width,
                        height: rulerHeight
                    )
                    .frame(width: width, height: rulerHeight)
                    .contentShape(Rectangle())
                    .gesture(seekDragGesture(viewport: activeViewport, width: width))

                    Rectangle()
                        .fill(LiveTheme.borderSubtle)
                        .frame(height: 1)

                    if let song = store.currentSong, hasCues, cueStripHeight > 0 {
                        IsolatedCueStripView(
                            store: store,
                            positionStore: store.playbackPosition,
                            song: song,
                            cues: cues,
                            warnings: warnings,
                            viewport: activeViewport,
                            width: width,
                            stripHeight: cueStripHeight,
                            draggingCueID: $draggingCueID,
                            draggingCueFrame: $draggingCueFrame
                        )
                        .frame(width: width, height: cueStripHeight)
                        .background(LiveTheme.canvasBackground)
                    }

                    ZStack {
                        LiveTheme.canvasBackground

                        if let song = store.currentSong {
                            // 1) Forma de onda pendiente en gris (estática, no observa `playbackPosition`).
                            StaticWaveformCanvas(
                                songID: song.id,
                                durationFrames: song.durationFrames,
                                trimStartFrame: song.trimStartFrame,
                                trimEndFrame: song.trimEndFrame,
                                waveform: displayedWaveform,
                                beatGrid: store.activeCueDocument?.beatGrid,
                                viewport: activeViewport,
                                variant: .pending
                            )
                            .equatable()

                            // 2) Forma de onda reproducida en verde menta: la misma onda estática, recortada
                            // por un contenedor aislado cuyo ancho sigue al cabezal (sin máscara ni redibujo).
                            IsolatedPlayedWaveformClip(
                                positionStore: store.playbackPosition,
                                song: song,
                                viewport: activeViewport,
                                width: width,
                                height: waveformInnerHeight,
                                dragNormalizedPosition: dragNormalizedPosition,
                                content: StaticWaveformCanvas(
                                    songID: song.id,
                                    durationFrames: song.durationFrames,
                                    trimStartFrame: song.trimStartFrame,
                                    trimEndFrame: song.trimEndFrame,
                                    waveform: displayedWaveform,
                                    beatGrid: store.activeCueDocument?.beatGrid,
                                    viewport: activeViewport,
                                    variant: .played
                                )
                            )

                            // 3) Líneas verticales finas y de bajo contraste en el punto exacto de cada indicación.
                            if hasCues {
                                IsolatedCueGuideLinesOverlay(
                                    positionStore: store.playbackPosition,
                                    song: song,
                                    cues: cues,
                                    viewport: activeViewport,
                                    width: width,
                                    height: waveformInnerHeight,
                                    selectedCueID: store.selectedCueID,
                                    draggingCueID: draggingCueID,
                                    draggingCueFrame: draggingCueFrame
                                )
                            }

                            // 4) Cabezal blanco de 2 pt con triángulo invertido arriba, sin sombras.
                            IsolatedPlayheadOverlay(
                                positionStore: store.playbackPosition,
                                song: song,
                                viewport: activeViewport,
                                dragNormalizedPosition: dragNormalizedPosition
                            )

                            // 5) Seguimiento automático de página con zoom (activo en Edición y En vivo).
                            IsolatedPlayheadFollowObserver(
                                positionStore: store.playbackPosition,
                                viewport: activeViewport,
                                isEnabled: !isFollowPausedByManualScroll
                                    && !isDragging
                                    && draggingCueID == nil
                                    && !isDraggingScrollbar,
                                onAdvancePage: { nextViewport in
                                    viewportSongID = song.id
                                    viewport = nextViewport
                                }
                            )
                        } else {
                            Text("Importa una canción o agrégala al setlist para ver su forma de onda")
                                .font(LiveTypography.bodySmallRegular)
                                .foregroundStyle(LiveTheme.textMuted)
                                .lineLimit(1)
                        }

                        if store.isLoadingWaveform && store.currentSong != nil {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Generando forma de onda…")
                                    .font(LiveTypography.microMedium)
                                    .foregroundStyle(LiveTheme.textSecondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(LiveTheme.panelBackground.opacity(0.92))
                            .overlay(
                                Rectangle()
                                    .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                            )
                        }
                    }
                    .frame(width: width, height: waveformInnerHeight)
                    .overlay(alignment: .top) {
                        IsolatedWaveformStatus(
                            positionStore: store.playbackPosition,
                            song: store.currentSong,
                            dragNormalizedPosition: isDragging ? dragNormalizedPosition : nil
                        )
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if store.isLiveModeActive && activeViewport.isZoomed {
                            Button {
                                resetViewportToFull()
                            } label: {
                                Text("Ver todo")
                                    .font(LiveTypography.microSemibold)
                                    .foregroundStyle(LiveTheme.textPrimary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(LiveTheme.panelBackground.opacity(0.92))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 8)
                            .padding(.bottom, 12)
                            .help("Ver la canción completa")
                            .accessibilityLabel("Ver todo")
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if activeViewport.isZoomed {
                            WaveformViewportScrollbar(
                                viewport: activeViewport,
                                width: width,
                                isDragging: $isDraggingScrollbar,
                                onViewportChange: { next in
                                    applyViewport(next, manualScroll: true)
                                }
                            )
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(seekDragGesture(viewport: activeViewport, width: width))
                }
                .background(
                    WaveformEventMonitorOverlay(
                        isEnabled: isGestureInputEnabled && store.currentSong != nil,
                        isZoomed: activeViewport.isZoomed,
                        onZoom: { factor, anchorX, viewWidth in
                            let current = effectiveViewport
                            let next = current.zoomed(by: factor, anchorX: anchorX, width: viewWidth)
                            if next != current {
                                applyViewport(next, manualScroll: false)
                            }
                        },
                        onPan: { deltaPoints, viewWidth in
                            let current = effectiveViewport
                            guard current.isZoomed else { return }
                            let next = current.panned(byViewportShiftX: deltaPoints, width: viewWidth)
                            if next != current {
                                applyViewport(next, manualScroll: true)
                            }
                        }
                    )
                )
            }
            .frame(
                minHeight: metrics.waveformHeight + LiveLayoutMetrics.waveformRulerHeight + reservedCueHeight,
                idealHeight: metrics.waveformHeight + LiveLayoutMetrics.waveformRulerHeight + reservedCueHeight,
                maxHeight: .infinity
            )

            // En Modo en vivo no se dibuja la barra de herramientas de edición (el zoom sigue accesible por rueda y gestos).
            if !store.isLiveModeActive {
                Rectangle()
                    .fill(LiveTheme.borderSubtle)
                    .frame(height: 1)

                cueActionsToolbar
                    .frame(height: metrics.cueToolbarHeight)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, metrics.waveformCardPadding)
        .overlay(alignment: .bottomTrailing) {
            if !store.isLiveModeActive && showCueWarningsPopover && !warnings.isEmpty {
                cueWarningsPanel(warnings)
                    .padding(.trailing, 12)
                    .padding(.bottom, metrics.cueToolbarHeight + metrics.waveformCardPadding + 6)
            }
        }
        .onChange(of: store.currentSong?.id) { _, _ in
            resetViewportToFull()
        }
        .onChange(of: store.currentSong?.durationFrames) { _, _ in
            resetViewportToFull()
        }
        .onChange(of: store.isLiveModeActive) { _, isLive in
            if isLive {
                showCueWarningsPopover = false
            }
        }
        .onChange(of: store.playbackNavigationRevision) { _, _ in
            isFollowPausedByManualScroll = false
        }
    }

    private func computedCueStripHeight(
        cues: [CueEvent],
        warnings: [CueScheduleWarning],
        viewport: WaveformViewport,
        width: CGFloat
    ) -> CGFloat {
        guard store.currentSong != nil, !cues.isEmpty, viewport.durationFrames > 0, viewport.visibleFrameCount > 0 else {
            return 0
        }
        let warningIDs = Set(warnings.map(\.primaryCueID))
        let visibleInputs = CueStripInputBuilder.buildInputs(
            cues: cues,
            viewport: viewport,
            width: width,
            warningCueIDs: warningIDs,
            selectedCueID: store.selectedCueID,
            draggingCueID: draggingCueID,
            draggingCueFrame: draggingCueFrame,
            highlight: .empty,
            displayName: { store.cueDisplayName(for: $0) },
            isMissingRecording: { store.isCueMissingRecording($0) }
        )
        if visibleInputs.isEmpty {
            return CueMarkerLayout.singleRowStripHeight
        }
        return CueMarkerLayout.requiredStripHeight(inputs: visibleInputs, containerWidth: width)
    }

    private func seekDragGesture(viewport activeViewport: WaveformViewport, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard store.currentSong != nil,
                      draggingCueID == nil,
                      !isDraggingScrollbar else { return }
                isDragging = true
                dragNormalizedPosition = activeViewport.normalizedSongProgress(
                    forX: value.location.x,
                    width: width
                )
            }
            .onEnded { value in
                guard store.currentSong != nil,
                      draggingCueID == nil,
                      !isDraggingScrollbar else { return }
                let norm = activeViewport.normalizedSongProgress(
                    forX: value.location.x,
                    width: width
                )
                isDragging = false
                dragNormalizedPosition = nil
                Task {
                    await store.seek(toNormalizedProgress: norm)
                }
            }
    }

    private func resetViewportToFull() {
        isFollowPausedByManualScroll = false
        isDraggingScrollbar = false
        if let song = store.currentSong {
            viewportSongID = song.id
            viewport = .full(durationFrames: song.durationFrames, sampleRate: song.sampleRate)
        } else {
            viewportSongID = nil
            viewport = .empty
        }
    }

    private func applyViewport(_ next: WaveformViewport, manualScroll: Bool) {
        guard let song = store.currentSong else { return }
        viewportSongID = song.id
        viewport = next
        // Al desplazarse, o al acercar una zona sin el cabezal, no regresar de golpe a lo que suena.
        if store.engineState.transportState.isActivelyPlaying,
           manualScroll || !next.contains(frame: store.playbackPosition.currentFrame) {
            isFollowPausedByManualScroll = true
        }
        if next.isZoomed && !store.isLiveModeActive {
            store.requestDetailWaveformForCurrentSong()
        }
    }

    private func buttonZoomAnchorNormalizedX(for current: WaveformViewport) -> Double {
        let headFrame = store.playbackPosition.currentFrame
        if current.contains(frame: headFrame), current.visibleFrameCount > 0 {
            let ratio = Double(headFrame - current.visibleStartFrame) / Double(current.visibleFrameCount)
            return max(0.0, min(1.0, ratio))
        }
        return 0.5
    }

    private func zoomByButton(factor: Double) {
        guard store.currentSong != nil else { return }
        let current = effectiveViewport
        let anchorNorm = buttonZoomAnchorNormalizedX(for: current)
        let next = current.zoomed(by: factor, anchorNormalizedX: anchorNorm)
        if next != current {
            applyViewport(next, manualScroll: false)
        }
    }

    // MARK: - Barra de acciones de indicaciones (conserva el nombre `cueActionsToolbar`)

    private var cueActionsToolbar: some View {
        let warnings = store.activeCuePlan?.warnings ?? []
        let beatGrid = store.activeCueDocument?.beatGrid
        let needsDownbeat = (beatGrid?.source == .detectedFromClick && beatGrid?.isDownbeatConfirmed == false)

        return HStack(spacing: 8) {
            Button {
                store.isAddingNewCuePresented = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Indicación")
                        .font(LiveTypography.microBold)
                }
                .foregroundStyle(LiveTheme.accentPlay)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.currentSong == nil)
            .opacity(store.currentSong == nil ? 0.4 : 1.0)
            .help("Agregar indicación o conteo en la posición actual (detenida o sonando)")

            if store.copiedCueEvent != nil {
                toolbarSeparator

                Button {
                    Task { _ = await store.pasteCopiedCueAtCurrentPosition() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Pegar")
                            .font(LiveTypography.microSemibold)
                    }
                    .foregroundStyle(LiveTheme.textSecondary)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.currentSong == nil)
                .opacity(store.currentSong == nil ? 0.4 : 1.0)
                .help("Pegar indicación copiada en la posición actual")
            }

            toolbarSeparator

            Button {
                Task { await store.undoCues() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Deshacer")
                        .font(LiveTypography.microSemibold)
                }
                .foregroundStyle(LiveTheme.textSecondary)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!store.canUndoCues)
            .opacity(store.canUndoCues ? 1.0 : 0.4)
            .help("Deshacer cambio en indicaciones")

            toolbarSeparator

            Button {
                Task { await store.redoCues() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Rehacer")
                        .font(LiveTypography.microSemibold)
                }
                .foregroundStyle(LiveTheme.textSecondary)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!store.canRedoCues)
            .opacity(store.canRedoCues ? 1.0 : 0.4)
            .help("Rehacer cambio en indicaciones")

            toolbarSeparator

            Button {
                store.isPulseSetupSheetPresented = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "metronome")
                        .font(.system(size: 11, weight: .semibold))
                    Text(needsDownbeat ? "Pulso (Confirmar «1»)" : "Pulso")
                        .font(LiveTypography.microSemibold)
                }
                .foregroundStyle(needsDownbeat ? LiveTheme.accentWarning : LiveTheme.textSecondary)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.currentSong == nil)
            .opacity(store.currentSong == nil ? 0.4 : 1.0)
            .help("Detectar pulso del click, elegir subdivisiones y confirmar tiempo «1»")

            toolbarSeparator

            Button {
                store.isVoiceManagerSheetPresented = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Voces")
                        .font(LiveTypography.microSemibold)
                }
                .foregroundStyle(LiveTheme.textSecondary)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Grabar o importar indicaciones propias y reemplazar/restaurar voces universales")

            Spacer(minLength: 8)

            // Controles compactos de zoom (solo en modo edición, antes de avisos)
            let currentViewport = effectiveViewport
            HStack(spacing: 4) {
                if currentViewport.isZoomed {
                    Button {
                        resetViewportToFull()
                    } label: {
                        Text("Ver todo")
                            .font(LiveTypography.microSemibold)
                            .foregroundStyle(LiveTheme.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .overlay(
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Ver la canción completa")
                    .accessibilityLabel("Ver todo")
                }

                Button {
                    zoomByButton(factor: 0.5)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(LiveTheme.textSecondary)
                        .frame(width: 20, height: 18)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!currentViewport.isZoomed || store.currentSong == nil)
                .opacity((currentViewport.isZoomed && store.currentSong != nil) ? 1.0 : 0.35)
                .help("Alejar forma de onda")
                .accessibilityLabel("Alejar forma de onda")

                Button {
                    zoomByButton(factor: 2.0)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(LiveTheme.textSecondary)
                        .frame(width: 20, height: 18)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!currentViewport.canZoomIn || store.currentSong == nil)
                .opacity((currentViewport.canZoomIn && store.currentSong != nil) ? 1.0 : 0.35)
                .help("Acercar forma de onda")
                .accessibilityLabel("Acercar forma de onda")
            }

            if store.isRenderingCueTrack || store.hasPendingCueReloadOnStop || !warnings.isEmpty {
                toolbarSeparator
            }

            if store.isRenderingCueTrack {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text("Generando pista…")
                        .font(LiveTypography.microMedium)
                        .foregroundStyle(LiveTheme.textSecondary)
                }
            } else if store.hasPendingCueReloadOnStop {
                Text("Se aplicará al pausar o detener")
                    .font(LiveTypography.microBold)
                    .foregroundStyle(LiveTheme.accentWarning)
                    .lineLimit(1)
            }

            if !warnings.isEmpty {
                Button {
                    showCueWarningsPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                        Text("\(warnings.count) \(warnings.count == 1 ? "aviso" : "avisos")")
                            .font(LiveTypography.microBold)
                    }
                    .foregroundStyle(LiveTheme.accentWarning)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Avisos completos dibujados dentro de la ventana: nunca se cortan por la derecha aunque no esté a pantalla completa.
    private func cueWarningsPanel(_ warnings: [CueScheduleWarning]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Avisos de indicaciones")
                    .font(LiveTypography.bodyBold)
                    .foregroundStyle(LiveTheme.textPrimary)
                Spacer()
                Button {
                    showCueWarningsPopover = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textSecondary)
                        .frame(width: 24, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cerrar avisos")
            }
            if warnings.count > 3 {
                ScrollView { cueWarningsList(warnings) }
                    .frame(height: 130)
            } else {
                cueWarningsList(warnings)
            }
        }
        .padding(12)
        .frame(width: 400)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LiveTheme.elevatedSurface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(LiveTheme.borderStrong, lineWidth: 1))
        .contentShape(Rectangle())
    }

    private func cueWarningsList(_ warnings: [CueScheduleWarning]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(warnings) { warning in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(LiveTheme.accentWarning)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(warning.messageES)
                            .font(LiveTypography.bodySmallRegular)
                            .foregroundStyle(LiveTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !store.isLiveModeActive,
                           case .startsBeforeSongBeginning(let cueID, _, _, let suggested?, _) = warning {
                            Button {
                                Task {
                                    await store.applySuggestedLeadIn(suggested, forCueID: cueID)
                                    showCueWarningsPopover = false
                                }
                            } label: {
                                Text("Aplicar «\(suggested.displayNameES)»")
                                    .font(LiveTypography.microSemibold)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(LiveTheme.accentWarning)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var toolbarSeparator: some View {
        Rectangle()
            .fill(LiveTheme.borderSubtle)
            .frame(width: 1, height: 14)
    }
}

// MARK: - Vista de regla de tiempo estática sobre la onda

private struct WaveformTimeRulerView: View {
    let song: Song?
    let viewport: WaveformViewport
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        let ticks: [WaveformRulerTick] = {
            guard let song, song.durationFrames > 0, viewport.visibleFrameCount > 0 else { return [] }
            return WaveformTimeRuler.computeTicks(
                visibleStartFrame: viewport.visibleStartFrame,
                visibleEndFrame: viewport.visibleEndFrame,
                sampleRate: song.sampleRate,
                width: width
            )
        }()

        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                let h = size.height
                for tick in ticks {
                    let tickH: CGFloat = tick.isMajor ? 7 : 4
                    var path = Path()
                    path.move(to: CGPoint(x: tick.x, y: h - tickH))
                    path.addLine(to: CGPoint(x: tick.x, y: h))
                    context.stroke(
                        path,
                        with: .color(
                            tick.isMajor
                                ? LiveTheme.textSecondary.opacity(0.45)
                                : LiveTheme.textMuted.opacity(0.28)
                        ),
                        lineWidth: 1
                    )
                }
            }

            ForEach(Array(ticks.enumerated()), id: \.offset) { _, tick in
                if let label = tick.label, let rect = tick.labelRect {
                    Text(label)
                        .font(LiveTypography.microNumeric)
                        .foregroundStyle(LiveTheme.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                        .position(x: rect.minX + rect.width * 0.5, y: height * 0.40)
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

// MARK: - Constructor auxiliar de entradas de franja de indicaciones

private enum CueStripInputBuilder {
    static func buildInputs(
        cues: [CueEvent],
        viewport: WaveformViewport,
        width: CGFloat,
        warningCueIDs: Set<UUID>,
        selectedCueID: UUID?,
        draggingCueID: UUID?,
        draggingCueFrame: Int64?,
        highlight: CuePlaybackHighlight,
        displayName: (CueEvent) -> String,
        isMissingRecording: (CueEvent) -> Bool
    ) -> [CueStripLayoutInput] {
        guard viewport.durationFrames > 0, viewport.visibleFrameCount > 0, width > 0 else { return [] }
        return cues.compactMap { cue in
            let isBeingDragged = (draggingCueID == cue.id)
            let effectiveFrame = isBeingDragged ? (draggingCueFrame ?? cue.targetFrame) : cue.targetFrame
            if !isBeingDragged && !viewport.contains(frame: effectiveFrame) {
                return nil
            }
            let x = max(0, min(width, viewport.x(forFrame: effectiveFrame, width: width)))
            return CueStripLayoutInput(
                id: cue.id,
                anchorX: x,
                fullLabel: displayName(cue),
                role: CueVisualRole.classify(phrase: cue.phrase),
                isCurrent: highlight.currentCueID == cue.id,
                isNext: highlight.nextCueID == cue.id,
                isPast: highlight.pastCueIDs.contains(cue.id),
                isSelected: selectedCueID == cue.id,
                hasWarning: warningCueIDs.contains(cue.id),
                isMissingRecording: isMissingRecording(cue),
                isPinned: isBeingDragged
            )
        }
    }
}

// MARK: - Franja aislada de indicaciones (caché por cruce de indicación)

@MainActor
private final class CueStripRenderCache {
    struct CacheKey: Equatable {
        let songID: UUID
        let cues: [CueEvent]
        let warningCueIDs: Set<UUID>
        let viewport: WaveformViewport
        let width: CGFloat
        let selectedCueID: UUID?
        let voiceLibrary: CueVoiceLibrary
        let hasUniversalPack: Bool
        let draggingCueID: UUID?
        let draggingCueFrame: Int64?
        let highlight: CuePlaybackHighlight
    }

    var lastKey: CacheKey?
    var lastLayout: CueStripLayoutResult = .empty
    var lastCueFramesByID: [UUID: Int64] = [:]
}

/// Subvista aislada que observa `positionStore.currentFrame` únicamente para detectar si cambió
/// la indicación actual o la próxima. En los sondeos intermedios de 50 ms donde no se cruzó ninguna
/// indicación, devuelve el acomodo en caché y omite por completo recomputar `CueMarkerLayout` y
/// redibujar las etiquetas.
private struct IsolatedCueStripView: View {
    @Bindable var store: AppSessionStore
    let positionStore: PlaybackPositionStore
    let song: Song
    let cues: [CueEvent]
    let warnings: [CueScheduleWarning]
    let viewport: WaveformViewport
    let width: CGFloat
    let stripHeight: CGFloat
    @Binding var draggingCueID: UUID?
    @Binding var draggingCueFrame: Int64?

    @State private var cache = CueStripRenderCache()
    @State private var draggingCueStartFrame: Int64?

    /// Acomodo vigente: sale de la caché mientras no se cruce una indicación ni cambie nada visible.
    private func resolvedStrip() -> (layout: CueStripLayoutResult, cueFramesByID: [UUID: Int64]) {
        let currentFrame = positionStore.currentFrame
        let highlight = CuePlaybackHighlight.compute(
            cues: cues,
            currentFrame: currentFrame,
            sampleRate: song.sampleRate
        )
        let warningCueIDs = Set(warnings.map(\.primaryCueID))
        let cacheKey = CueStripRenderCache.CacheKey(
            songID: song.id,
            cues: cues,
            warningCueIDs: warningCueIDs,
            viewport: viewport,
            width: width,
            selectedCueID: store.selectedCueID,
            voiceLibrary: store.voiceLibrary,
            hasUniversalPack: store.universalCuePack != nil,
            draggingCueID: draggingCueID,
            draggingCueFrame: draggingCueFrame,
            highlight: highlight
        )

        if cache.lastKey == cacheKey {
            return (cache.lastLayout, cache.lastCueFramesByID)
        }
        let inputs = CueStripInputBuilder.buildInputs(
            cues: cues,
            viewport: viewport,
            width: width,
            warningCueIDs: warningCueIDs,
            selectedCueID: store.selectedCueID,
            draggingCueID: draggingCueID,
            draggingCueFrame: draggingCueFrame,
            highlight: highlight,
            displayName: { store.cueDisplayName(for: $0) },
            isMissingRecording: { store.isCueMissingRecording($0) }
        )
        let computed = CueMarkerLayout.computeStrip(inputs: inputs, containerWidth: width)
        let computedFramesByID = Dictionary(uniqueKeysWithValues: cues.map { cue in
            let frame = (draggingCueID == cue.id) ? (draggingCueFrame ?? cue.targetFrame) : cue.targetFrame
            return (cue.id, frame)
        })
        cache.lastKey = cacheKey
        cache.lastLayout = computed
        cache.lastCueFramesByID = computedFramesByID
        return (computed, computedFramesByID)
    }

    /// Las acciones leen la indicación vigente del documento: `CueStripContentView` es `Equatable`, así que
    /// sus cierres pueden ser de un redibujo anterior y nunca deben llevar una copia de la indicación.
    private func liveCue(_ id: UUID) -> CueEvent? {
        store.activeCueDocument?.cues.first { $0.id == id }
    }

    var body: some View {
        let strip = resolvedStrip()

        CueStripContentView(
            layout: strip.layout,
            viewport: viewport,
            isLiveMode: store.isLiveModeActive,
            width: width,
            stripHeight: stripHeight,
            sampleRate: song.sampleRate,
            cueFramesByID: strip.cueFramesByID,
            onSelectCue: { cueID in
                store.selectedCueID = cueID
            },
            onEditCue: { cueID in
                guard !store.isLiveModeActive, let cue = liveCue(cueID) else { return }
                store.selectedCueID = cue.id
                store.editingCueEvent = cue
            },
            onOpenCue: { cueID in
                Task { await store.goToCueAndEdit(id: cueID) }
            },
            onCopyCue: { cueID in
                guard !store.isLiveModeActive else { return }
                store.copyCue(id: cueID)
            },
            onDuplicateCue: { cueID in
                guard !store.isLiveModeActive else { return }
                Task { _ = await store.duplicateCue(id: cueID) }
            },
            onDeleteCue: { cueID in
                guard !store.isLiveModeActive else { return }
                Task { await store.deleteCue(id: cueID) }
            },
            onDragChanged: { cueID, translationWidth in
                guard !store.isLiveModeActive, let cue = liveCue(cueID) else { return }
                if draggingCueID != cue.id {
                    draggingCueID = cue.id
                    draggingCueStartFrame = cue.targetFrame
                }
                let baseFrame = draggingCueStartFrame ?? cue.targetFrame
                let baseX = viewport.x(forFrame: baseFrame, width: width)
                let newX = max(0, min(width, baseX + translationWidth))
                draggingCueFrame = viewport.frame(forX: newX, width: width, clampedToSong: true)
            },
            onDragEnded: { cueID, translationWidth in
                guard !store.isLiveModeActive, let cue = liveCue(cueID) else { return }
                let baseFrame = draggingCueStartFrame ?? cue.targetFrame
                let baseX = viewport.x(forFrame: baseFrame, width: width)
                let newX = max(0, min(width, baseX + translationWidth))
                let frame = viewport.frame(forX: newX, width: width, clampedToSong: true)
                draggingCueID = nil
                draggingCueFrame = nil
                draggingCueStartFrame = nil
                let snap = !NSEvent.modifierFlags.contains(.option)
                Task {
                    await store.moveCue(id: cue.id, toFrame: frame, snapToBeat: snap)
                }
            }
        )
        .equatable()
    }
}

/// Contenido presentacional `Equatable` de la franja de indicaciones: solo se redibuja si cambia
/// el acomodo, el modo o el estado visual de alguna indicación.
private struct CueStripContentView: View, Equatable {
    private static let dragCoordinateSpace = "waveformCueStripDragSpace"

    let layout: CueStripLayoutResult
    let viewport: WaveformViewport
    let isLiveMode: Bool
    let width: CGFloat
    let stripHeight: CGFloat
    let sampleRate: Double
    let cueFramesByID: [UUID: Int64]
    let onSelectCue: (UUID) -> Void
    let onEditCue: (UUID) -> Void
    /// Doble clic: lleva la canción al punto de la indicación y abre su ventana.
    let onOpenCue: (UUID) -> Void
    let onCopyCue: (UUID) -> Void
    let onDuplicateCue: (UUID) -> Void
    let onDeleteCue: (UUID) -> Void
    let onDragChanged: (UUID, CGFloat) -> Void
    let onDragEnded: (UUID, CGFloat) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.layout == rhs.layout
            && lhs.viewport == rhs.viewport
            && lhs.isLiveMode == rhs.isLiveMode
            && lhs.width == rhs.width
            && lhs.stripHeight == rhs.stripHeight
            && lhs.sampleRate == rhs.sampleRate
            && lhs.cueFramesByID == rhs.cueFramesByID
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Líneas de ancla cortas dentro de la franja para enlazar visualmente cada etiqueta con su punto exacto en la onda.
            Canvas { context, size in
                for pill in layout.pills {
                    let topY = pill.rect.maxY
                    guard topY < size.height else { continue }
                    var p = Path()
                    p.move(to: CGPoint(x: pill.anchorX, y: topY))
                    p.addLine(to: CGPoint(x: pill.anchorX, y: size.height))
                    let color: Color = {
                        if pill.isSelected { return LiveTheme.accentGreen.opacity(0.55) }
                        if pill.isCurrent { return LiveTheme.accentGreen.opacity(0.42) }
                        if pill.isNext { return LiveTheme.accentNext.opacity(0.42) }
                        return LiveTheme.borderSubtle.opacity(pill.isPast ? 0.35 : 0.65)
                    }()
                    context.stroke(p, with: .color(color), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)

            ForEach(layout.pills) { pill in
                let timeSeconds = Double(cueFramesByID[pill.id] ?? 0) / max(1, sampleRate)
                CueStripPillView(
                    pill: pill,
                    formattedTime: TimeFormatting.mmss(timeSeconds),
                    isLiveMode: isLiveMode,
                    dragCoordinateSpace: Self.dragCoordinateSpace,
                    onSelect: { onSelectCue(pill.id) },
                    onEdit: { onEditCue(pill.id) },
                    onOpen: { onOpenCue(pill.id) },
                    onCopy: { onCopyCue(pill.id) },
                    onDuplicate: { onDuplicateCue(pill.id) },
                    onDelete: { onDeleteCue(pill.id) },
                    onDragChanged: { dx in onDragChanged(pill.id, dx) },
                    onDragEnded: { dx in onDragEnded(pill.id, dx) }
                )
            }

            ForEach(layout.groups) { group in
                CueStripGroupMenuView(
                    group: group,
                    isLiveMode: isLiveMode,
                    sampleRate: sampleRate,
                    cueFramesByID: cueFramesByID,
                    onSelectCue: onSelectCue,
                    onEditCue: onEditCue
                )
            }
        }
        .frame(width: width, height: stripHeight, alignment: .topLeading)
        .coordinateSpace(name: Self.dragCoordinateSpace)
    }
}

/// Etiqueta individual de una indicación en la franja dedicada.
private struct CueStripPillView: View {
    let pill: CueStripPill
    let formattedTime: String
    let isLiveMode: Bool
    let dragCoordinateSpace: String
    let onSelect: () -> Void
    let onEdit: () -> Void
    let onOpen: () -> Void
    let onCopy: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat) -> Void

    @State private var isHovered = false

    private var visualHeight: CGFloat {
        pill.role == .structural
            ? CueMarkerLayout.stripRowHeight
            : CueMarkerLayout.stripAuxiliaryPillHeight
    }

    private var fillColor: Color {
        if pill.isCurrent {
            return LiveTheme.accentGreen
        }
        if pill.isNext {
            return LiveTheme.accentNext
        }
        if pill.isPast {
            return pill.role == .structural
                ? LiveTheme.panelBackground
                : LiveTheme.canvasBackground
        }
        return pill.role == .structural
            ? LiveTheme.controlBackground
            : LiveTheme.panelBackground
    }

    private var textColor: Color {
        if pill.isCurrent || pill.isNext {
            return LiveTheme.canvasBackground
        }
        if pill.isPast {
            return pill.role == .structural
                ? LiveTheme.textMuted
                : LiveTheme.textMuted.opacity(0.84)
        }
        return pill.role == .structural
            ? LiveTheme.textPrimary
            : LiveTheme.textPrimary.opacity(0.88)
    }

    private var textFont: Font {
        if pill.isCurrent || pill.isNext {
            return LiveTypography.microSemibold
        }
        return pill.role == .structural
            ? LiveTypography.microMedium
            : LiveTypography.microRegular
    }

    private var borderColor: Color {
        if pill.isSelected {
            return (pill.isCurrent || pill.isNext) ? LiveTheme.textPrimary : LiveTheme.accentGreen
        }
        if pill.role == .auxiliary && !pill.isCurrent && !pill.isNext {
            return LiveTheme.borderSubtle.opacity(pill.isPast ? 0.55 : 0.85)
        }
        return Color.clear
    }

    private var borderWidth: CGFloat {
        if pill.isSelected { return 1.5 }
        if pill.role == .auxiliary && !pill.isCurrent && !pill.isNext { return 1 }
        return 0
    }

    private var helpText: String {
        var statusParts: [String] = []
        if pill.isCurrent { statusParts.append("Actual") }
        if pill.isNext { statusParts.append("Próxima") }
        if pill.isMissingRecording { statusParts.append("Falta grabar") }
        if pill.hasWarning { statusParts.append("Con aviso") }
        let statusSuffix = statusParts.isEmpty ? "" : " • \(statusParts.joined(separator: ", "))"
        let actionHint = isLiveMode
            ? "Bloqueado en Modo en vivo"
            : "Arrastra para mover (con Opción, sin ajustar al pulso) • Doble clic para ir a este punto y editar"
        return "\(pill.fullLabel) (\(formattedTime))\(statusSuffix) — \(actionHint)"
    }

    var body: some View {
        let isHighlighted = pill.isCurrent || pill.isNext
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)

        HStack(spacing: 3) {
            if pill.isMissingRecording {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isHighlighted ? LiveTheme.canvasBackground : LiveTheme.accentDanger)
            }
            if pill.hasWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isHighlighted ? LiveTheme.canvasBackground : LiveTheme.accentWarning)
            }
            Text(pill.displayLabel)
                .font(textFont)
                .foregroundStyle(textColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 5)
        .frame(width: pill.rect.width, height: visualHeight, alignment: .center)
        .background(
            shape
                .fill(fillColor)
                .overlay(
                    shape.fill(LiveTheme.textPrimary.opacity(isHovered && !isHighlighted ? 0.06 : 0))
                )
        )
        .overlay(
            shape.strokeBorder(borderColor, lineWidth: borderWidth)
        )
        .frame(width: pill.rect.width, height: pill.rect.height, alignment: .center)
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.15), value: pill.isCurrent)
        .animation(.easeInOut(duration: 0.15), value: pill.isNext)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel("\(pill.fullLabel), \(formattedTime)")
        .onTapGesture(count: 2) {
            guard !isLiveMode else { return }
            onOpen()
        }
        .onTapGesture(count: 1) {
            onSelect()
        }
        .gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .named(dragCoordinateSpace))
                .onChanged { value in
                    guard !isLiveMode else { return }
                    onDragChanged(value.translation.width)
                }
                .onEnded { value in
                    guard !isLiveMode else { return }
                    onDragEnded(value.translation.width)
                }
        )
        .contextMenu {
            if !isLiveMode {
                Button("Editar indicación…") { onEdit() }
                Button("Copiar") { onCopy() }
                Button("Duplicar") { onDuplicate() }
                Divider()
                Button("Borrar", role: .destructive) { onDelete() }
            } else {
                Text("Edición bloqueada en Modo en vivo")
            }
        }
        // Siempre al final: `position` ocupa toda la franja, y la ayuda, el menú contextual o el resaltado
        // aplicados después cubrirían las demás etiquetas (el clic lo recibía siempre la última).
        .position(x: pill.centerX, y: pill.centerY)
    }
}

/// Menú «+N» para indicaciones agrupadas cuando no caben en las 2 filas: lista todas y permite seleccionarlas.
private struct CueStripGroupMenuView: View {
    let group: CueStripGroup
    let isLiveMode: Bool
    let sampleRate: Double
    let cueFramesByID: [UUID: Int64]
    let onSelectCue: (UUID) -> Void
    let onEditCue: (UUID) -> Void

    @State private var isHovered = false

    private func memberTitle(_ member: CueStripLayoutInput) -> String {
        let frame = cueFramesByID[member.id] ?? 0
        let timeText = TimeFormatting.mmss(Double(frame) / max(1, sampleRate))
        var tags: [String] = []
        if member.isMissingRecording { tags.append("Falta grabar") }
        if member.hasWarning { tags.append("Aviso") }
        let suffix = tags.isEmpty ? "" : " · \(tags.joined(separator: ", "))"
        let prefix = member.isSelected ? "✓ " : ""
        return "\(prefix)\(member.fullLabel) · \(timeText)\(suffix)"
    }

    private var helpText: String {
        let names = group.members.map(\.fullLabel).joined(separator: ", ")
        return "\(group.count) indicaciones agrupadas: \(names) — Haz clic para ver y seleccionar"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)

        Menu {
            ForEach(group.members, id: \.id) { member in
                Button {
                    onSelectCue(member.id)
                } label: {
                    Text(memberTitle(member))
                }
            }

            Divider()

            if !isLiveMode {
                Menu("Editar indicación…") {
                    ForEach(group.members, id: \.id) { member in
                        Button(memberTitle(member)) {
                            onEditCue(member.id)
                        }
                    }
                }
            } else {
                Text("Edición bloqueada en Modo en vivo")
            }
        } label: {
            HStack(spacing: 3) {
                if group.hasMissingRecording {
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(LiveTheme.accentDanger)
                } else if group.hasWarning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(LiveTheme.accentWarning)
                }
                Text(group.badgeLabel)
                    .font(LiveTypography.microSemibold)
                    .foregroundStyle(LiveTheme.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 5)
            .frame(width: group.rect.width, height: group.rect.height, alignment: .center)
            .background(
                shape
                    .fill(LiveTheme.controlBackground)
                    .overlay(shape.fill(LiveTheme.textPrimary.opacity(isHovered ? 0.08 : 0)))
            )
            .overlay(
                shape.strokeBorder(
                    group.hasSelectedMember ? LiveTheme.accentGreen : LiveTheme.borderSubtle,
                    lineWidth: group.hasSelectedMember ? 1.5 : 1
                )
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: group.rect.width, height: group.rect.height)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel("Grupo de \(group.count) indicaciones")
        // Al final por el mismo motivo que en las etiquetas individuales.
        .position(x: group.centerX, y: group.centerY)
    }
}

// MARK: - Líneas verticales finas y de bajo contraste sobre la onda (aisladas)

private struct IsolatedCueGuideLinesOverlay: View {
    let positionStore: PlaybackPositionStore
    let song: Song
    let cues: [CueEvent]
    let viewport: WaveformViewport
    let width: CGFloat
    let height: CGFloat
    let selectedCueID: UUID?
    let draggingCueID: UUID?
    let draggingCueFrame: Int64?

    var body: some View {
        let highlight = CuePlaybackHighlight.compute(
            cues: cues,
            currentFrame: positionStore.currentFrame,
            sampleRate: song.sampleRate
        )

        CueGuideLinesCanvasView(
            cues: cues,
            viewport: viewport,
            width: width,
            height: height,
            highlight: highlight,
            selectedCueID: selectedCueID,
            draggingCueID: draggingCueID,
            draggingCueFrame: draggingCueFrame
        )
        .equatable()
    }
}

private struct CueGuideLinesCanvasView: View, Equatable {
    private enum LinePriority: Int {
        case past = 0
        case future = 1
        case next = 2
        case current = 3
        case selected = 4
        case dragging = 5
    }

    let cues: [CueEvent]
    let viewport: WaveformViewport
    let width: CGFloat
    let height: CGFloat
    let highlight: CuePlaybackHighlight
    let selectedCueID: UUID?
    let draggingCueID: UUID?
    let draggingCueFrame: Int64?

    var body: some View {
        Canvas { context, size in
            guard viewport.durationFrames > 0, viewport.visibleFrameCount > 0, size.width > 0 else { return }

            // Deduplicar por columna de 1 pt para que múltiples indicaciones en el mismo instante
            // no acumulen opacidad ni conviertan la línea guía en una barra brillante.
            var byPixel: [Int: (x: CGFloat, priority: LinePriority)] = [:]
            byPixel.reserveCapacity(cues.count)

            for cue in cues {
                let isDragging = (draggingCueID == cue.id)
                let frame = isDragging ? (draggingCueFrame ?? cue.targetFrame) : cue.targetFrame
                guard isDragging || viewport.contains(frame: frame) else { continue }
                let x = max(0, min(size.width, viewport.x(forFrame: frame, width: size.width)))

                let priority: LinePriority
                if isDragging {
                    priority = .dragging
                } else if selectedCueID == cue.id {
                    priority = .selected
                } else if highlight.currentCueID == cue.id {
                    priority = .current
                } else if highlight.nextCueID == cue.id {
                    priority = .next
                } else if highlight.pastCueIDs.contains(cue.id) {
                    priority = .past
                } else {
                    priority = .future
                }

                let bucket = Int(x.rounded())
                if let existing = byPixel[bucket] {
                    if priority.rawValue > existing.priority.rawValue {
                        byPixel[bucket] = (x, priority)
                    }
                } else {
                    byPixel[bucket] = (x, priority)
                }
            }

            for entry in byPixel.values {
                var path = Path()
                path.move(to: CGPoint(x: entry.x, y: 0))
                path.addLine(to: CGPoint(x: entry.x, y: size.height))

                let color: Color
                let lineWidth: CGFloat
                switch entry.priority {
                case .dragging:
                    color = LiveTheme.accentGreen.opacity(0.65)
                    lineWidth = 1.5
                case .selected:
                    color = LiveTheme.textPrimary.opacity(0.45)
                    lineWidth = 1.5
                case .current:
                    color = LiveTheme.accentGreen.opacity(0.32)
                    lineWidth = 1
                case .next:
                    color = LiveTheme.accentNext.opacity(0.32)
                    lineWidth = 1
                case .future:
                    color = LiveTheme.borderSubtle.opacity(0.75)
                    lineWidth = 1
                case .past:
                    color = LiveTheme.borderSubtle.opacity(0.42)
                    lineWidth = 1
                }

                context.stroke(path, with: .color(color), lineWidth: lineWidth)
            }
        }
        .frame(width: width, height: height)
        .allowsHitTesting(false)
    }
}

// MARK: - Subvistas aisladas de relojes, estado, forma de onda dual, máscara y cabezal

/// Relojes de la franja de controles: transcurrido y restante. Ancho fijo para que los botones no se muevan.
struct TransportClocksView: View {
    let positionStore: PlaybackPositionStore
    let song: Song?

    var body: some View {
        let elapsed = song == nil ? 0 : Double(positionStore.displayedElapsedSecond)
        let remaining = song == nil ? 0 : Double(positionStore.displayedRemainingSecond)
        let elapsedText = TimeFormatting.mmss(elapsed)
        let remainingText = TimeFormatting.remainingMMSS(remaining)

        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(elapsedText)
                .font(LiveTypography.dynamicNumeric(size: 26, weight: .regular))
                .foregroundStyle(LiveTheme.textPrimary)
                .frame(width: 82, alignment: .trailing)
                .help("Transcurrido")
                .accessibilityLabel("Transcurrido: \(elapsedText)")
            Text(remainingText)
                .font(LiveTypography.dynamicNumeric(size: 18, weight: .regular))
                .foregroundStyle(
                    positionStore.isActivelyPlaying && remaining <= 15 ? LiveTheme.accentWarning : LiveTheme.textSecondary
                )
                .frame(width: 68, alignment: .leading)
                .help("Restante")
                .accessibilityLabel("Restante: \(remainingText)")
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}

/// Texto breve sobre la onda: a dónde se va a saltar, o que la música está en fade.
private struct IsolatedWaveformStatus: View {
    let positionStore: PlaybackPositionStore
    let song: Song?
    let dragNormalizedPosition: Double?

    var body: some View {
        if let text {
            Text(text)
                .font(LiveTypography.bodySmallNumeric)
                .foregroundStyle(LiveTheme.accentPlay)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(LiveTheme.canvasBackground.opacity(0.9)))
                .padding(.top, 4)
                .allowsHitTesting(false)
        }
    }

    private var text: String? {
        if let song, let norm = dragNormalizedPosition {
            let raw = Int64((max(0, min(1, norm)) * Double(song.durationFrames)).rounded())
            let frame = max(song.trimStartFrame, min(song.trimEndFrame, raw))
            return "Saltar a \(TimeFormatting.mmssTenths(Double(max(0, frame - song.trimStartFrame)) / song.sampleRate))"
        }
        if positionStore.isMusicalFadeActive || positionStore.musicalFadeGain < 0.99 {
            return "FADE (\(Int((positionStore.musicalFadeGain * 100).rounded()))%) • Click y Guía activos"
        }
        return nil
    }
}

private enum WaveformCanvasVariant: Equatable {
    case pending
    case played
}

/// Capa estática de picos de forma de onda (gris pendiente o verde menta reproducida), marcas de compás «1»
/// y recortes inicio/fin: NO depende de `currentFrame` ni se redibuja en los sondeos de reproducción.
/// Conserva exactamente los mismos picos y escala que la representación original.
private struct StaticWaveformCanvas: View, Equatable {
    let songID: UUID
    let durationFrames: Int64
    let trimStartFrame: Int64
    let trimEndFrame: Int64
    let waveform: SongWaveformData?
    let beatGrid: SongBeatGrid?
    let viewport: WaveformViewport
    let variant: WaveformCanvasVariant

    var body: some View {
        let duration = max(Int64(1), durationFrames)
        let trimStartNorm = Double(trimStartFrame) / Double(duration)
        let trimEndNorm = Double(trimEndFrame) / Double(duration)
        let musicalPeaks = waveform?.musicalPeaks ?? []
        let cuePeaks = waveform?.cuePeaks ?? []
        let downbeats = beatGrid?.downbeatMarkers ?? []

        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let midY = h * 0.52

            // Fondo negro grafito uniforme en ambas capas para que la onda verde recortada
            // reemplace limpiamente a la gris sin halos de antialiasing.
            context.fill(Path(CGRect(x: 0, y: 0, width: w, height: h)), with: .color(LiveTheme.canvasBackground))

            // Línea central sutil
            var centerLine = Path()
            centerLine.move(to: CGPoint(x: 0, y: midY))
            centerLine.addLine(to: CGPoint(x: w, y: midY))
            context.stroke(centerLine, with: .color(LiveTheme.textPrimary.opacity(0.08)), lineWidth: 1)

            // Marcas de compás «1» confirmadas por el usuario (solo visibles en la ventana)
            let downbeatColor = variant == .played
                ? LiveTheme.accentGreen.opacity(0.24)
                : LiveTheme.accentGreen.opacity(0.18)
            for marker in downbeats where viewport.contains(frame: marker.frame) {
                let x = viewport.x(forFrame: marker.frame, width: w)
                var p = Path()
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: h))
                context.stroke(p, with: .color(downbeatColor), lineWidth: 1)
            }

            // Picos de forma de onda (solo barras visibles, agrupadas por máximo si superan 1/pt)
            let visibleBars = WaveformBarSampler.visibleBars(
                musicalPeaks: musicalPeaks,
                cuePeaks: cuePeaks,
                viewport: viewport,
                canvasWidth: w
            )
            let activeMusicalColor = variant == .played ? LiveTheme.accentGreen : LiveTheme.waveformPending
            let inactiveMusicalColor = LiveTheme.waveformPending.opacity(0.25)
            let activeCueColor = variant == .played
                ? LiveTheme.accentGreen.opacity(0.45)
                : LiveTheme.waveformPending.opacity(0.32)
            let inactiveCueColor = LiveTheme.waveformPending.opacity(0.10)

            for bar in visibleBars {
                let inTrim = bar.songNormalizedCenter >= trimStartNorm && bar.songNormalizedCenter <= trimEndNorm
                let x = bar.x
                let barWidth = bar.width

                let mPeak = CGFloat(bar.musicalPeak)
                if mPeak > 0.005 {
                    let barH = max(2.0, mPeak * (h * 0.76))
                    let rect = CGRect(x: x - barWidth * 0.5, y: midY - barH * 0.5, width: barWidth, height: barH)
                    let color = inTrim ? activeMusicalColor : inactiveMusicalColor
                    context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
                }

                let cPeak = CGFloat(bar.cuePeak)
                if cPeak > 0.02 {
                    let cueH = max(1.5, cPeak * min(7.0, h * 0.14))
                    let cueRect = CGRect(x: x - barWidth * 0.4, y: 3, width: barWidth * 0.8, height: cueH)
                    let cueColor = inTrim ? activeCueColor : inactiveCueColor
                    context.fill(Path(cueRect), with: .color(cueColor))
                }
            }

            // Sombreado de regiones recortadas fuera de [trimStart, trimEnd]
            if trimStartNorm > 0.001 {
                let trimStartX = viewport.x(forFrame: trimStartFrame, width: w)
                if trimStartX > 0 {
                    let shadeWidth = min(w, trimStartX)
                    let leftRect = CGRect(x: 0, y: 0, width: shadeWidth, height: h)
                    context.fill(Path(leftRect), with: .color(LiveTheme.canvasBackground.opacity(0.55)))
                    if trimStartX <= w {
                        var trimStartLine = Path()
                        trimStartLine.move(to: CGPoint(x: trimStartX, y: 0))
                        trimStartLine.addLine(to: CGPoint(x: trimStartX, y: h))
                        context.stroke(trimStartLine, with: .color(LiveTheme.accentWarning.opacity(0.8)), lineWidth: 1.5)
                    }
                }
            }
            if trimEndNorm < 0.999 {
                let trimEndX = viewport.x(forFrame: trimEndFrame, width: w)
                if trimEndX < w {
                    let shadeStart = max(0, trimEndX)
                    let rightRect = CGRect(x: shadeStart, y: 0, width: w - shadeStart, height: h)
                    context.fill(Path(rightRect), with: .color(LiveTheme.canvasBackground.opacity(0.55)))
                    if trimEndX >= 0 {
                        var trimEndLine = Path()
                        trimEndLine.move(to: CGPoint(x: trimEndX, y: 0))
                        trimEndLine.addLine(to: CGPoint(x: trimEndX, y: h))
                        context.stroke(trimEndLine, with: .color(LiveTheme.accentWarning.opacity(0.8)), lineWidth: 1.5)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Máscara aislada que recorta la capa verde menta de la forma de onda exactamente hasta el cabezal.
/// Solo observa `positionStore.currentFrame`, sin provocar redibujos en ningún `StaticWaveformCanvas`.
private struct IsolatedPlayedWaveformClip: View {
    let positionStore: PlaybackPositionStore
    let song: Song
    let viewport: WaveformViewport
    let width: CGFloat
    let height: CGFloat
    let dragNormalizedPosition: Double?
    let content: StaticWaveformCanvas

    var body: some View {
        let geo = WaveformPlayheadGeometry.compute(
            durationFrames: song.durationFrames,
            trimStartFrame: song.trimStartFrame,
            trimEndFrame: song.trimEndFrame,
            viewport: viewport,
            width: width,
            currentFrame: positionStore.currentFrame,
            dragNormalizedPosition: dragNormalizedPosition
        )

        content
            .equatable()
            .frame(width: width, height: height)
            .offset(x: -geo.playedLeft)
            .frame(width: max(0, geo.playedWidth), height: height, alignment: .topLeading)
            .clipped()
            .offset(x: geo.playedLeft)
            .frame(width: width, height: height, alignment: .topLeading)
            .allowsHitTesting(false)
    }
}

/// Cabezal blanco de 2 pt con triángulo invertido arriba, sin sombras ni relleno verde.
/// Comparte exactamente `WaveformPlayheadGeometry` con `IsolatedPlayedWaveformClip` para coincidir al sub-pixel.
private struct IsolatedPlayheadOverlay: View {
    let positionStore: PlaybackPositionStore
    let song: Song
    let viewport: WaveformViewport
    let dragNormalizedPosition: Double?

    var body: some View {
        let currentFrame = positionStore.currentFrame

        Canvas { context, size in
            let w = size.width
            let h = size.height
            let geo = WaveformPlayheadGeometry.compute(
                durationFrames: song.durationFrames,
                trimStartFrame: song.trimStartFrame,
                trimEndFrame: song.trimEndFrame,
                viewport: viewport,
                width: w,
                currentFrame: currentFrame,
                dragNormalizedPosition: dragNormalizedPosition
            )

            // Si el cabezal está fuera de la ventana visible, no se dibuja.
            guard geo.isPlayheadVisible else { return }

            let headX = geo.playheadX
            let triHalfW: CGFloat = 5.0
            let triHeight: CGFloat = 6.5

            // Línea vertical blanca de 2 pt de alto contraste (sin sombras)
            var headPath = Path()
            headPath.move(to: CGPoint(x: headX, y: triHeight - 1))
            headPath.addLine(to: CGPoint(x: headX, y: h))
            context.stroke(headPath, with: .color(LiveTheme.textPrimary), lineWidth: 2)

            // Pequeño triángulo invertido blanco en la parte superior del cabezal
            var triangle = Path()
            triangle.move(to: CGPoint(x: headX - triHalfW, y: 0))
            triangle.addLine(to: CGPoint(x: headX + triHalfW, y: 0))
            triangle.addLine(to: CGPoint(x: headX, y: triHeight))
            triangle.closeSubpath()
            context.fill(triangle, with: .color(LiveTheme.textPrimary))
        }
        .allowsHitTesting(false)
    }
}

/// Subvista aislada que observa `positionStore` para avanzar una página cuando el cabezal
/// sale por el borde derecho durante la reproducción con zoom (sin redibujar la onda cada 50 ms).
private struct IsolatedPlayheadFollowObserver: View {
    let positionStore: PlaybackPositionStore
    let viewport: WaveformViewport
    let isEnabled: Bool
    let onAdvancePage: (WaveformViewport) -> Void

    var body: some View {
        let currentFrame = positionStore.currentFrame
        let isPlaying = positionStore.isActivelyPlaying
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: currentFrame) { _, newFrame in
                guard isEnabled,
                      isPlaying,
                      viewport.isZoomed else {
                    return
                }
                let next = viewport.pagedToFollow(frame: newFrame)
                if next != viewport {
                    onAdvancePage(next)
                }
            }
    }
}

// MARK: - Barra delgada de posición visible (visible con zoom en Edición y En vivo)

private struct WaveformViewportScrollbar: View {
    let viewport: WaveformViewport
    let width: CGFloat
    @Binding var isDragging: Bool
    let onViewportChange: (WaveformViewport) -> Void

    @State private var dragGrabOffsetFromThumbLeft: CGFloat?

    var body: some View {
        let trackHeight: CGFloat = 5
        let hitAreaHeight: CGFloat = 10
        let safeWidth = max(1, width)
        let thumbWidth = max(24, min(safeWidth, CGFloat(viewport.visibleLengthNormalized) * safeWidth))
        let availableTravel = max(1, safeWidth - thumbWidth)
        let maxStartFrames = max(Int64(0), viewport.durationFrames - viewport.visibleFrameCount)
        let progress: Double = maxStartFrames > 0
            ? max(0.0, min(1.0, Double(viewport.visibleStartFrame) / Double(maxStartFrames)))
            : 0.0
        let thumbX = CGFloat(progress) * availableTravel

        ZStack(alignment: .bottomLeading) {
            Color.clear
                .frame(width: safeWidth, height: hitAreaHeight)

            Rectangle()
                .fill(LiveTheme.textPrimary.opacity(0.08))
                .frame(width: safeWidth, height: trackHeight)

            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .fill(LiveTheme.textPrimary.opacity(isDragging ? 0.56 : 0.34))
                .frame(width: thumbWidth, height: trackHeight)
                .offset(x: thumbX)
        }
        .frame(width: safeWidth, height: hitAreaHeight, alignment: .bottomLeading)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    isDragging = true
                    if dragGrabOffsetFromThumbLeft == nil {
                        if value.startLocation.x >= thumbX && value.startLocation.x <= thumbX + thumbWidth {
                            dragGrabOffsetFromThumbLeft = value.startLocation.x - thumbX
                        } else {
                            dragGrabOffsetFromThumbLeft = thumbWidth * 0.5
                        }
                    }
                    let grabOffset = dragGrabOffsetFromThumbLeft ?? (thumbWidth * 0.5)
                    let desiredLeft = max(0, min(availableTravel, value.location.x - grabOffset))
                    let newProgress = Double(desiredLeft / availableTravel)
                    let targetStart = Int64((newProgress * Double(maxStartFrames)).rounded())
                    let next = viewport.positioned(atStartFrame: targetStart)
                    if next != viewport {
                        onViewportChange(next)
                    }
                }
                .onEnded { _ in
                    dragGrabOffsetFromThumbLeft = nil
                    isDragging = false
                }
        )
        .help("Arrastra para desplazarte por la canción")
        .accessibilityLabel("Posición visible de la forma de onda")
    }
}

// MARK: - Monitor local de gestos de trackpad/rueda sobre la forma de onda (sin bloquear clics)

private struct WaveformEventMonitorOverlay: NSViewRepresentable {
    let isEnabled: Bool
    let isZoomed: Bool
    let onZoom: @MainActor (Double, CGFloat, CGFloat) -> Void
    let onPan: @MainActor (CGFloat, CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isEnabled: isEnabled, isZoomed: isZoomed, onZoom: onZoom, onPan: onPan)
    }

    func makeNSView(context: Context) -> WaveformEventAnchorNSView {
        let view = WaveformEventAnchorNSView()
        let coordinator = context.coordinator
        coordinator.anchorView = view
        view.onAttachToWindow = { [weak coordinator, weak view] in
            guard let coordinator, let view else { return }
            coordinator.syncMonitor(for: view)
        }
        view.onDetachFromWindow = { [weak coordinator] in
            coordinator?.uninstall()
        }
        coordinator.syncMonitor(for: view)
        return view
    }

    func updateNSView(_ nsView: WaveformEventAnchorNSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.anchorView = nsView
        coordinator.isEnabled = isEnabled
        coordinator.isZoomed = isZoomed
        coordinator.onZoom = onZoom
        coordinator.onPan = onPan
        coordinator.syncMonitor(for: nsView)
    }

    static func dismantleNSView(_ nsView: WaveformEventAnchorNSView, coordinator: Coordinator) {
        nsView.onAttachToWindow = nil
        nsView.onDetachFromWindow = nil
        coordinator.uninstall()
    }

    final class WaveformEventAnchorNSView: NSView {
        var onAttachToWindow: (@MainActor () -> Void)?
        var onDetachFromWindow: (@MainActor () -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                onDetachFromWindow?()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                onAttachToWindow?()
            }
        }
    }

    @MainActor
    final class Coordinator {
        var isEnabled: Bool
        var isZoomed: Bool
        var onZoom: @MainActor (Double, CGFloat, CGFloat) -> Void
        var onPan: @MainActor (CGFloat, CGFloat) -> Void
        weak var anchorView: WaveformEventAnchorNSView?
        private var monitorToken: Any?
        private var lockedAction: WaveformScrollAction?

        init(
            isEnabled: Bool,
            isZoomed: Bool,
            onZoom: @escaping @MainActor (Double, CGFloat, CGFloat) -> Void,
            onPan: @escaping @MainActor (CGFloat, CGFloat) -> Void
        ) {
            self.isEnabled = isEnabled
            self.isZoomed = isZoomed
            self.onZoom = onZoom
            self.onPan = onPan
        }

        func syncMonitor(for view: WaveformEventAnchorNSView) {
            if isEnabled && view.window != nil {
                installIfNeeded()
            } else {
                uninstall()
            }
        }

        private func installIfNeeded() {
            guard monitorToken == nil else { return }
            monitorToken = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                guard let self else { return event }
                return self.handleEvent(event)
            }
        }

        func uninstall() {
            if let token = monitorToken {
                NSEvent.removeMonitor(token)
                monitorToken = nil
            }
        }

        private func handleEvent(_ event: NSEvent) -> NSEvent? {
            guard isEnabled,
                  NSApp.modalWindow == nil,
                  let view = anchorView,
                  let window = view.window,
                  event.window === window,
                  !view.isHiddenOrHasHiddenAncestor else {
                return event
            }

            let localPoint = view.convert(event.locationInWindow, from: nil)
            let width = view.bounds.width
            guard width > 0, view.bounds.contains(localPoint) else {
                return event
            }

            switch event.type {
            case .magnify:
                let mag = Double(event.magnification)
                if mag.isFinite, abs(mag) > 1e-6 {
                    let factor = exp(mag * 1.5)
                    onZoom(factor, localPoint.x, width)
                }
                return nil

            case .scrollWheel:
                // Vertical acerca o aleja; horizontal (o Mayúsculas + rueda) desplaza. Un mismo gesto no cambia de función a medias.
                let isGesture = !event.phase.isEmpty || !event.momentumPhase.isEmpty
                if event.phase.contains(.began) || event.phase.contains(.mayBegin) || !isGesture {
                    lockedAction = nil
                }
                let action = lockedAction ?? WaveformScrollAction.resolve(
                    deltaX: event.scrollingDeltaX,
                    deltaY: event.scrollingDeltaY,
                    shiftPressed: event.modifierFlags.contains(.shift),
                    commandPressed: event.modifierFlags.contains(.command)
                )
                guard let action else { return isGesture ? nil : event }
                if isGesture { lockedAction = action }

                switch action {
                case .zoom:
                    // La inercia del trackpad no sigue acercando después de levantar los dedos.
                    guard event.momentumPhase.isEmpty else { return nil }
                    let factor = WaveformScrollAction.zoomFactor(
                        deltaY: event.scrollingDeltaY,
                        isPrecise: event.hasPreciseScrollingDeltas
                    )
                    if factor != 1 { onZoom(factor, localPoint.x, width) }
                case .pan:
                    let raw = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY)
                        ? event.scrollingDeltaX
                        : event.scrollingDeltaY
                    if isZoomed, raw != 0 {
                        onPan(event.hasPreciseScrollingDeltas ? -raw : -raw * 24.0, width)
                    }
                }
                return nil

            default:
                return event
            }
        }
    }
}
