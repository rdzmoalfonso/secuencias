import AppKit
import SequenceCore
import SwiftUI

/// Relojes grandes de tiempo transcurrido/restante, indicación actual/siguiente en vivo (E)
/// y forma de onda interactiva con marcadores de indicaciones arrastrables y legibles (A1, E).
/// El tiempo, el cabezal y el lector de indicación en vivo viven en subvistas aisladas que solo observan
/// `store.playbackPosition`, evitando redibujar la forma de onda y la ventana 20 veces por segundo (Punto 6).
public struct WaveformTimelineView: View {
    @Bindable var store: AppSessionStore
    let metrics: LiveLayoutMetrics
    @State private var isDragging = false
    @State private var dragNormalizedPosition: Double?
    @State private var draggingCueID: UUID?
    @State private var draggingCueFrame: Int64?
    @State private var showCueWarningsPopover = false

    public init(store: AppSessionStore, metrics: LiveLayoutMetrics = .minimumCompact()) {
        self.store = store
        self.metrics = metrics
    }

    public var body: some View {
        VStack(spacing: metrics.waveformInnerSpacing) {
            // Relojes aislados + indicación actual y siguiente en letra grande en vivo (E / Punto 6)
            IsolatedPlaybackClocksRow(
                store: store,
                positionStore: store.playbackPosition,
                currentSong: store.currentSong,
                isLiveMode: store.isLiveModeActive,
                isDragging: isDragging,
                dragNormalizedPosition: dragNormalizedPosition,
                metrics: metrics
            )

            // Forma de onda estática + marcadores con nombre + cabezal aislado
            GeometryReader { geometry in
                let width = max(1, geometry.size.width)
                let height = max(1, geometry.size.height)
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.canvasBackground)

                    if let song = store.currentSong {
                        StaticWaveformCanvas(
                            song: song,
                            waveform: store.activeWaveform,
                            beatGrid: store.activeCueDocument?.beatGrid
                        )

                        IsolatedPlayheadOverlay(
                            positionStore: store.playbackPosition,
                            song: song,
                            dragNormalizedPosition: dragNormalizedPosition
                        )

                        if let cues = store.activeCueDocument?.cues, !cues.isEmpty {
                            CueMarkersOverlay(
                                store: store,
                                song: song,
                                cues: cues,
                                warnings: store.activeCuePlan?.warnings ?? [],
                                width: width,
                                height: height,
                                draggingCueID: $draggingCueID,
                                draggingCueFrame: $draggingCueFrame
                            )
                        }
                    } else {
                        Text("Importa una canción o agrégala al setlist para ver su forma de onda")
                            .font(.system(size: 12))
                            .foregroundStyle(LiveTheme.textMuted)
                            .lineLimit(1)
                    }

                    if store.isLoadingWaveform && store.currentSong != nil {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Generando forma de onda…")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(LiveTheme.textSecondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(LiveTheme.panelBackground.opacity(0.92)))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                )
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard store.currentSong != nil, draggingCueID == nil else { return }
                            isDragging = true
                            let norm = max(0.0, min(1.0, Double(value.location.x / width)))
                            dragNormalizedPosition = norm
                        }
                        .onEnded { value in
                            guard store.currentSong != nil, draggingCueID == nil else { return }
                            let norm = max(0.0, min(1.0, Double(value.location.x / width)))
                            isDragging = false
                            dragNormalizedPosition = nil
                            Task {
                                await store.seek(toNormalizedProgress: norm)
                            }
                        }
                )
            }
            .frame(height: metrics.waveformHeight)

            // Barra compacta de indicaciones, pulso, voces y avisos (A1, B2, C3, D3)
            cueActionsToolbar
                .frame(height: metrics.cueToolbarHeight)
        }
        .stageCard(padding: metrics.waveformCardPadding)
    }

    // MARK: - Barra compacta de acciones de indicaciones

    private var cueActionsToolbar: some View {
        let cuesCount = store.activeCueDocument?.cues.count ?? 0
        let warnings = store.activeCuePlan?.warnings ?? []
        let beatGrid = store.activeCueDocument?.beatGrid
        let needsDownbeat = (beatGrid?.source == .detectedFromClick && beatGrid?.isDownbeatConfirmed == false)

        return HStack(spacing: 6) {
            if store.isLiveModeActive {
                HStack(spacing: 5) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(LiveTheme.textMuted)
                    Text("Indicaciones (\(cuesCount)) bloqueadas en Modo en vivo")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(LiveTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            } else {
                Button {
                    store.isAddingNewCuePresented = true
                } label: {
                    Label("Indicación", systemImage: "plus.circle.fill")
                        .font(.system(size: 10.5, weight: .bold))
                }
                .buttonStyle(.borderedProminent)
                .tint(LiveTheme.accentCue)
                .controlSize(.mini)
                .disabled(store.currentSong == nil)
                .help("Agregar indicación o conteo en la posición actual (detenida o sonando)")

                if store.copiedCueEvent != nil {
                    Button {
                        Task { _ = await store.pasteCopiedCueAtCurrentPosition() }
                    } label: {
                        Label("Pegar", systemImage: "doc.on.clipboard")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(store.currentSong == nil)
                }

                Button {
                    Task { await store.undoCues() }
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!store.canUndoCues)
                .help("Deshacer cambio en indicaciones")

                Button {
                    Task { await store.redoCues() }
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!store.canRedoCues)
                .help("Rehacer cambio en indicaciones")

                Button {
                    store.isPulseSetupSheetPresented = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "metronome")
                            .font(.system(size: 10))
                        Text(needsDownbeat ? "Pulso (Confirmar «1»)" : "Pulso")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(.bordered)
                .tint(needsDownbeat ? LiveTheme.accentWarning : nil)
                .controlSize(.mini)
                .disabled(store.currentSong == nil)
                .help("Detectar pulso del click, elegir subdivisiones y confirmar tiempo «1»")

                Button {
                    store.isVoiceManagerSheetPresented = true
                } label: {
                    Label("Voces", systemImage: "mic.fill")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Grabar o importar indicaciones propias y reemplazar/restaurar voces universales")

                Spacer(minLength: 4)
            }

            if store.isRenderingCueTrack {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text("Generando pista…")
                        .font(.system(size: 10))
                        .foregroundStyle(LiveTheme.textSecondary)
                }
            } else if store.hasPendingCueReloadOnStop {
                Text("Se oirá al detener y volver a reproducir")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(LiveTheme.accentCue)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(LiveTheme.accentCue.opacity(0.16)))
            }

            if !warnings.isEmpty {
                Button {
                    showCueWarningsPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9.5))
                        Text("\(warnings.count) \(warnings.count == 1 ? "aviso" : "avisos")")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(LiveTheme.accentWarning)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(LiveTheme.accentWarning.opacity(0.18)))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showCueWarningsPopover) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Avisos de indicaciones")
                            .font(.system(size: 12.5, weight: .bold))
                        ForEach(warnings) { warning in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(LiveTheme.accentWarning)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(warning.messageES)
                                        .font(.system(size: 11.5))
                                        .fixedSize(horizontal: false, vertical: true)
                                    if !store.isLiveModeActive,
                                       case .startsBeforeSongBeginning(let cueID, _, _, let suggested?, _) = warning {
                                        Button("Aplicar «\(suggested.displayNameES)»") {
                                            Task {
                                                await store.applySuggestedLeadIn(suggested, forCueID: cueID)
                                                showCueWarningsPopover = false
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(LiveTheme.accentWarning)
                                        .controlSize(.mini)
                                    }
                                }
                            }
                        }
                    }
                    .padding(12)
                    .frame(width: 360)
                }
            }
        }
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
    public static let maxPillWidth: CGFloat = 96
    public static let minPillWidth: CGFloat = 28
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

        let laneCount = containerHeight >= 56 ? 3 : 2
        let pillHeight: CGFloat = containerHeight >= 56 ? 15 : 13
        let laneStep: CGFloat = containerHeight >= 56 ? 17 : 14
        let font = NSFont.systemFont(ofSize: 9, weight: .black)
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
    @Bindable var store: AppSessionStore
    let song: Song
    let cues: [CueEvent]
    let warnings: [CueScheduleWarning]
    let width: CGFloat
    let height: CGFloat
    @Binding var draggingCueID: UUID?
    @Binding var draggingCueFrame: Int64?

    private struct PlacedMarker: Identifiable {
        let cue: CueEvent
        let layout: CueMarkerLayoutItem
        let hasWarning: Bool
        let isMissingRecording: Bool
        var id: UUID { cue.id }
    }

    private var placedMarkers: [PlacedMarker] {
        let duration = max(Int64(1), song.durationFrames)
        let warningCueIDs = Set(warnings.map(\.primaryCueID))
        let cuesByID = Dictionary(uniqueKeysWithValues: cues.map { ($0.id, $0) })

        let inputs: [CueMarkerLayoutInput] = cues.map { cue in
            let effectiveFrame = (draggingCueID == cue.id) ? (draggingCueFrame ?? cue.targetFrame) : cue.targetFrame
            let norm = max(0.0, min(1.0, Double(effectiveFrame) / Double(duration)))
            let x = CGFloat(norm) * width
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
                    return LiveTheme.accentCue
                }()

                // Línea vertical exacta en el punto musical
                Rectangle()
                    .fill(pillColor.opacity(0.85))
                    .frame(width: isSelected ? 2 : 1.2, height: height)
                    .position(x: marker.layout.anchorX, y: height * 0.5)
                    .allowsHitTesting(false)

                // Etiqueta legible acotada con puntos suspensivos y nombre completo en `help`
                Text(marker.layout.fullLabel)
                    .font(.system(size: 9, weight: .black))
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 4)
                    .frame(width: marker.layout.pillWidth, height: marker.layout.pillHeight, alignment: .center)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(pillColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.45), lineWidth: 0.75)
                    )
                    .clipped()
                    .position(x: marker.layout.pillCenterX, y: marker.layout.pillCenterY)
                    .help(
                        store.isLiveModeActive
                            ? "\(marker.layout.fullLabel) — Bloqueado en Modo en vivo"
                            : "\(marker.layout.fullLabel) — Arrastra para mover • Doble clic o clic derecho para editar"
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
                        DragGesture(minimumDistance: 3)
                            .onChanged { value in
                                guard !store.isLiveModeActive else { return }
                                draggingCueID = marker.cue.id
                                let newX = max(0, min(width, marker.layout.anchorX + value.translation.width))
                                let frame = Int64((Double(newX / width) * Double(song.durationFrames)).rounded())
                                draggingCueFrame = max(0, min(song.durationFrames, frame))
                            }
                            .onEnded { value in
                                guard !store.isLiveModeActive else { return }
                                let newX = max(0, min(width, marker.layout.anchorX + value.translation.width))
                                let frame = Int64((Double(newX / width) * Double(song.durationFrames)).rounded())
                                draggingCueID = nil
                                draggingCueFrame = nil
                                Task {
                                    await store.moveCue(id: marker.cue.id, toFrame: frame)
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
        let isFaded = positionStore.isMusicalFadeActive || positionStore.musicalFadeGain < 0.99
        let liveCues = store.liveCueDisplayState(at: positionStore.currentFrame)

        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("TRANSCURRIDO")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(LiveTheme.textMuted)
                Text(TimeFormatting.mmss(elapsedSeconds))
                    .font(.system(size: metrics.clockFontSize, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(LiveTheme.textPrimary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let previewSeconds = previewSeekSeconds {
                Text("Saltar a \(TimeFormatting.mmssTenths(previewSeconds))")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(LiveTheme.accentCue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(LiveTheme.accentCue.opacity(0.15)))
            } else if isFaded {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.accentFade)
                    Text("FADE (\(Int((positionStore.musicalFadeGain * 100).rounded()))%) • Click y Guía activos")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.accentFade)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(LiveTheme.accentFade.opacity(0.16))
                        .overlay(Capsule().strokeBorder(LiveTheme.accentFade.opacity(0.45), lineWidth: 1))
                )
            } else if liveCues.currentCueLabel != nil || liveCues.nextCueLabel != nil {
                // Indicación actual y siguiente en letra grande en vivo (26–30 pt actual, 20–24 pt siguiente)
                // aprovechando el espacio libre entre TRANSCURRIDO y RESTANTE sin aumentar la altura total.
                let currentSize: CGFloat = isLiveMode
                    ? metrics.liveCueTitleFontSize
                    : max(18, metrics.liveCueTitleFontSize - 6)
                let nextSize: CGFloat = isLiveMode
                    ? metrics.liveCueNextFontSize
                    : max(14, metrics.liveCueNextFontSize - 5)

                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if let current = liveCues.currentCueLabel {
                        Text(current.uppercased())
                            .font(.system(size: currentSize, weight: .black))
                            .foregroundStyle(liveCues.currentCueIsMissingAudio ? LiveTheme.accentWarning : LiveTheme.accentPlay)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.75)
                    }
                    if let next = liveCues.nextCueLabel {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text("→")
                                .font(.system(size: nextSize, weight: .bold))
                                .foregroundStyle(LiveTheme.textMuted)
                            Text(next)
                                .font(.system(size: nextSize, weight: .heavy))
                                .foregroundStyle(liveCues.nextCueIsMissingAudio ? LiveTheme.accentWarning : LiveTheme.accentCue)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .minimumScaleFactor(0.75)
                            if let countdown = liveCues.countdownText {
                                Text(countdown)
                                    .font(.system(size: nextSize, weight: .bold, design: .monospaced))
                                    .foregroundStyle(LiveTheme.textPrimary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isLiveMode ? LiveTheme.accentCue.opacity(0.75) : LiveTheme.borderSubtle, lineWidth: isLiveMode ? 1.5 : 1)
                )
                .frame(maxWidth: .infinity)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 1) {
                Text("RESTANTE")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(LiveTheme.textMuted)
                Text(TimeFormatting.remainingMMSS(remainingSeconds))
                    .font(.system(size: metrics.clockFontSize, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(
                        (positionStore.isActivelyPlaying && remainingSeconds <= 15.0)
                            ? LiveTheme.accentWarning
                            : LiveTheme.textPrimary
                    )
                    .lineLimit(1)
            }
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

/// Capa estática de picos de forma de onda, marcas de compás «1» y recortes inicio/fin: NO depende de `currentFrame`.
private struct StaticWaveformCanvas: View {
    let song: Song
    let waveform: SongWaveformData?
    let beatGrid: SongBeatGrid?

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

            // Marcas de compás «1» confirmadas por el usuario
            for marker in downbeats {
                let norm = Double(marker.frame) / Double(duration)
                let x = CGFloat(norm) * w
                var p = Path()
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: h))
                context.stroke(p, with: .color(LiveTheme.accentPlay.opacity(0.35)), lineWidth: 1)
            }

            // Picos de forma de onda
            let count = max(musicalPeaks.count, cuePeaks.count)
            if count > 0 {
                let step = w / CGFloat(count)
                let barWidth = max(1.2, step * 0.72)

                for i in 0..<count {
                    let normX = (Double(i) + 0.5) / Double(count)
                    let x = CGFloat(normX) * w
                    let inTrim = normX >= trimStartNorm && normX <= trimEndNorm

                    let mPeak = i < musicalPeaks.count ? CGFloat(musicalPeaks[i]) : 0
                    if mPeak > 0.005 {
                        let barH = max(2.0, mPeak * (h * 0.76))
                        let rect = CGRect(x: x - barWidth * 0.5, y: midY - barH * 0.5, width: barWidth, height: barH)
                        let color = inTrim ? Color.white.opacity(0.45) : Color.white.opacity(0.14)
                        context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
                    }

                    let cPeak = i < cuePeaks.count ? CGFloat(cuePeaks[i]) : 0
                    if cPeak > 0.02 {
                        let cueH = max(1.5, cPeak * min(7.0, h * 0.14))
                        let cueRect = CGRect(x: x - barWidth * 0.4, y: 3, width: barWidth * 0.8, height: cueH)
                        let cueColor = inTrim ? LiveTheme.accentCue.opacity(0.42) : Color.white.opacity(0.08)
                        context.fill(Path(cueRect), with: .color(cueColor))
                    }
                }
            }

            // Sombreado de regiones recortadas fuera de [trimStart, trimEnd]
            if trimStartNorm > 0.001 {
                let leftRect = CGRect(x: 0, y: 0, width: CGFloat(trimStartNorm) * w, height: h)
                context.fill(Path(leftRect), with: .color(.black.opacity(0.48)))
                var trimStartLine = Path()
                trimStartLine.move(to: CGPoint(x: leftRect.maxX, y: 0))
                trimStartLine.addLine(to: CGPoint(x: leftRect.maxX, y: h))
                context.stroke(trimStartLine, with: .color(LiveTheme.accentWarning.opacity(0.8)), lineWidth: 1.5)
            }
            if trimEndNorm < 0.999 {
                let startX = CGFloat(trimEndNorm) * w
                let rightRect = CGRect(x: startX, y: 0, width: w - startX, height: h)
                context.fill(Path(rightRect), with: .color(.black.opacity(0.48)))
                var trimEndLine = Path()
                trimEndLine.move(to: CGPoint(x: startX, y: 0))
                trimEndLine.addLine(to: CGPoint(x: startX, y: h))
                context.stroke(trimEndLine, with: .color(LiveTheme.accentWarning.opacity(0.8)), lineWidth: 1.5)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Superposición ligera del cabezal y zona reproducida: solo observa `positionStore`.
private struct IsolatedPlayheadOverlay: View {
    let positionStore: PlaybackPositionStore
    let song: Song
    let dragNormalizedPosition: Double?

    var body: some View {
        let duration = max(Int64(1), song.durationFrames)
        let trimStartNorm = Double(song.trimStartFrame) / Double(duration)
        let trimEndNorm = Double(song.trimEndFrame) / Double(duration)
        let playheadNorm: Double = {
            if let dragNorm = dragNormalizedPosition {
                return max(trimStartNorm, min(trimEndNorm, dragNorm))
            }
            return max(0.0, min(1.0, Double(positionStore.currentFrame) / Double(duration)))
        }()
        let tintColor = positionStore.isActivelyPlaying ? LiveTheme.accentPlay : LiveTheme.accentCue

        Canvas { context, size in
            let w = size.width
            let h = size.height
            let headX = max(1, min(w - 1, CGFloat(playheadNorm) * w))
            let startX = CGFloat(trimStartNorm) * w

            if headX > startX {
                let playedRect = CGRect(x: startX, y: 0, width: headX - startX, height: h)
                context.fill(Path(playedRect), with: .color(tintColor.opacity(0.18)))
            }

            var headPath = Path()
            headPath.move(to: CGPoint(x: headX, y: 0))
            headPath.addLine(to: CGPoint(x: headX, y: h))
            context.stroke(headPath, with: .color(.white), lineWidth: 2.5)

            let headCap = CGRect(x: headX - 4, y: 0, width: 8, height: 7)
            context.fill(Path(roundedRect: headCap, cornerRadius: 2), with: .color(.white))
        }
        .allowsHitTesting(false)
    }
}
