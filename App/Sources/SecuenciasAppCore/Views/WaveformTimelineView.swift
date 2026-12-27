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

// MARK: - Vista principal de relojes, regla, forma de onda y barra de indicaciones

/// Relojes grandes de tiempo transcurrido/restante, indicación actual/siguiente en vivo (sin recuadro),
/// regla de tiempo, forma de onda plana con marcadores arrastrables y `cueActionsToolbar`.
/// El tiempo, el cabezal y el lector de indicación viven en subvistas aisladas que solo observan
/// `store.playbackPosition`, evitando redibujar la forma de onda y la ventana 20 veces por segundo (Punto 6).
public struct WaveformTimelineView: View {
    @Bindable var store: AppSessionStore
    let metrics: LiveLayoutMetrics
    @State private var isDragging = false
    @State private var dragNormalizedPosition: Double?
    @State private var draggingCueID: UUID?
    @State private var draggingCueFrame: Int64?
    @State private var showCueWarningsPopover = false
    @State private var viewport: WaveformViewport = .empty
    @State private var viewportSongID: UUID?
    @State private var isFollowPausedByManualScroll = false
    @State private var isDraggingScrollbar = false

    public init(store: AppSessionStore, metrics: LiveLayoutMetrics = .minimumCompact()) {
        self.store = store
        self.metrics = metrics
    }

    private var effectiveViewport: WaveformViewport {
        guard let song = store.currentSong else { return .empty }
        if store.isLiveModeActive {
            return .full(durationFrames: song.durationFrames, sampleRate: song.sampleRate)
        }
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

        VStack(spacing: metrics.waveformInnerSpacing) {
            // Relojes grandes (peso regular, sin rótulos visibles) + indicación actual/próxima en el centro sin recuadro
            IsolatedPlaybackClocksRow(
                store: store,
                positionStore: store.playbackPosition,
                currentSong: store.currentSong,
                isLiveMode: store.isLiveModeActive,
                isDragging: isDragging,
                dragNormalizedPosition: dragNormalizedPosition,
                metrics: metrics
            )

            // Regla de tiempo + forma de onda plana + marcadores + cabezal verde con punto arriba
            GeometryReader { geometry in
                let width = max(1, geometry.size.width)
                let rulerHeight = LiveLayoutMetrics.waveformRulerHeight
                let waveformAreaHeight = max(1, geometry.size.height - rulerHeight)
                let waveformInnerHeight = max(1, waveformAreaHeight - 1)

                VStack(spacing: 0) {
                    WaveformTimeRulerView(
                        song: store.currentSong,
                        viewport: activeViewport,
                        width: width,
                        height: rulerHeight
                    )
                    .frame(width: width, height: rulerHeight)

                    Rectangle()
                        .fill(LiveTheme.borderSubtle)
                        .frame(height: 1)

                    ZStack {
                        LiveTheme.canvasBackground

                        if let song = store.currentSong {
                            StaticWaveformCanvas(
                                song: song,
                                waveform: displayedWaveform,
                                beatGrid: store.activeCueDocument?.beatGrid,
                                viewport: activeViewport
                            )

                            IsolatedPlayheadOverlay(
                                positionStore: store.playbackPosition,
                                song: song,
                                viewport: activeViewport,
                                dragNormalizedPosition: dragNormalizedPosition
                            )

                            IsolatedPlayheadFollowObserver(
                                positionStore: store.playbackPosition,
                                viewport: activeViewport,
                                isEnabled: !store.isLiveModeActive
                                    && !isFollowPausedByManualScroll
                                    && !isDragging
                                    && draggingCueID == nil
                                    && !isDraggingScrollbar,
                                onAdvancePage: { nextViewport in
                                    viewportSongID = song.id
                                    viewport = nextViewport
                                }
                            )

                            if let cues = store.activeCueDocument?.cues, !cues.isEmpty {
                                CueMarkersOverlay(
                                    store: store,
                                    song: song,
                                    cues: cues,
                                    warnings: store.activeCuePlan?.warnings ?? [],
                                    viewport: activeViewport,
                                    width: width,
                                    height: waveformInnerHeight,
                                    draggingCueID: $draggingCueID,
                                    draggingCueFrame: $draggingCueFrame
                                )
                            }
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
                    .overlay(alignment: .bottom) {
                        if !store.isLiveModeActive && activeViewport.isZoomed {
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
                }
                .background(
                    WaveformEventMonitorOverlay(
                        isEnabled: !store.isLiveModeActive && store.currentSong != nil,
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
                .contentShape(Rectangle())
                .gesture(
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
                )
            }
            .frame(
                minHeight: metrics.waveformHeight + LiveLayoutMetrics.waveformRulerHeight,
                idealHeight: metrics.waveformHeight + LiveLayoutMetrics.waveformRulerHeight,
                maxHeight: .infinity
            )

            Rectangle()
                .fill(LiveTheme.borderSubtle)
                .frame(height: 1)

            // Barra plana de acciones de indicaciones, pulso, voces, zoom y avisos
            cueActionsToolbar
                .frame(height: metrics.cueToolbarHeight)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, metrics.waveformCardPadding)
        .overlay(alignment: .bottomTrailing) {
            let warnings = store.activeCuePlan?.warnings ?? []
            if showCueWarningsPopover && !warnings.isEmpty {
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
                resetViewportToFull()
            }
        }
        .onChange(of: store.playbackNavigationRevision) { _, _ in
            isFollowPausedByManualScroll = false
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
        guard !store.isLiveModeActive, let song = store.currentSong else { return }
        viewportSongID = song.id
        viewport = next
        // Al desplazarse, o al acercar una zona sin el cabezal, no regresar de golpe a lo que suena.
        if store.engineState.transportState.isActivelyPlaying,
           manualScroll || !next.contains(frame: store.playbackPosition.currentFrame) {
            isFollowPausedByManualScroll = true
        }
        if next.isZoomed {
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
        guard !store.isLiveModeActive, store.currentSong != nil else { return }
        let current = effectiveViewport
        let anchorNorm = buttonZoomAnchorNormalizedX(for: current)
        let next = current.zoomed(by: factor, anchorNormalizedX: anchorNorm)
        if next != current {
            applyViewport(next, manualScroll: false)
        }
    }

    // MARK: - Barra de acciones de indicaciones (conserva el nombre `cueActionsToolbar`)

    private var cueActionsToolbar: some View {
        let cuesCount = store.activeCueDocument?.cues.count ?? 0
        let warnings = store.activeCuePlan?.warnings ?? []
        let beatGrid = store.activeCueDocument?.beatGrid
        let needsDownbeat = (beatGrid?.source == .detectedFromClick && beatGrid?.isDownbeatConfirmed == false)

        return HStack(spacing: 8) {
            if store.isLiveModeActive {
                HStack(spacing: 5) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(LiveTheme.textMuted)
                    Text("Indicaciones (\(cuesCount)) bloqueadas en Modo en vivo")
                        .font(LiveTypography.microMedium)
                        .foregroundStyle(LiveTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 16)
            } else {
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
            }

            if store.isRenderingCueTrack {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text("Generando pista…")
                        .font(LiveTypography.microMedium)
                        .foregroundStyle(LiveTheme.textSecondary)
                }
            } else if store.hasPendingCueReloadOnStop {
                Text("Se oirá al detener y volver a reproducir")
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
                        with: .color(tick.isMajor ? Color.white.opacity(0.32) : Color.white.opacity(0.16)),
                        lineWidth: 1
                    )
                }
            }

            ForEach(Array(ticks.enumerated()), id: \.offset) { _, tick in
                if let label = tick.label, let rect = tick.labelRect {
                    Text(label)
                        .font(LiveTypography.microNumeric)
                        .foregroundStyle(LiveTheme.textMuted)
                        .lineLimit(1)
                        .fixedSize()
                        .position(x: rect.minX + rect.width * 0.5, y: height * 0.42)
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

// MARK: - Cálculo de posiciones sin solapamiento para marcadores sobre la forma de onda

public struct CueMarkerLayoutInput: Equatable, Sendable {
    public let id: UUID
    public let x: CGFloat
    public let label: String

    public init(id: UUID, x: CGFloat, label: String) {
        self.id = id
        self.x = x
        self.label = label
    }
}

public struct CueMarkerLayoutItem: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let anchorX: CGFloat
    public let fullLabel: String
    public let lane: Int
    public let pillRect: CGRect

    public var pillCenterX: CGFloat { pillRect.midX }
    public var pillCenterY: CGFloat { pillRect.midY }
    public var pillWidth: CGFloat { pillRect.width }
    public var pillHeight: CGFloat { pillRect.height }
}

public enum CueMarkerLayout {
    public static let maxPillWidth: CGFloat = 108
    public static let minPillWidth: CGFloat = 32
    public static let horizontalGap: CGFloat = 4
    public static let edgePadding: CGFloat = 2

    /// Calcula carriles y rectángulos acotados para los marcadores de indicaciones de modo que
    /// los nombres largos se trunquen con puntos suspensivos y ninguna etiqueta tape a otra.
    public static func compute(
        inputs: [CueMarkerLayoutInput],
        containerWidth: CGFloat,
        containerHeight: CGFloat
    ) -> [CueMarkerLayoutItem] {
        guard !inputs.isEmpty, containerWidth > 10, containerHeight > 10 else { return [] }

        let laneCount = containerHeight >= 60 ? 3 : 2
        let pillHeight: CGFloat = containerHeight >= 60 ? 16 : 15
        let laneStep: CGFloat = containerHeight >= 60 ? 18 : 16
        let font = NSFont.systemFont(ofSize: LiveTypography.Sizes.caption, weight: .bold)
        let textAttrs: [NSAttributedString.Key: Any] = [.font: font]

        let sorted = inputs.sorted { lhs, rhs in
            if lhs.x != rhs.x { return lhs.x < rhs.x }
            return lhs.id.uuidString < rhs.id.uuidString
        }

        // Guardar índices en `result` por carril para poder ajustar el ancho si un carril se satura.
        var laneIndices = Array(repeating: [Int](), count: laneCount)
        var laneLastRightX = Array(repeating: CGFloat(-1000), count: laneCount)
        var result: [CueMarkerLayoutItem] = []
        result.reserveCapacity(sorted.count)

        let maxRightBound = containerWidth - edgePadding

        for input in sorted {
            let measuredTextWidth = ceil((input.label as NSString).size(withAttributes: textAttrs).width)
            let desiredWidth = max(minPillWidth, min(maxPillWidth, measuredTextWidth + 12))
            let idealLeft = max(edgePadding, min(maxRightBound - desiredWidth, input.x - desiredWidth * 0.5))

            // 1) Intentar el carril más alto donde quepa en su posición centrada ideal sin tocar el anterior.
            var chosenLane: Int?
            var chosenLeft = idealLeft
            var chosenWidth = desiredWidth

            for lane in 0..<laneCount {
                if idealLeft >= laneLastRightX[lane] + horizontalGap {
                    chosenLane = lane
                    chosenLeft = idealLeft
                    chosenWidth = desiredWidth
                    break
                }
            }

            // 2) Si en todos los carriles choca centrado, elegir el carril con más espacio libre a la derecha
            //    y desplazar o acortar para que NUNCA se encimen dos etiquetas.
            if chosenLane == nil {
                let bestLane = laneLastRightX.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
                chosenLane = bestLane

                let minNonOverlappingLeft = max(edgePadding, laneLastRightX[bestLane] + horizontalGap)
                if minNonOverlappingLeft + minPillWidth <= maxRightBound {
                    chosenLeft = minNonOverlappingLeft
                    chosenWidth = min(desiredWidth, maxRightBound - chosenLeft)
                } else {
                    // Incluso cerca del borde derecho: comprimir la etiqueta anterior de este carril lo necesario
                    // para hacer lugar sin solapamiento.
                    if let prevResultIdx = laneIndices[bestLane].last {
                        let prev = result[prevResultIdx]
                        let availablePairWidth = maxRightBound - prev.pillRect.minX - horizontalGap
                        if availablePairWidth >= 16 {
                            let prevNewWidth = max(8, floor(availablePairWidth * 0.5))
                            let newPrevRect = CGRect(
                                x: prev.pillRect.minX,
                                y: prev.pillRect.minY,
                                width: prevNewWidth,
                                height: prev.pillRect.height
                            )
                            result[prevResultIdx] = CueMarkerLayoutItem(
                                id: prev.id,
                                anchorX: prev.anchorX,
                                fullLabel: prev.fullLabel,
                                lane: prev.lane,
                                pillRect: newPrevRect
                            )
                            laneLastRightX[bestLane] = newPrevRect.maxX
                            chosenLeft = newPrevRect.maxX + horizontalGap
                            chosenWidth = max(8, min(desiredWidth, maxRightBound - chosenLeft))
                        } else {
                            chosenLeft = min(maxRightBound - 8, minNonOverlappingLeft)
                            chosenWidth = max(8, maxRightBound - chosenLeft)
                        }
                    } else {
                        chosenLeft = max(edgePadding, maxRightBound - desiredWidth)
                        chosenWidth = min(desiredWidth, maxRightBound - chosenLeft)
                    }
                }
            }

            let lane = chosenLane ?? 0
            let yOrigin = min(containerHeight - pillHeight - 1, CGFloat(lane) * laneStep + 2)
            let rect = CGRect(x: chosenLeft, y: yOrigin, width: max(8, chosenWidth), height: pillHeight)
            laneIndices[lane].append(result.count)
            laneLastRightX[lane] = rect.maxX

            result.append(
                CueMarkerLayoutItem(
                    id: input.id,
                    anchorX: input.x,
                    fullLabel: input.label,
                    lane: lane,
                    pillRect: rect
                )
            )
        }

        return result
    }
}

// MARK: - Marcadores con nombre sobre la forma de onda, escalonados para legibilidad (E, A1)

private struct CueMarkersOverlay: View {
    private static let dragCoordinateSpace = "waveformCueMarkersCoordinateSpace"

    @Bindable var store: AppSessionStore
    let song: Song
    let cues: [CueEvent]
    let warnings: [CueScheduleWarning]
    let viewport: WaveformViewport
    let width: CGFloat
    let height: CGFloat
    @Binding var draggingCueID: UUID?
    @Binding var draggingCueFrame: Int64?
    @State private var draggingCueStartFrame: Int64?

    private struct PlacedMarker: Identifiable {
        let cue: CueEvent
        let layout: CueMarkerLayoutItem
        let hasWarning: Bool
        let isMissingRecording: Bool
        var id: UUID { cue.id }
    }

    private var placedMarkers: [PlacedMarker] {
        guard viewport.durationFrames > 0, viewport.visibleFrameCount > 0 else { return [] }
        let warningCueIDs = Set(warnings.map(\.primaryCueID))
        let cuesByID = Dictionary(uniqueKeysWithValues: cues.map { ($0.id, $0) })

        let inputs: [CueMarkerLayoutInput] = cues.compactMap { cue in
            let isBeingDragged = (draggingCueID == cue.id)
            let effectiveFrame = isBeingDragged ? (draggingCueFrame ?? cue.targetFrame) : cue.targetFrame
            if !isBeingDragged && !viewport.contains(frame: effectiveFrame) {
                return nil
            }
            let rawX = viewport.x(forFrame: effectiveFrame, width: width)
            let x = max(0, min(width, rawX))
            let rawName = store.cueDisplayName(for: cue)
            let isMissing = store.isCueMissingRecording(cue)
            let label = isMissing ? "\(rawName) (Falta)" : rawName
            return CueMarkerLayoutInput(id: cue.id, x: x, label: label)
        }

        let layoutItems = CueMarkerLayout.compute(
            inputs: inputs,
            containerWidth: width,
            containerHeight: height
        )

        return layoutItems.compactMap { item in
            guard let cue = cuesByID[item.id] else { return nil }
            return PlacedMarker(
                cue: cue,
                layout: item,
                hasWarning: warningCueIDs.contains(cue.id),
                isMissingRecording: store.isCueMissingRecording(cue)
            )
        }
    }

    var body: some View {
        let markers = placedMarkers

        ZStack(alignment: .topLeading) {
            ForEach(markers) { marker in
                let isSelected = (store.selectedCueID == marker.cue.id)
                let pillColor: Color = {
                    if marker.hasWarning || marker.isMissingRecording {
                        return LiveTheme.accentWarning
                    }
                    if isSelected {
                        return LiveTheme.accentPlay
                    }
                    return Color(white: 0.84)
                }()

                // Línea vertical exacta en el punto musical
                Rectangle()
                    .fill(pillColor.opacity(0.85))
                    .frame(width: isSelected ? 2 : 1.2, height: height)
                    .position(x: marker.layout.anchorX, y: height * 0.5)
                    .allowsHitTesting(false)

                // Etiqueta legible (>= 11 pt) acotada con puntos suspensivos y nombre completo en `help`
                Text(marker.layout.fullLabel)
                    .font(LiveTypography.microBold)
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 4)
                    .frame(width: marker.layout.pillWidth, height: marker.layout.pillHeight, alignment: .center)
                    .background(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(pillColor)
                    )
                    .clipped()
                    .position(x: marker.layout.pillCenterX, y: marker.layout.pillCenterY)
                    .help(
                        store.isLiveModeActive
                            ? "\(marker.layout.fullLabel) — Bloqueado en Modo en vivo"
                            : "\(marker.layout.fullLabel) — Arrastra para mover (con Opción, sin ajustar al pulso) • Doble clic o clic derecho para editar"
                    )
                    .onTapGesture(count: 2) {
                        guard !store.isLiveModeActive else { return }
                        store.selectedCueID = marker.cue.id
                        store.editingCueEvent = marker.cue
                    }
                    .onTapGesture(count: 1) {
                        store.selectedCueID = marker.cue.id
                    }
                    .gesture(
                        DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.dragCoordinateSpace))
                            .onChanged { value in
                                guard !store.isLiveModeActive else { return }
                                if draggingCueID != marker.cue.id {
                                    draggingCueID = marker.cue.id
                                    draggingCueStartFrame = marker.cue.targetFrame
                                }
                                let baseFrame = draggingCueStartFrame ?? marker.cue.targetFrame
                                let baseX = viewport.x(forFrame: baseFrame, width: width)
                                let newX = max(0, min(width, baseX + value.translation.width))
                                draggingCueFrame = viewport.frame(forX: newX, width: width, clampedToSong: true)
                            }
                            .onEnded { value in
                                guard !store.isLiveModeActive else { return }
                                let baseFrame = draggingCueStartFrame ?? marker.cue.targetFrame
                                let baseX = viewport.x(forFrame: baseFrame, width: width)
                                let newX = max(0, min(width, baseX + value.translation.width))
                                let frame = viewport.frame(forX: newX, width: width, clampedToSong: true)
                                draggingCueID = nil
                                draggingCueFrame = nil
                                draggingCueStartFrame = nil
                                let snap = !NSEvent.modifierFlags.contains(.option)
                                Task {
                                    await store.moveCue(id: marker.cue.id, toFrame: frame, snapToBeat: snap)
                                }
                            }
                    )
                    .contextMenu {
                        if !store.isLiveModeActive {
                            Button("Editar indicación…") {
                                store.editingCueEvent = marker.cue
                            }
                            Button("Copiar") {
                                store.copyCue(id: marker.cue.id)
                            }
                            Button("Duplicar") {
                                Task { _ = await store.duplicateCue(id: marker.cue.id) }
                            }
                            Divider()
                            Button("Borrar", role: .destructive) {
                                Task { await store.deleteCue(id: marker.cue.id) }
                            }
                        } else {
                            Text("Edición bloqueada en Modo en vivo")
                        }
                    }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .coordinateSpace(name: Self.dragCoordinateSpace)
    }
}

// MARK: - Subvistas aisladas de tiempo, indicación en vivo y cabezal (E / Punto 6)

private struct IsolatedPlaybackClocksRow: View {
    let store: AppSessionStore
    let positionStore: PlaybackPositionStore
    let currentSong: Song?
    let isLiveMode: Bool
    let isDragging: Bool
    let dragNormalizedPosition: Double?
    let metrics: LiveLayoutMetrics

    var body: some View {
        let elapsedSeconds = displayedElapsedSeconds
        let remainingSeconds = displayedRemainingSeconds
        let elapsedText = TimeFormatting.mmss(elapsedSeconds)
        let remainingText = TimeFormatting.remainingMMSS(remainingSeconds)
        let isFaded = positionStore.isMusicalFadeActive || positionStore.musicalFadeGain < 0.99
        let liveCues = store.liveCueDisplayState(at: positionStore.currentFrame)

        HStack(alignment: .center, spacing: 10) {
            Text(elapsedText)
                .font(LiveTypography.dynamicNumeric(size: metrics.clockFontSize, weight: .regular))
                .foregroundStyle(LiveTheme.textPrimary)
                .lineLimit(1)
                .help("Transcurrido")
                .accessibilityLabel("Transcurrido: \(elapsedText)")

            Spacer(minLength: 6)

            if let previewSeconds = previewSeekSeconds {
                Text("Saltar a \(TimeFormatting.mmssTenths(previewSeconds))")
                    .font(LiveTypography.bodySmallNumeric)
                    .foregroundStyle(LiveTheme.accentPlay)
                    .lineLimit(1)
            } else if isFaded {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.accentFade)
                    Text("FADE (\(Int((positionStore.musicalFadeGain * 100).rounded()))%) • Click y Guía activos")
                        .font(LiveTypography.microNumericBold)
                        .foregroundStyle(LiveTheme.accentFade)
                        .lineLimit(1)
                }
            } else if liveCues.currentCueLabel != nil || liveCues.nextCueLabel != nil {
                // Indicación actual y próxima en letra grande, sin recuadro.
                let currentSize: CGFloat = isLiveMode
                    ? metrics.liveCueTitleFontSize
                    : max(18, metrics.liveCueTitleFontSize - 6)
                let nextSize: CGFloat = isLiveMode
                    ? metrics.liveCueNextFontSize
                    : max(15, metrics.liveCueNextFontSize - 5)

                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if let current = liveCues.currentCueLabel {
                        Text(current.uppercased())
                            .font(LiveTypography.dynamicTitle(size: currentSize, weight: .bold))
                            .foregroundStyle(liveCues.currentCueIsMissingAudio ? LiveTheme.accentWarning : LiveTheme.accentPlay)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.75)
                    }
                    if let next = liveCues.nextCueLabel {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text("→")
                                .font(LiveTypography.dynamicTitle(size: nextSize, weight: .regular))
                                .foregroundStyle(LiveTheme.textMuted)
                            Text(next)
                                .font(LiveTypography.dynamicTitle(size: nextSize, weight: .semibold))
                                .foregroundStyle(liveCues.nextCueIsMissingAudio ? LiveTheme.accentWarning : LiveTheme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .minimumScaleFactor(0.75)
                            if let countdown = liveCues.countdownText {
                                Text(countdown)
                                    .font(LiveTypography.dynamicNumeric(size: nextSize, weight: .regular))
                                    .foregroundStyle(LiveTheme.textSecondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }

            Spacer(minLength: 6)

            Text(remainingText)
                .font(LiveTypography.dynamicNumeric(size: metrics.clockFontSize, weight: .regular))
                .foregroundStyle(
                    (positionStore.isActivelyPlaying && remainingSeconds <= 15.0)
                        ? LiveTheme.accentWarning
                        : LiveTheme.textPrimary
                )
                .lineLimit(1)
                .help("Restante")
                .accessibilityLabel("Restante: \(remainingText)")
        }
    }

    private var displayedElapsedSeconds: TimeInterval {
        guard let song = currentSong else { return 0 }
        if let dragNorm = dragNormalizedPosition {
            let targetFrame = clampFrameToTrim(song: song, normalized: dragNorm)
            return Double(max(0, targetFrame - song.trimStartFrame)) / song.sampleRate
        }
        return Double(positionStore.displayedElapsedSecond)
    }

    private var displayedRemainingSeconds: TimeInterval {
        guard let song = currentSong else { return 0 }
        if let dragNorm = dragNormalizedPosition {
            let targetFrame = clampFrameToTrim(song: song, normalized: dragNorm)
            return Double(max(0, song.trimEndFrame - targetFrame)) / song.sampleRate
        }
        return Double(positionStore.displayedRemainingSecond)
    }

    private var previewSeekSeconds: TimeInterval? {
        guard isDragging, let song = currentSong, let dragNorm = dragNormalizedPosition else {
            return nil
        }
        let targetFrame = clampFrameToTrim(song: song, normalized: dragNorm)
        return Double(max(0, targetFrame - song.trimStartFrame)) / song.sampleRate
    }

    private func clampFrameToTrim(song: Song, normalized: Double) -> Int64 {
        let raw = Int64((max(0, min(1, normalized)) * Double(song.durationFrames)).rounded())
        return max(song.trimStartFrame, min(song.trimEndFrame, raw))
    }
}

/// Capa estática de picos de forma de onda en gris claro, marcas de compás «1» y recortes inicio/fin:
/// NO depende de `currentFrame`. Dibuja únicamente las barras visibles en `viewport`.
private struct StaticWaveformCanvas: View {
    let song: Song
    let waveform: SongWaveformData?
    let beatGrid: SongBeatGrid?
    let viewport: WaveformViewport

    var body: some View {
        let duration = max(Int64(1), song.durationFrames)
        let trimStartNorm = Double(song.trimStartFrame) / Double(duration)
        let trimEndNorm = Double(song.trimEndFrame) / Double(duration)
        let musicalPeaks = waveform?.musicalPeaks ?? []
        let cuePeaks = waveform?.cuePeaks ?? []
        let downbeats = beatGrid?.downbeatMarkers ?? []

        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let midY = h * 0.52

            // Línea central sutil
            var centerLine = Path()
            centerLine.move(to: CGPoint(x: 0, y: midY))
            centerLine.addLine(to: CGPoint(x: w, y: midY))
            context.stroke(centerLine, with: .color(.white.opacity(0.08)), lineWidth: 1)

            // Marcas de compás «1» confirmadas por el usuario (solo visibles en la ventana)
            for marker in downbeats where viewport.contains(frame: marker.frame) {
                let x = viewport.x(forFrame: marker.frame, width: w)
                var p = Path()
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: h))
                context.stroke(p, with: .color(LiveTheme.accentPlay.opacity(0.30)), lineWidth: 1)
            }

            // Picos de forma de onda (solo barras visibles, agrupadas por máximo si superan 1/pt)
            let visibleBars = WaveformBarSampler.visibleBars(
                musicalPeaks: musicalPeaks,
                cuePeaks: cuePeaks,
                viewport: viewport,
                canvasWidth: w
            )
            for bar in visibleBars {
                let inTrim = bar.songNormalizedCenter >= trimStartNorm && bar.songNormalizedCenter <= trimEndNorm
                let x = bar.x
                let barWidth = bar.width

                let mPeak = CGFloat(bar.musicalPeak)
                if mPeak > 0.005 {
                    let barH = max(2.0, mPeak * (h * 0.76))
                    let rect = CGRect(x: x - barWidth * 0.5, y: midY - barH * 0.5, width: barWidth, height: barH)
                    let color = inTrim ? Color.white.opacity(0.52) : Color.white.opacity(0.15)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
                }

                let cPeak = CGFloat(bar.cuePeak)
                if cPeak > 0.02 {
                    let cueH = max(1.5, cPeak * min(7.0, h * 0.14))
                    let cueRect = CGRect(x: x - barWidth * 0.4, y: 3, width: barWidth * 0.8, height: cueH)
                    let cueColor = inTrim ? LiveTheme.accentPlay.opacity(0.38) : Color.white.opacity(0.08)
                    context.fill(Path(cueRect), with: .color(cueColor))
                }
            }

            // Sombreado de regiones recortadas fuera de [trimStart, trimEnd]
            if trimStartNorm > 0.001 {
                let trimStartX = viewport.x(forFrame: song.trimStartFrame, width: w)
                if trimStartX > 0 {
                    let shadeWidth = min(w, trimStartX)
                    let leftRect = CGRect(x: 0, y: 0, width: shadeWidth, height: h)
                    context.fill(Path(leftRect), with: .color(.black.opacity(0.50)))
                    if trimStartX <= w {
                        var trimStartLine = Path()
                        trimStartLine.move(to: CGPoint(x: trimStartX, y: 0))
                        trimStartLine.addLine(to: CGPoint(x: trimStartX, y: h))
                        context.stroke(trimStartLine, with: .color(LiveTheme.accentWarning.opacity(0.8)), lineWidth: 1.5)
                    }
                }
            }
            if trimEndNorm < 0.999 {
                let trimEndX = viewport.x(forFrame: song.trimEndFrame, width: w)
                if trimEndX < w {
                    let shadeStart = max(0, trimEndX)
                    let rightRect = CGRect(x: shadeStart, y: 0, width: w - shadeStart, height: h)
                    context.fill(Path(rightRect), with: .color(.black.opacity(0.50)))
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

/// Superposición ligera del cabezal verde con punto arriba y zona reproducida: solo observa `positionStore`.
private struct IsolatedPlayheadOverlay: View {
    let positionStore: PlaybackPositionStore
    let song: Song
    let viewport: WaveformViewport
    let dragNormalizedPosition: Double?

    var body: some View {
        let playheadFrame: Int64 = {
            if let dragNorm = dragNormalizedPosition {
                let raw = Int64((max(0.0, min(1.0, dragNorm)) * Double(song.durationFrames)).rounded())
                return max(song.trimStartFrame, min(song.trimEndFrame, raw))
            }
            return max(0, min(song.durationFrames, positionStore.currentFrame))
        }()

        Canvas { context, size in
            let w = size.width
            let h = size.height
            guard viewport.durationFrames > 0, viewport.visibleFrameCount > 0, w > 0 else { return }

            let rawStartX = viewport.x(forFrame: song.trimStartFrame, width: w)
            let rawHeadX = viewport.x(forFrame: playheadFrame, width: w)
            let playedLeft = max(0, min(w, rawStartX))
            let playedRight = max(0, min(w, rawHeadX))

            if playedRight > playedLeft {
                let playedRect = CGRect(x: playedLeft, y: 0, width: playedRight - playedLeft, height: h)
                context.fill(Path(playedRect), with: .color(LiveTheme.accentPlay.opacity(0.12)))
            }

            // Si el cabezal está fuera de la ventana visible, no se dibuja.
            guard viewport.contains(frame: playheadFrame) else { return }

            let headX = max(1, min(w - 1, rawHeadX))

            // Línea vertical verde del cabezal
            var headPath = Path()
            headPath.move(to: CGPoint(x: headX, y: 4))
            headPath.addLine(to: CGPoint(x: headX, y: h))
            context.stroke(headPath, with: .color(LiveTheme.accentPlay), lineWidth: 2)

            // Punto verde en la parte superior del cabezal
            let dotDiameter: CGFloat = 8
            let dotRect = CGRect(
                x: headX - dotDiameter * 0.5,
                y: 0,
                width: dotDiameter,
                height: dotDiameter
            )
            context.fill(Path(ellipseIn: dotRect), with: .color(LiveTheme.accentPlay))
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

// MARK: - Barra delgada de posición visible (visible solo con zoom en modo edición)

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
                .fill(Color.white.opacity(0.08))
                .frame(width: safeWidth, height: trackHeight)

            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .fill(Color.white.opacity(isDragging ? 0.56 : 0.34))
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
