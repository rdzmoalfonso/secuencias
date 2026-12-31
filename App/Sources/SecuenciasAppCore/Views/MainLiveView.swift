import AppKit
import SequenceCore
import SwiftUI

/// Coordinador único de atajos de teclado en vivo (Espacio y F) para garantizar un solo monitor activo (Punto 8).
@MainActor
private final class LiveKeyboardShortcutCoordinator {
    static let shared = LiveKeyboardShortcutCoordinator()

    private var monitorToken: Any?
    private weak var activeStore: AppSessionStore?

    private init() {}

    func install(for store: AppSessionStore) {
        activeStore = store
        if monitorToken != nil {
            return
        }
        monitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let store = self.activeStore else { return event }

            // Ignorar repeticiones al mantener pulsada una tecla o si hay ventanas modales/alertas.
            if event.isARepeat || NSApp.modalWindow != nil {
                return event
            }

            // Ignorar si hay modificadores (Cmd, Ctrl, Option) o si un campo de texto tiene el foco.
            let blockingModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
            if !event.modifierFlags.intersection(blockingModifiers).isEmpty {
                return event
            }

            if let responder = NSApp.keyWindow?.firstResponder,
               responder is NSTextView || responder is NSText {
                return event
            }

            // No interceptar cuando hay hojas modales abiertas o una carga/importación en curso.
            if store.isRoutingSheetPresented
                || store.isDiagnosticsSheetPresented
                || store.isRemoteControlSheetPresented
                || store.isUpdaterSheetPresented
                || store.editingMetadataSong != nil
                || store.editingCueEvent != nil
                || store.isAddingNewCuePresented
                || store.isPulseSetupSheetPresented
                || store.isVoiceManagerSheetPresented
                || store.pendingLiveModeMissingRecordings != nil
                || store.pendingSetlistDeletion != nil
                || store.pendingSongDeletion != nil
                || store.pendingTemplateConflicts != nil
                || store.isConfirmingRecommendedRoutes
                || store.isImporting
                || store.isBusyLoadingSong {
                return event
            }

            // Espacio (keyCode 49): Reproducir o pausar.
            if event.keyCode == 49 {
                Task { @MainActor in
                    await store.togglePlayPause()
                }
                return nil
            }

            // F: Fade de pistas musicales (Click y Guía continúan).
            if event.charactersIgnoringModifiers?.lowercased() == "f" {
                Task { @MainActor in
                    await store.toggleMusicalFade()
                }
                return nil
            }

            return event
        }
    }

    func uninstall(for store: AppSessionStore) {
        guard activeStore === store else { return }
        if let token = monitorToken {
            NSEvent.removeMonitor(token)
            monitorToken = nil
        }
        activeStore = nil
    }
}

/// Clave de preferencia para medir en pruebas la posición real de la franja superior de transporte.
public struct TransportBarFramePreferenceKey: PreferenceKey {
    public static let coordinateSpaceName = MasterStripFramePreferenceKey.coordinateSpaceName
    public static let defaultValue: CGRect = .zero
    public static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

/// Clave de preferencia para verificar en pruebas que el ancho de la zona izquierda no depende del texto central.
public struct TopBarLeftZoneFramePreferenceKey: PreferenceKey {
    public static let defaultValue: CGRect = .zero
    public static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

/// Clave de preferencia para verificar en pruebas que el ancho de la zona derecha no depende del texto central.
public struct TopBarRightZoneFramePreferenceKey: PreferenceKey {
    public static let defaultValue: CGRect = .zero
    public static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

/// Pantalla principal en vivo de Secuencias para macOS (interfaz plana de consola).
/// Adapta su altura para verse completa sin recortes a 1440×790 y 1120×700 incluso con 2 avisos y 17 canales.
/// Observa solo estado estructural del motor (`store.engineState`) para evitar redibujos en cada sondeo (Punto 6).
public struct MainLiveView: View {
    @Bindable var store: AppSessionStore
    private let layoutSizeOverride: CGSize?
    private let enforceWindowMinimumFrame: Bool

    @State private var isLibraryPresented = false
    @State private var measuredContainerSize: CGSize?
    @AppStorage(LiveLayoutMetrics.waveformSplitRatioStorageKey)
    private var storedWaveformSplitRatio: Double = LiveLayoutMetrics.defaultWaveformSplitRatio
    @State private var dragStartSplitRatio: Double?
    @State private var draggingSplitRatio: Double?

    public init(
        store: AppSessionStore,
        layoutSizeOverride: CGSize? = nil,
        enforceWindowMinimumFrame: Bool = true,
        isLibraryInitiallyPresented: Bool = false
    ) {
        _isLibraryPresented = State(initialValue: isLibraryInitiallyPresented)
        self.store = store
        self.layoutSizeOverride = layoutSizeOverride
        self.enforceWindowMinimumFrame = enforceWindowMinimumFrame
    }

    private var visibleNoticeCount: Int {
        store.alerts.count
            + (store.unacknowledgedCueMusicOverlap != nil ? 1 : 0)
            + (store.pendingSongSwitch != nil ? 1 : 0)
    }

    private var activeLayoutMetrics: LiveLayoutMetrics {
        let referenceSize = layoutSizeOverride
            ?? measuredContainerSize
            ?? CGSize(
                width: LiveLayoutMetrics.minimumWindowWidth,
                height: LiveLayoutMetrics.minimumWindowHeight
            )
        return LiveLayoutMetrics.compute(
            availableWidth: referenceSize.width,
            availableHeight: referenceSize.height,
            noticeCount: visibleNoticeCount,
            waveformSplitRatio: draggingSplitRatio ?? storedWaveformSplitRatio,
            isLiveMode: store.isLiveModeActive
        )
    }

    public var body: some View {
        let metrics = activeLayoutMetrics

        ZStack {
            LiveTheme.canvasBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Franja 1: barra superior en tres zonas (transporte, información musical y sistema)
                topStatusBar(metrics: metrics)
                    .padding(.horizontal, metrics.outerHorizontalPadding)
                    .padding(.vertical, metrics.topBarVerticalPadding)
                    .background(LiveTheme.panelBackground)

                Rectangle()
                    .fill(store.isLiveModeActive ? LiveTheme.accentLive.opacity(0.75) : LiveTheme.borderSubtle)
                    .frame(height: 1)

                VStack(spacing: 0) {
                    // Franja 2: setlist horizontal compacto y contraíble
                    SetlistStripView(
                        store: store,
                        onOpenLibrary: {
                            if !store.isLiveModeActive {
                                isLibraryPresented = true
                            }
                        }
                    )

                    Rectangle()
                        .fill(LiveTheme.borderSubtle)
                        .frame(height: 1)

                    // Franja 3: onda en ejecución
                    WaveformTimelineView(store: store, metrics: metrics, isGestureInputEnabled: !isLibraryPresented)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Separador arrastrable entre forma de onda y mezclador (doble clic restablece ~41 % / ~45 %)
                    WaveformMixerSplitterView(
                        metrics: metrics,
                        coordinateSpaceName: MasterStripFramePreferenceKey.coordinateSpaceName,
                        onDragChanged: { verticalDelta in
                            let startRatio: Double
                            if let existing = dragStartSplitRatio {
                                startRatio = existing
                            } else {
                                startRatio = metrics.waveformSplitRatio
                                dragStartSplitRatio = startRatio
                            }
                            draggingSplitRatio = metrics.adjustedSplitRatio(
                                from: startRatio,
                                verticalDelta: verticalDelta
                            )
                        },
                        onDragEnded: {
                            if let finalRatio = draggingSplitRatio {
                                storedWaveformSplitRatio = finalRatio
                            }
                            dragStartSplitRatio = nil
                            draggingSplitRatio = nil
                        },
                        onReset: {
                            dragStartSplitRatio = nil
                            draggingSplitRatio = nil
                            withAnimation(.easeInOut(duration: 0.16)) {
                                storedWaveformSplitRatio = LiveLayoutMetrics.defaultWaveformSplitRatio
                            }
                        }
                    )

                    // Franja 4: mezclador plano a todo el ancho de la ventana (con MAESTRO fijo a la derecha)
                    LiveMixerView(store: store, metrics: metrics)
                        .layoutPriority(1)

                    // Avisos al pie, para que la reproducción y la onda no se muevan cuando aparece uno.
                    noticesFooter(metrics: metrics)
                }
                .overlay(alignment: .topTrailing) {
                    if isLibraryPresented && !store.isLiveModeActive {
                        LibraryPanelOverlay(store: store) { isLibraryPresented = false }
                    }
                }
            }

            // Superposición de progreso de importación (fuera del hilo principal)
            if store.isImporting {
                importProgressOverlay
            }
        }
        .coordinateSpace(name: MasterStripFramePreferenceKey.coordinateSpaceName)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        updateMeasuredSize(proxy.size)
                    }
                    .onChange(of: proxy.size) { _, newSize in
                        updateMeasuredSize(newSize)
                    }
            }
        )
        .preferredColorScheme(.dark)
        .frame(
            minWidth: enforceWindowMinimumFrame ? LiveLayoutMetrics.minimumWindowWidth : nil,
            minHeight: enforceWindowMinimumFrame ? LiveLayoutMetrics.minimumWindowHeight : nil
        )
        .sheet(isPresented: $store.isRoutingSheetPresented) {
            AudioRoutingSheet(store: store)
        }
        .sheet(isPresented: $store.isDiagnosticsSheetPresented) {
            DiagnosticsSheet(store: store)
        }
        .sheet(isPresented: $store.isRemoteControlSheetPresented) {
            RemoteControlSheet(store: store)
        }
        .sheet(isPresented: $store.isUpdaterSheetPresented) {
            UpdaterSheet(store: store)
        }
        .sheet(item: $store.editingMetadataSong) { song in
            SongMetadataEditorSheet(store: store, song: song)
        }
        .sheet(isPresented: $store.isConfirmingRecommendedRoutes) {
            if let overlap = store.cueMusicOverlap {
                RecommendedRoutesConfirmationSheet(
                    store: store,
                    overlap: overlap,
                    device: store.engineState.activeDevice
                )
            }
        }
        .sheet(isPresented: $store.isAddingNewCuePresented) {
            CueEditorSheet(
                store: store,
                existingCue: nil,
                initialFrame: store.playbackPosition.currentFrame
            )
        }
        .sheet(item: $store.editingCueEvent) { cue in
            CueEditorSheet(
                store: store,
                existingCue: cue,
                initialFrame: cue.targetFrame
            )
        }
        .sheet(isPresented: $store.isPulseSetupSheetPresented) {
            PulseSetupSheet(store: store)
        }
        .sheet(isPresented: $store.isVoiceManagerSheetPresented) {
            VoiceManagerSheet(store: store)
        }
        .alert(
            "Indicaciones sin grabar en el setlist",
            isPresented: Binding(
                get: { store.pendingLiveModeMissingRecordings != nil },
                set: { if !$0 { store.pendingLiveModeMissingRecordings = nil } }
            )
        ) {
            Button("Cancelar", role: .cancel) {
                store.pendingLiveModeMissingRecordings = nil
            }
            Button("Entrar al Modo en vivo") {
                Task { await store.confirmEnterLiveModeWithMissingRecordings() }
            }
        } message: {
            let lines = (store.pendingLiveModeMissingRecordings ?? []).map { entry in
                "• \(entry.songTitle): \(entry.phraseNames.joined(separator: ", "))"
            }.joined(separator: "\n")
            Text("Las siguientes indicaciones están marcadas como «Falta grabar» (se verán en pantalla pero no sonarán):\n\n\(lines)")
        }
        .alert(
            "¿Borrar canción de la biblioteca?",
            isPresented: Binding(
                get: { store.pendingSongDeletion != nil },
                set: { if !$0 { store.pendingSongDeletion = nil } }
            ),
            presenting: store.pendingSongDeletion
        ) { song in
            Button("Cancelar", role: .cancel) {
                store.pendingSongDeletion = nil
            }
            Button("Borrar canción", role: .destructive) {
                Task {
                    await store.confirmDeleteSong(song)
                }
            }
        } message: { song in
            Text("Se eliminará «\(song.title)» de la biblioteca local y de los setlists donde aparezca. Tus archivos originales en disco nunca se modifican.")
        }
        .onChange(of: store.pendingSongDeletion?.id) { _, id in
            if id != nil { isLibraryPresented = false }
        }
        .onChange(of: store.editingMetadataSong?.id) { _, id in
            if id != nil { isLibraryPresented = false }
        }
        .onChange(of: store.isLiveModeActive) { _, isLive in
            if isLive { isLibraryPresented = false }
        }
        .alert(
            "Resultado de la importación",
            isPresented: Binding(
                get: { store.lastBatchImportSummary != nil },
                set: { if !$0 { store.lastBatchImportSummary = nil } }
            ),
            presenting: store.lastBatchImportSummary
        ) { _ in
            Button("Entendido") {
                store.lastBatchImportSummary = nil
            }
        } message: { summary in
            let okText = summary.importedSongs.isEmpty
                ? "No se importó ninguna canción."
                : "Importadas correctamente: \(summary.importedSongs.map(\.title).joined(separator: ", "))."
            let failText = summary.failures.isEmpty
                ? ""
                : "\n\nCon errores:\n" + summary.failures.map { "• \($0.folderName): \($0.message)" }.joined(separator: "\n")
            Text(okText + failText)
        }
        .onAppear {
            installKeyboardShortcutsMonitor()
        }
        .onDisappear {
            removeKeyboardShortcutsMonitor()
        }
    }

    @ViewBuilder
    private func noticesFooter(metrics: LiveLayoutMetrics) -> some View {
        if visibleNoticeCount > 0 {
            VStack(spacing: 0) {
                // Banda de alertas operativas compactas en una línea (R3 / R4 / Punto 2)
                if !store.alerts.isEmpty {
                    alertsStrip(metrics: metrics)
                        .padding(.horizontal, metrics.outerHorizontalPadding)
                        .padding(.top, metrics.noticeTopPadding)
                }

                // Aviso C3 compacto de una línea cuando Click o Guía comparten salida con música
                if let overlap = store.unacknowledgedCueMusicOverlap {
                    cueMusicOverlapBanner(overlap, metrics: metrics)
                        .padding(.horizontal, metrics.outerHorizontalPadding)
                        .padding(.top, metrics.noticeTopPadding)
                }

                // Aviso compacto de una línea de segunda pulsación al cambiar de canción en reproducción (R5)
                if let pending = store.pendingSongSwitch {
                    pendingSongSwitchBanner(pending, metrics: metrics)
                        .padding(.horizontal, metrics.outerHorizontalPadding)
                        .padding(.top, metrics.noticeTopPadding)
                }
            }
            .padding(.bottom, metrics.noticeTopPadding)
            .background(LiveTheme.canvasBackground)
        }
    }

    private func updateMeasuredSize(_ size: CGSize) {
        guard layoutSizeOverride == nil, size.width > 100, size.height > 100 else { return }
        if let existing = measuredContainerSize,
           abs(existing.width - size.width) < 1.0,
           abs(existing.height - size.height) < 1.0 {
            return
        }
        measuredContainerSize = size
    }

    // MARK: - Barra superior (3 zonas independientes: transporte, información musical y sistema)

    private func topStatusBar(metrics: LiveLayoutMetrics) -> some View {
        HStack(spacing: 10) {
            // Zona izquierda — Transporte (ancho fijo e independiente del texto central)
            leftTransportZone(metrics: metrics)
                .fixedSize(horizontal: true, vertical: false)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: TopBarLeftZoneFramePreferenceKey.self,
                            value: proxy.frame(in: .named(TransportBarFramePreferenceKey.coordinateSpaceName))
                        )
                    }
                )
                .layoutPriority(2)

            topBarVerticalDivider

            // Zona central — Información musical en tiempo real (subvista aislada que observa playbackPosition)
            MusicalStatusView(store: store)
                .frame(maxWidth: .infinity, alignment: .center)
                .layoutPriority(1)

            topBarVerticalDivider

            // Zona derecha — Sistema (ancho fijo e independiente del texto central)
            rightSystemZone
                .fixedSize(horizontal: true, vertical: false)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: TopBarRightZoneFramePreferenceKey.self,
                            value: proxy.frame(in: .named(TransportBarFramePreferenceKey.coordinateSpaceName))
                        )
                    }
                )
                .layoutPriority(2)
        }
    }

    private func leftTransportZone(metrics: LiveLayoutMetrics) -> some View {
        HStack(spacing: 6) {
            bpmCell
            topBarVerticalDivider
            timeSignatureCell
            topBarVerticalDivider

            TransportClocksView(positionStore: store.playbackPosition, song: store.currentSong)

            // Transporte compacto: vive en la barra superior, así que nunca se mueve al aparecer avisos.
            transportControls(metrics: metrics)
                .fixedSize()
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: TransportBarFramePreferenceKey.self,
                            value: proxy.frame(in: .named(TransportBarFramePreferenceKey.coordinateSpaceName))
                        )
                    }
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("main-transport-bar")
        }
    }

    private var rightSystemZone: some View {
        HStack(spacing: 8) {
            // Interfaz de audio: punto verde cuando está conectada sin problemas o advertencia si hay algo por atender
            TopBarHoverButton(action: {
                store.isRoutingSheetPresented = true
            }) {
                HStack(spacing: 6) {
                    if deviceStatusIsHealthy {
                        Circle()
                            .fill(LiveTheme.accentPlay)
                            .frame(width: 8, height: 8)
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(deviceStatusDotColor)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text(store.engineState.activeDevice?.name ?? "Elegir interfaz")
                            .font(LiveTypography.bodySmallSemibold)
                            .foregroundStyle(LiveTheme.textPrimary)
                        if let detail = deviceDetailNeedingAttention {
                            Text(detail)
                                .font(LiveTypography.microNumericMedium)
                                .foregroundStyle(LiveTheme.textSecondary)
                        }
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 145, alignment: .leading)
                }
                .padding(.horizontal, 6)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .help("Salidas de audio y tono de prueba • \(deviceStatusSubtitle)")
            .accessibilityLabel("Interfaz de audio: \(store.engineState.activeDevice?.name ?? "sin elegir"). \(deviceStatusSubtitle)")
            .accessibilityIdentifier("top-bar-audio-device-button")

            topBarVerticalDivider

            // Selector Edición / En vivo (ancho estable para no mover el resto de la barra al cambiar de modo)
            Button {
                Task {
                    await store.toggleLiveMode()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: store.isLiveModeActive ? "lock.fill" : "lock.open")
                        .font(.system(size: 11, weight: .bold))
                    Text(store.isLiveModeActive ? "En vivo" : "Edición")
                        .font(LiveTypography.bodySmallBold)
                        .lineLimit(1)
                }
                .foregroundStyle(store.isLiveModeActive ? .black : LiveTheme.textPrimary)
                .padding(.horizontal, 10)
                .frame(minWidth: 88, minHeight: 30, maxHeight: 30)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(store.isLiveModeActive ? LiveTheme.accentLive : LiveTheme.controlBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(store.isLiveModeActive ? LiveTheme.accentLive : LiveTheme.borderSubtle, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .animation(.easeInOut(duration: 0.15), value: store.isLiveModeActive)
            .help(store.isLiveModeActive
                ? "Modo en vivo: edición bloqueada y la Mac no entra en reposo. Clic para volver a editar"
                : "Modo edición. Clic para pasar a Modo en vivo: bloquea la edición y evita que la Mac entre en reposo")
            .accessibilityLabel(store.isLiveModeActive ? "Modo en vivo activo" : "Modo edición activo")
            .accessibilityIdentifier("top-bar-mode-toggle")

            // Biblioteca: bloqueada en Modo en vivo para evitar modificaciones accidentales
            TopBarHoverButton(
                isDisabled: store.isLiveModeActive,
                action: {
                    if !store.isLiveModeActive {
                        isLibraryPresented.toggle()
                    }
                }
            ) {
                HStack(spacing: 6) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Biblioteca")
                        .font(LiveTypography.bodySmallSemibold)
                        .lineLimit(1)
                }
                .foregroundStyle(store.isLiveModeActive ? LiveTheme.textMuted : LiveTheme.textPrimary)
                .padding(.horizontal, 6)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .disabled(store.isLiveModeActive)
            .opacity(store.isLiveModeActive ? 0.45 : 1.0)
            .help(store.isLiveModeActive
                ? "Biblioteca bloqueada en Modo en vivo"
                : "Importar canciones y agregarlas al setlist")
            .accessibilityLabel(store.isLiveModeActive ? "Biblioteca (bloqueada en Modo en vivo)" : "Biblioteca")
            .accessibilityIdentifier("top-bar-library-button")

            // Menú de engranaje: acceso categorizado a canción, audio, voces, red, diagnóstico y actualizaciones
            settingsGearMenu
        }
    }

    private var topBarVerticalDivider: some View {
        Rectangle()
            .fill(LiveTheme.borderSubtle)
            .frame(width: 1, height: 18)
    }

    private var settingsGearMenu: some View {
        let beatGrid = store.activeCueDocument?.beatGrid
        let needsDownbeat = (beatGrid?.source == .detectedFromClick && beatGrid?.isDownbeatConfirmed == false)

        return Menu {
            if !store.isLiveModeActive, let song = store.currentSong {
                Section("Canción actual") {
                    Button {
                        store.editingMetadataSong = song
                    } label: {
                        Label("Editar canción, BPM y tonalidad…", systemImage: "music.note")
                    }

                    Button {
                        store.isPulseSetupSheetPresented = true
                    } label: {
                        Label(
                            needsDownbeat ? "Pulso y tiempo «1» (Confirmar «1»)…" : "Pulso y tiempo «1»…",
                            systemImage: "metronome"
                        )
                    }
                }
            }

            Section(store.isLiveModeActive ? "Audio y salidas" : "Audio y voces") {
                Button {
                    store.isRoutingSheetPresented = true
                } label: {
                    Label("Salidas de audio y tono de prueba…", systemImage: "slider.horizontal.3")
                }

                if !store.isLiveModeActive && store.currentSong != nil && store.engineState.activeDevice != nil {
                    Button {
                        store.requestSaveDeviceTemplateFromCurrentSong()
                    } label: {
                        Label("Usar estas salidas para canciones nuevas", systemImage: "square.and.arrow.down.on.square")
                    }
                }

                if !store.isLiveModeActive {
                    Button {
                        store.isVoiceManagerSheetPresented = true
                    } label: {
                        Label("Voces e indicaciones…", systemImage: "mic.fill")
                    }
                }
            }

            Section("Conexión y sistema") {
                Button {
                    store.isRemoteControlSheetPresented = true
                } label: {
                    Label(
                        remoteMenuItemLabel,
                        systemImage: store.remoteStatus.isRunning ? "wifi" : "wifi.slash"
                    )
                }

                Button {
                    store.isDiagnosticsSheetPresented = true
                } label: {
                    Label(
                        diagnosticsMenuItemLabel,
                        systemImage: "gauge.with.dots.needle.67percent"
                    )
                }
            }

            Section("Aplicación") {
                Button {
                    store.isUpdaterSheetPresented = true
                } label: {
                    Label("Buscar actualizaciones…", systemImage: "arrow.down.circle")
                }
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "gearshape")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(hasDiagnosticProblem ? LiveTheme.textPrimary : LiveTheme.textSecondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())

                if hasDiagnosticProblem {
                    Circle()
                        .fill(LiveTheme.accentDanger)
                        .frame(width: 7, height: 7)
                        .offset(x: -4, y: 4)
                }
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(gearMenuHelpText)
        .accessibilityLabel(gearMenuAccessibilityLabel)
        .accessibilityIdentifier("top-bar-settings-menu")
    }

    private var hasDiagnosticProblem: Bool {
        store.diagnosticsUnderrunCount > 0 || store.diagnosticsDiskReadErrorCount > 0
    }

    private var diagnosticProblemSummary: String {
        var parts: [String] = []
        if store.diagnosticsUnderrunCount > 0 {
            parts.append("Underruns: \(store.diagnosticsUnderrunCount)")
        }
        if store.diagnosticsDiskReadErrorCount > 0 {
            parts.append("Errores de disco: \(store.diagnosticsDiskReadErrorCount)")
        }
        return parts.joined(separator: " • ")
    }

    private var remoteMenuItemLabel: String {
        guard store.remoteStatus.isRunning else {
            return "Control remoto • Apagado"
        }
        let count = store.remoteStatus.pairedDevices.count
        let phonesText = count == 1 ? "1 teléfono" : "\(count) teléfonos"
        return "Control remoto • Activo (\(phonesText))"
    }

    private var diagnosticsMenuItemLabel: String {
        if store.diagnosticsDiskReadErrorCount > 0 {
            return "Diagnóstico • \(store.diagnosticsUnderrunCount) underruns, \(store.diagnosticsDiskReadErrorCount) errores de disco"
        }
        return "Diagnóstico • Underruns: \(store.diagnosticsUnderrunCount)"
    }

    private var gearMenuHelpText: String {
        if hasDiagnosticProblem {
            return "Atención en diagnóstico (\(diagnosticProblemSummary)) • Canción, audio, voces, control remoto, diagnóstico y actualizaciones"
        }
        return "Menú general: canción, audio y voces, \(remoteMenuItemLabel), \(diagnosticsMenuItemLabel) y actualizaciones"
    }

    private var gearMenuAccessibilityLabel: String {
        if hasDiagnosticProblem {
            return "Menú general. Atención: \(diagnosticProblemSummary)"
        }
        return "Menú general de configuración"
    }

    /// Segunda línea de la interfaz de audio: `nil` cuando está conectada a 48 kHz y sin nada pendiente.
    private var deviceDetailNeedingAttention: String? {
        if store.launchConfiguration.useSimulatedAudio {
            return "Simulada • Sin sonido"
        }
        if case .connected = store.engineState.deviceConnectionState,
           store.engineState.outputSampleRateMode == .native48kHz {
            return nil
        }
        return deviceStatusSubtitle
    }

    /// Indica si la interfaz está conectada, a 48 kHz y sin avisos pendientes de ruta o reconexión.
    private var deviceStatusIsHealthy: Bool {
        guard case .connected = store.engineState.deviceConnectionState else {
            return false
        }
        guard store.engineState.activeDevice != nil else {
            return false
        }
        if store.engineState.routingValidation?.isValid == false {
            return false
        }
        if store.engineState.canSwitchDeviceTo48kHz
            || store.engineState.isConvertingSampleRate
            || store.engineState.requiresRoutingReview {
            return false
        }
        return true
    }

    private var deviceStatusDotColor: Color {
        if case .disconnected = store.engineState.deviceConnectionState {
            return LiveTheme.accentDanger
        }
        if store.engineState.activeDevice == nil {
            return LiveTheme.accentWarning
        }
        if store.engineState.routingValidation?.isValid == false {
            return LiveTheme.accentDanger
        }
        if store.engineState.canSwitchDeviceTo48kHz {
            return LiveTheme.accentWarning
        }
        if store.engineState.isConvertingSampleRate {
            return LiveTheme.accentWarning
        }
        if case .reconnectedAwaitingOperator = store.engineState.deviceConnectionState {
            return LiveTheme.accentWarning
        }
        if store.engineState.requiresRoutingReview {
            return LiveTheme.accentWarning
        }
        return LiveTheme.accentPlay
    }

    private var deviceStatusSubtitle: String {
        switch store.engineState.deviceConnectionState {
        case .unselected:
            return "Sin interfaz • No usa bocinas de Mac"
        case .disconnected(_, let name, _):
            return "Desconectada: \(name)"
        case .reconnectedAwaitingOperator(let dev):
            return "Reconectada • \(dev.outputChannelCount) sal. • Detenida"
        case .connected(let dev):
            let rate = TimeFormatting.sampleRate(dev.nominalSampleRate)
            switch store.engineState.outputSampleRateMode {
            case .native48kHz:
                return "\(dev.outputChannelCount) salidas • \(rate)"
            case .awaitingSwitchTo48kHz:
                return "\(dev.outputChannelCount) sal. • \(rate) (cambiar a 48 kHz)"
            case .convertingForRehearsal:
                if dev.isBluetooth {
                    return "\(dev.outputChannelCount) sal. • 48→\(rate) • Ensayo • BT con retraso"
                }
                return "\(dev.outputChannelCount) sal. • 48→\(rate) • Ensayo"
            }
        }
    }

    // MARK: - Banda de alertas operativas compactas (una línea, Punto 2)

    private func alertsStrip(metrics: LiveLayoutMetrics) -> some View {
        VStack(spacing: 4) {
            ForEach(store.alerts) { alert in
                let accent: Color = {
                    switch alert.severity {
                    case .critical: return LiveTheme.accentDanger
                    case .warning: return LiveTheme.accentWarning
                    case .info: return LiveTheme.accentPlay
                    }
                }()

                HStack(spacing: 8) {
                    Image(systemName: alert.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(accent)

                    Text(alert.title)
                        .font(LiveTypography.bodySmallBold)
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(1)

                    Text("— \(alert.message)")
                        .font(LiveTypography.microMedium)
                        .foregroundStyle(LiveTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 6)

                    if alert.kind == .sampleRateError && store.engineState.canSwitchDeviceTo48kHz {
                        Button {
                            Task {
                                await store.switchActiveDeviceSampleRateTo48kHz()
                            }
                        } label: {
                            Text("Cambiar a 48 kHz")
                                .font(LiveTypography.microSemibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(LiveTheme.accentWarning)
                        .controlSize(.small)
                        .disabled(store.engineState.transportState.isActivelyPlaying)
                        .help("Cambia la frecuencia de la interfaz a 48 kHz (afecta a otras apps que la usan)")
                    }

                    if alert.kind == .deviceUnselected || alert.kind == .routingInvalid || alert.kind == .routingReview || alert.kind == .deviceDisconnected || alert.kind == .sampleRateError || alert.kind == .sampleRateConversion {
                        Button {
                            store.isRoutingSheetPresented = true
                        } label: {
                            Text("Abrir salidas")
                                .font(LiveTypography.microSemibold)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if alert.kind == .routingReview && store.engineState.routingValidation?.isValid == true {
                        Button {
                            Task {
                                await store.acknowledgeRoutingReview()
                            }
                        } label: {
                            Text("Confirmar ruta")
                                .font(LiveTypography.microSemibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(LiveTheme.accentPlay)
                        .controlSize(.small)
                    }

                    if alert.kind == .diskReadError {
                        Button {
                            store.isDiagnosticsSheetPresented = true
                        } label: {
                            Text("Diagnóstico")
                                .font(LiveTypography.microSemibold)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if alert.isDismissible {
                        Button {
                            store.dismissAlert(alert)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .frame(width: 24, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(LiveTheme.textSecondary)
                        .accessibilityLabel("Cerrar aviso")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, metrics.noticeVerticalPadding)
                .background(accent.opacity(0.14))
                .overlay(
                    Rectangle()
                        .strokeBorder(accent.opacity(0.55), lineWidth: 1)
                )
                .help("\(alert.title): \(alert.message)")
            }
        }
    }

    private func cueMusicOverlapBanner(_ overlap: CueMusicOverlapReport, metrics: LiveLayoutMetrics) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(LiveTheme.accentWarning)

            Text("Click o Guía comparten salida con música")
                .font(LiveTypography.bodySmallBold)
                .foregroundStyle(LiveTheme.textPrimary)
                .lineLimit(1)

            Text("— \(overlap.messageES)")
                .font(LiveTypography.microMedium)
                .foregroundStyle(LiveTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            if !store.isLiveModeActive {
                Button {
                    store.isConfirmingRecommendedRoutes = true
                } label: {
                    Text("Usar rutas recomendadas")
                        .font(LiveTypography.microSemibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(LiveTheme.accentWarning)
                .controlSize(.small)
                .accessibilityLabel("Usar rutas recomendadas para separar Click y Guía de la música")
            }

            Button {
                store.acknowledgeCueMusicOverlap()
            } label: {
                Text("Enterado")
                    .font(LiveTypography.microSemibold)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Cerrar este aviso sin cambiar las salidas. Vuelve a salir si las cambias, en otra canción o al abrir la app de nuevo")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, metrics.noticeVerticalPadding)
        .background(LiveTheme.accentWarning.opacity(0.16))
        .overlay(
            Rectangle()
                .strokeBorder(LiveTheme.accentWarning.opacity(0.65), lineWidth: 1)
        )
        .help(overlap.messageES)
    }

    private func pendingSongSwitchBanner(_ pending: PendingSongSwitch, metrics: LiveLayoutMetrics) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.tap.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black)

            Text("Confirma el cambio a «\(pending.songTitle)» con una segunda pulsación")
                .font(LiveTypography.bodySmallBold)
                .foregroundStyle(.black)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Button {
                store.cancelPendingSongSwitch()
            } label: {
                Text("Cancelar")
                    .font(LiveTypography.microSemibold)
            }
            .buttonStyle(.bordered)
            .tint(.black)
            .controlSize(.small)

            Button {
                Task {
                    await store.requestSelectSetlistItem(pending.targetItemID)
                }
            } label: {
                Text("Confirmar cambio")
                    .font(LiveTypography.microBold)
            }
            .buttonStyle(.borderedProminent)
            .tint(.black)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, metrics.noticeVerticalPadding)
        .background(LiveTheme.accentWarning)
    }

    // MARK: - Tempo y compás

    private var bpmCell: some View {
        let bpm = store.currentSong?.tempoBPM ?? store.activeCueDocument?.beatGrid.averageBPM
        let bpmText = bpm.map { "\(Int($0.rounded()))" } ?? "—"
        return VStack(spacing: 0) {
            Text(bpmText)
                .font(LiveTypography.bodyNumericBold)
                .foregroundStyle(LiveTheme.textPrimary)
            Text("BPM")
                .font(LiveTypography.microMedium)
                .foregroundStyle(LiveTheme.textSecondary)
        }
        .lineLimit(1)
        .frame(width: 36)
        .help("Tempo actual en pulsos por minuto")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Tempo: \(bpmText) BPM")
    }

    private var timeSignatureCell: some View {
        let sigText = store.currentSong?.timeSignature.description ?? "—"
        return Text(sigText)
            .font(LiveTypography.bodySmallNumeric)
            .foregroundStyle(LiveTheme.textPrimary)
            .lineLimit(1)
            .frame(width: 28)
            .help("Compás musical")
            .accessibilityLabel("Compás: \(sigText)")
    }

    // MARK: - Botones de transporte sin caja (INICIO, REPRODUCIR/PAUSAR círculo verde menta 34 pt, SIGUIENTE, FADE)

    private func transportControls(metrics: LiveLayoutMetrics) -> some View {
        let isPlaying = store.engineState.transportState.isActivelyPlaying
        let hasSong = (store.currentSong != nil)
        let isFaded = store.isMusicalFadedOrFading
        let isNextArmed = (store.pendingSongSwitch?.targetItemID == store.nextSetlistItem?.id && store.nextSetlistItem != nil)
        let playSize = metrics.transportButtonHeight // 34 pt
        let playTitle = isPlaying ? "Pausar" : "Reproducir"

        return HStack(spacing: 4) {
            // 1) VOLVER AL INICIO (solo icono sin caja, área mínima 32×32)
            TopBarHoverButton(isDisabled: !hasSong) {
                Task { await store.returnToStart() }
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(LiveTheme.textPrimary)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .disabled(!hasSong)
            .opacity(hasSong ? 1.0 : 0.4)
            .help("Volver al inicio: detiene suavemente y regresa al principio de la canción")
            .accessibilityLabel("Volver al inicio")
            .accessibilityIdentifier("transport-start-button")

            // 2) REPRODUCIR / PAUSAR [Espacio] (círculo verde menta 34 pt)
            Button {
                Task { await store.togglePlayPause() }
            } label: {
                ZStack {
                    Circle()
                        .fill(LiveTheme.accentPlay)
                        .frame(width: playSize, height: playSize)
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.black)
                        .offset(x: isPlaying ? 0 : 1)
                }
                .frame(minWidth: playSize, minHeight: playSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasSong || store.isBusyLoadingSong)
            .opacity(hasSong ? 1.0 : 0.4)
            .help("\(playTitle) (Espacio)")
            .accessibilityLabel(playTitle)
            .accessibilityIdentifier("transport-play-button")

            // 3) SIGUIENTE CANCIÓN (solo icono sin caja, área mínima 32×32; ámbar cuando está armado)
            TopBarHoverButton(isDisabled: store.nextSetlistItem == nil || store.isBusyLoadingSong) {
                Task { await store.requestLoadNextSong() }
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(isNextArmed ? LiveTheme.accentWarning : LiveTheme.textPrimary)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .disabled(store.nextSetlistItem == nil || store.isBusyLoadingSong)
            .opacity(store.nextSetlistItem != nil ? 1.0 : 0.4)
            .help(isPlaying ? "Pulsa dos veces para cambiar a la siguiente canción mientras suena la actual" : "Cargar la siguiente canción")
            .accessibilityLabel(isNextArmed ? "Confirmar siguiente canción" : "Siguiente canción")
            .accessibilityIdentifier("transport-next-button")

            // 4) FADE [F] (curva FadeCurveIcon sin caja, área mínima 32×32; verde cuando está activo)
            TopBarHoverButton(isDisabled: !hasSong) {
                Task { await store.toggleMusicalFade() }
            } label: {
                FadeCurveIcon()
                    .scaleEffect(x: isFaded ? -1 : 1)
                    .frame(width: 15, height: 14)
                    .foregroundStyle(isFaded ? LiveTheme.accentPlay : LiveTheme.textPrimary)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .disabled(!hasSong)
            .opacity(hasSong ? 1.0 : 0.4)
            .help(isFaded ? "Volver a subir las pistas musicales (F)" : "Bajar las pistas musicales; el click y la guía siguen (F)")
            .accessibilityLabel(isFaded ? "Subir las pistas" : "Fade")
            .accessibilityIdentifier("transport-fade-button")
        }
    }

    // MARK: - Superposición de progreso de importación

    private var importProgressOverlay: some View {
        ZStack {
            Color.black.opacity(0.65)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)

                Text("Importando canción a 48 kHz…")
                    .font(.title3.bold())
                    .foregroundStyle(LiveTheme.textPrimary)

                if let progress = store.importProgress {
                    Text(progress.songTitle)
                        .font(LiveTypography.subheadlineSemibold)
                        .foregroundStyle(LiveTheme.accentPlay)

                    Text(phaseDescription(progress))
                        .font(LiveTypography.bodySmallRegular)
                        .foregroundStyle(LiveTheme.textSecondary)

                    ProgressView(
                        value: Double(progress.completedTracks),
                        total: Double(max(1, progress.totalTracks))
                    )
                    .frame(width: 300)

                    Text("Pista \(min(progress.completedTracks + 1, progress.totalTracks)) de \(progress.totalTracks)")
                        .font(LiveTypography.microNumericMedium)
                        .foregroundStyle(LiveTheme.textMuted)
                }
            }
            .padding(24)
            .background(LiveTheme.panelBackground)
            .overlay(
                Rectangle()
                    .strokeBorder(LiveTheme.borderStrong, lineWidth: 1)
            )
        }
    }

    private func phaseDescription(_ progress: ImportProgress) -> String {
        switch progress.phase {
        case .converting:
            return "Convirtiendo «\(progress.currentFileName)» a PCM de 48 kHz…"
        case .paddingSilence:
            return "Alineando «\(progress.currentFileName)» con silencio al final…"
        case .saving:
            return "Guardando canción en la biblioteca local…"
        }
    }

    // MARK: - Monitor único de atajos globales de ventana (Espacio y F, R5 / Punto 8)

    private func installKeyboardShortcutsMonitor() {
        LiveKeyboardShortcutCoordinator.shared.install(for: store)
    }

    private func removeKeyboardShortcutsMonitor() {
        LiveKeyboardShortcutCoordinator.shared.uninstall(for: store)
    }
}

/// Hoja de vista previa y confirmación para aplicar las rutas recomendadas (C3).
private struct RecommendedRoutesConfirmationSheet: View {
    @Bindable var store: AppSessionStore
    let overlap: CueMusicOverlapReport
    let device: AudioOutputDeviceInfo?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Aplicar rutas recomendadas")
                .font(.title3.bold())

            Text("Así quedarían las salidas de las pistas de «\(store.currentSong?.title ?? "la canción actual")» en «\(device?.name ?? "esta interfaz")» para separar Click y Guía de la música:")
                .font(LiveTypography.bodySmallRegular)
                .foregroundStyle(LiveTheme.textSecondary)

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(overlap.recommendedChanges) { change in
                        let changed = change.currentAssignment != change.recommendedAssignment
                        HStack(spacing: 10) {
                            Text(change.trackName)
                                .font(LiveTypography.bodySmallSemibold)
                                .frame(width: 150, alignment: .leading)
                                .lineLimit(1)

                            Text(change.category.displayNameES)
                                .font(LiveTypography.microMedium)
                                .foregroundStyle(LiveTheme.categoryColor(for: change.category))
                                .frame(width: 85, alignment: .leading)

                            Text(change.currentAssignment.formattedLabel(for: device))
                                .font(LiveTypography.microNumericMedium)
                                .foregroundStyle(changed ? LiveTheme.accentWarning : LiveTheme.textSecondary)
                                .frame(width: 100, alignment: .trailing)

                            Image(systemName: "arrow.right")
                                .font(.system(size: 11))
                                .foregroundStyle(LiveTheme.textMuted)

                            Text(change.recommendedAssignment.formattedLabel(for: device))
                                .font(LiveTypography.microNumericBold)
                                .foregroundStyle(changed ? LiveTheme.accentPlay : LiveTheme.textSecondary)
                                .frame(width: 100, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(LiveTheme.elevatedSurface)
                        )
                    }
                }
            }
            .frame(maxHeight: 280)

            HStack {
                Spacer()
                Button("Cancelar") {
                    store.isConfirmingRecommendedRoutes = false
                    dismiss()
                }
                Button("Confirmar y aplicar") {
                    Task {
                        await store.applyRecommendedRoutesForCurrentSong()
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(LiveTheme.accentPlay)
            }
        }
        .padding(20)
        .frame(width: 560)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
    }
}

/// Botón plano de barra superior con realce discreto al pasar el cursor (150 ms).
private struct TopBarHoverButton<Label: View>: View {
    let isDisabled: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isHovered = false

    init(
        isDisabled: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.isDisabled = isDisabled
        self.action = action
        self.label = label
    }

    var body: some View {
        Button(action: action) {
            label()
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(!isDisabled && isHovered ? LiveTheme.hoverRowSurface : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }
}

/// Curva de volumen que baja (Fade); reflejada significa volver a subir.
private struct FadeCurveIcon: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.maxY),
            control: CGPoint(x: rect.minX + rect.width * 0.2, y: rect.maxY - rect.height * 0.08)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private extension SongBeatGrid {
    /// Tempo medido en el click (o puesto a mano), para mostrarlo cuando la canción no lo trae escrito.
    var averageBPM: Double? {
        if let manualTempoBPM { return manualTempoBPM }
        guard beatFrames.count > 8 else { return nil }
        let gaps = zip(beatFrames.dropFirst(), beatFrames).map { $0 - $1 }.sorted()
        let median = gaps[gaps.count / 2]
        return median > 0 ? 60 * LibraryAudioFormat.sampleRate / Double(median) : nil
    }
}
