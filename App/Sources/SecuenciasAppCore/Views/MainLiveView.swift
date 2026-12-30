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

/// Pantalla principal en vivo de Secuencias para macOS (R5).
/// Adapta su altura para verse completa sin recortes a 1440×790 y 1120×700 incluso con 2 avisos y 16 pistas (Punto 2).
/// Observa solo estado estructural del motor (`store.engineState`) para evitar redibujos en cada sondeo (Punto 6).
public struct MainLiveView: View {
    public enum SidebarTab: String, CaseIterable, Identifiable {
        case setlist
        case library

        public var id: String { rawValue }
    }

    @Bindable var store: AppSessionStore
    private let layoutSizeOverride: CGSize?
    private let enforceWindowMinimumFrame: Bool

    @State private var sidebarTab: SidebarTab = .setlist
    @State private var measuredContainerSize: CGSize?

    public init(
        store: AppSessionStore,
        layoutSizeOverride: CGSize? = nil,
        enforceWindowMinimumFrame: Bool = true
    ) {
        self.store = store
        self.layoutSizeOverride = layoutSizeOverride
        self.enforceWindowMinimumFrame = enforceWindowMinimumFrame
    }

    private var visibleNoticeCount: Int {
        store.alerts.count
            + (store.cueMusicOverlap != nil ? 1 : 0)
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
            noticeCount: visibleNoticeCount
        )
    }

    public var body: some View {
        let metrics = activeLayoutMetrics

        ZStack {
            LiveTheme.canvasBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topStatusBar(metrics: metrics)
                    .padding(.horizontal, metrics.outerHorizontalPadding + 2)
                    .padding(.vertical, metrics.topBarVerticalPadding)
                    .background(LiveTheme.panelBackground)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(store.isLiveModeActive ? LiveTheme.accentLive.opacity(0.65) : LiveTheme.borderSubtle)
                            .frame(height: store.isLiveModeActive ? 2 : 1)
                    }

                // Banda de alertas operativas compactas en una línea (R3 / R4 / Punto 2)
                if !store.alerts.isEmpty {
                    alertsStrip(metrics: metrics)
                        .padding(.horizontal, metrics.outerHorizontalPadding)
                        .padding(.top, metrics.noticeTopPadding)
                }

                // Aviso C3 compacto de una línea cuando Click o Guía comparten salida con música
                if let overlap = store.cueMusicOverlap {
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

                // Parte superior: columna izquierda (Setlist/Biblioteca) + escenario principal en vivo
                HStack(alignment: .top, spacing: metrics.outerHorizontalPadding) {
                    leftSidebar(metrics: metrics)
                        .frame(width: metrics.sidebarWidth)
                        .frame(minHeight: 120, maxHeight: .infinity)

                    VStack(spacing: metrics.sectionVerticalSpacing) {
                        nowAndNextHeader(metrics: metrics)
                        WaveformTimelineView(store: store, metrics: metrics)
                        largeTransportControls(metrics: metrics)
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, metrics.outerHorizontalPadding)
                .padding(.top, metrics.sectionVerticalSpacing)
                .frame(maxHeight: .infinity)

                // Consola vertical por pista a todo el ancho de la ventana (con maestro fijo a la derecha)
                LiveMixerView(store: store, metrics: metrics)
                    .padding(.horizontal, metrics.outerHorizontalPadding)
                    .padding(.vertical, metrics.consoleOuterVerticalPadding)
                    .layoutPriority(1)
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

    private func updateMeasuredSize(_ size: CGSize) {
        guard layoutSizeOverride == nil, size.width > 100, size.height > 100 else { return }
        if let existing = measuredContainerSize,
           abs(existing.width - size.width) < 1.0,
           abs(existing.height - size.height) < 1.0 {
            return
        }
        measuredContainerSize = size
    }

    // MARK: - Barra superior

    private func topStatusBar(metrics: LiveLayoutMetrics) -> some View {
        let compact = metrics.isCompactTransport
        return HStack(spacing: compact ? 8 : 10) {
            // Identidad propia
            HStack(spacing: 7) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [LiveTheme.accentCue, LiveTheme.accentPlay],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: compact ? 24 : 28, height: compact ? 24 : 28)
                    Image(systemName: "waveform")
                        .font(.system(size: compact ? 12 : 14, weight: .bold))
                        .foregroundStyle(.black)
                }

                VStack(alignment: .leading, spacing: 0) {
                    Text("Secuencias")
                        .font(.system(size: compact ? 14 : 15, weight: .bold))
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(1)
                    if store.launchConfiguration.useSimulatedAudio {
                        Text("MODO SIMULADO • SIN SONIDO")
                            .font(.system(size: 8.5, weight: .black))
                            .foregroundStyle(LiveTheme.accentCue)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            // Pastilla de estado de interfaz de audio
            Button {
                store.isRoutingSheetPresented = true
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(deviceStatusDotColor)
                        .frame(width: 8, height: 8)

                    VStack(alignment: .leading, spacing: 0) {
                        Text(store.engineState.activeDevice?.name ?? "Seleccionar interfaz de audio")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(LiveTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(deviceStatusSubtitle)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(LiveTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, compact ? 4 : 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(deviceStatusDotColor.opacity(0.45), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Abrir configuración de salidas de audio y tono de prueba")

            // Pastilla de control remoto en red local (R6)
            Button {
                store.isRemoteControlSheetPresented = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: store.remoteStatus.isRunning ? "wifi" : "wifi.slash")
                        .font(.system(size: 11))
                        .foregroundStyle(store.remoteStatus.isRunning ? LiveTheme.accentCue : LiveTheme.textMuted)
                    Text(remoteStatusPillLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(store.remoteStatus.isRunning ? LiveTheme.textPrimary : LiveTheme.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, compact ? 5 : 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            store.remoteStatus.isRunning ? LiveTheme.accentCue.opacity(0.6) : LiveTheme.borderSubtle,
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .help("Configurar el control remoto en red local para iPad o teléfono")

            // Pastilla de diagnóstico / underruns
            Button {
                store.isDiagnosticsSheetPresented = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 11))
                        .foregroundStyle(store.diagnosticsUnderrunCount == 0 && store.diagnosticsDiskReadErrorCount == 0 ? LiveTheme.accentPlay : LiveTheme.accentDanger)
                    Text("Underruns: \(store.diagnosticsUnderrunCount)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(store.diagnosticsUnderrunCount == 0 ? LiveTheme.textPrimary : LiveTheme.accentDanger)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, compact ? 5 : 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(store.diagnosticsUnderrunCount == 0 ? LiveTheme.borderSubtle : LiveTheme.accentDanger, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Abrir panel de diagnóstico del motor de audio")

            // Acceso compacto al actualizador integrado
            Button {
                store.isUpdaterSheetPresented = true
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(LiveTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, compact ? 5 : 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(LiveTheme.elevatedSurface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("Buscar e instalar actualizaciones de Secuencias")

            // Interruptor prominente de MODO EN VIVO (R3 / R5)
            Button {
                Task {
                    await store.toggleLiveMode()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: store.isLiveModeActive ? "lock.shield.fill" : "lock.open")
                        .font(.system(size: 12.5, weight: .bold))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(store.isLiveModeActive ? "MODO EN VIVO" : "MODO EDICIÓN")
                            .font(.system(size: 11, weight: .black))
                            .lineLimit(1)
                        Text(store.isLiveModeActive ? "Bloqueado • Sin reposo" : "Bloquear edición")
                            .font(.system(size: 8.5, weight: .medium))
                            .opacity(0.85)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, compact ? 4 : 5)
                .background(
                    Capsule()
                        .fill(store.isLiveModeActive ? LiveTheme.accentLive : LiveTheme.elevatedSurface)
                )
                .foregroundStyle(store.isLiveModeActive ? .black : LiveTheme.textPrimary)
                .overlay(
                    Capsule()
                        .strokeBorder(store.isLiveModeActive ? LiveTheme.accentLive : LiveTheme.borderStrong, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Activa Modo en vivo para bloquear la edición e impedir que la Mac entre en reposo")
        }
    }

    private var remoteStatusPillLabel: String {
        guard store.remoteStatus.isRunning else {
            return "Remoto: Apagado"
        }
        let count = store.remoteStatus.pairedDevices.count
        return count == 0 ? "Remoto: Activo" : "Remoto: \(count)"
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
            return store.engineState.activeDevice?.isBluetooth == true ? LiveTheme.accentWarning : LiveTheme.accentCue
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
                    case .info: return LiveTheme.accentCue
                    }
                }()

                HStack(spacing: 8) {
                    Image(systemName: alert.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(accent)

                    Text(alert.title)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(1)

                    Text("— \(alert.message)")
                        .font(.system(size: 11))
                        .foregroundStyle(LiveTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 6)

                    if alert.kind == .sampleRateError && store.engineState.canSwitchDeviceTo48kHz {
                        Button("Cambiar a 48 kHz") {
                            Task {
                                await store.switchActiveDeviceSampleRateTo48kHz()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(LiveTheme.accentWarning)
                        .controlSize(.mini)
                        .disabled(store.engineState.transportState.isActivelyPlaying)
                        .help("Cambia la frecuencia de la interfaz a 48 kHz (afecta a otras apps que la usan)")
                    }

                    if alert.kind == .deviceUnselected || alert.kind == .routingInvalid || alert.kind == .routingReview || alert.kind == .deviceDisconnected || alert.kind == .sampleRateError || alert.kind == .sampleRateConversion {
                        Button("Abrir salidas") {
                            store.isRoutingSheetPresented = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    if alert.kind == .routingReview && store.engineState.routingValidation?.isValid == true {
                        Button("Confirmar ruta") {
                            Task {
                                await store.acknowledgeRoutingReview()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(LiveTheme.accentPlay)
                        .controlSize(.mini)
                    }

                    if alert.kind == .diskReadError {
                        Button("Diagnóstico") {
                            store.isDiagnosticsSheetPresented = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    if alert.isDismissible {
                        Button {
                            store.dismissAlert(alert)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(LiveTheme.textSecondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, metrics.noticeVerticalPadding)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(accent.opacity(0.16))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(accent.opacity(0.6), lineWidth: 1)
                )
                .help("\(alert.title): \(alert.message)")
            }
        }
    }

    private func cueMusicOverlapBanner(_ overlap: CueMusicOverlapReport, metrics: LiveLayoutMetrics) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(LiveTheme.accentWarning)

            Text("Click o Guía comparten salida con música")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(LiveTheme.textPrimary)
                .lineLimit(1)

            Text("— \(overlap.messageES)")
                .font(.system(size: 11))
                .foregroundStyle(LiveTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            if !store.isLiveModeActive {
                Button("Usar rutas recomendadas") {
                    store.isConfirmingRecommendedRoutes = true
                }
                .buttonStyle(.borderedProminent)
                .tint(LiveTheme.accentWarning)
                .controlSize(.mini)
                .accessibilityLabel("Usar rutas recomendadas para separar Click y Guía de la música")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, metrics.noticeVerticalPadding)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LiveTheme.accentWarning.opacity(0.18))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(LiveTheme.accentWarning.opacity(0.75), lineWidth: 1)
        )
        .help(overlap.messageES)
    }

    private func pendingSongSwitchBanner(_ pending: PendingSongSwitch, metrics: LiveLayoutMetrics) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.tap.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black)

            Text("Confirma el cambio a «\(pending.songTitle)» con una segunda pulsación")
                .font(.system(size: 11.5, weight: .black))
                .foregroundStyle(.black)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Button("Cancelar") {
                store.cancelPendingSongSwitch()
            }
            .buttonStyle(.bordered)
            .tint(.black)
            .controlSize(.mini)

            Button("Confirmar cambio") {
                Task {
                    await store.requestSelectSetlistItem(pending.targetItemID)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.black)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, metrics.noticeVerticalPadding)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LiveTheme.accentWarning)
        )
    }

    // MARK: - Columna izquierda (Setlist y Biblioteca)

    private func leftSidebar(metrics: LiveLayoutMetrics) -> some View {
        VStack(spacing: metrics.sectionVerticalSpacing) {
            Picker("", selection: $sidebarTab) {
                Text("Setlist").tag(SidebarTab.setlist)
                Text("Biblioteca (\(store.songs.count))").tag(SidebarTab.library)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if sidebarTab == .setlist {
                SetlistSidebarView(store: store)
            } else {
                LibrarySidebarView(store: store)
            }
        }
        .stageCard(padding: metrics.cardPadding)
    }

    // MARK: - Tarjeta Canción Actual y Siguiente (R5 / Punto 2)

    private func nowAndNextHeader(metrics: LiveLayoutMetrics) -> some View {
        HStack(alignment: .top, spacing: metrics.outerHorizontalPadding) {
            // Canción actual
            VStack(alignment: .leading, spacing: metrics.cardInnerSpacing) {
                HStack(spacing: 6) {
                    Text("CANCIÓN ACTUAL")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)

                    transportBadge

                    Spacer(minLength: 4)

                    if let song = store.currentSong, !store.isEditingLocked {
                        Button {
                            store.editingMetadataSong = song
                        } label: {
                            Label("Editar", systemImage: "pencil")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                Text(store.currentSong?.title ?? "Ninguna canción seleccionada")
                    .font(.system(size: metrics.songTitleFontSize, weight: .bold))
                    .foregroundStyle(LiveTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 6) {
                    if let song = store.currentSong {
                        if let key = song.musicalKey {
                            metadataChip("Tono \(key.rawValue)", accent: LiveTheme.accentCue)
                        }
                        if let bpm = song.tempoBPM {
                            metadataChip("\(Int(bpm.rounded())) BPM", accent: LiveTheme.textPrimary)
                        }
                        metadataChip(song.timeSignature.description, accent: LiveTheme.textSecondary)
                        metadataChip("\(song.tracks.count) pistas", accent: LiveTheme.textSecondary)

                        if let item = store.currentSetlistItem {
                            metadataChip(
                                "Al terminar: \(item.transitionMode.displayNameES)",
                                accent: item.transitionMode == .continueToNext ? LiveTheme.accentWarning : LiveTheme.textSecondary
                            )
                        }
                    } else {
                        Text("Importa una carpeta en Biblioteca y agrégala al setlist.")
                            .font(.system(size: 11))
                            .foregroundStyle(LiveTheme.textMuted)
                            .lineLimit(1)
                    }
                }
            }
            .stageCard(
                padding: metrics.cardPadding,
                borderColor: store.engineState.transportState.isActivelyPlaying
                    ? LiveTheme.accentPlay.opacity(0.75)
                    : LiveTheme.borderSubtle
            )
            .frame(maxWidth: .infinity, alignment: .leading)

            // Canción siguiente
            VStack(alignment: .leading, spacing: metrics.cardInnerSpacing) {
                HStack {
                    Text("SIGUIENTE")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Spacer()
                    if store.nextSong != nil {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(store.engineState.isNextSongPreloaded ? LiveTheme.accentPlay : LiveTheme.accentWarning)
                                .frame(width: 6, height: 6)
                            Text(store.engineState.isNextSongPreloaded ? "Precargada" : "Precargando…")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(store.engineState.isNextSongPreloaded ? LiveTheme.accentPlay : LiveTheme.accentWarning)
                        }
                    }
                }

                if let nextSong = store.nextSong {
                    Text(nextSong.title)
                        .font(.system(size: metrics.nextTitleFontSize, weight: .bold))
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 6) {
                        if let key = nextSong.musicalKey {
                            Text("Tono \(key.rawValue)")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(LiveTheme.accentCue)
                        }
                        if let bpm = nextSong.tempoBPM {
                            Text("\(Int(bpm.rounded())) BPM")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(LiveTheme.textSecondary)
                        }
                        Spacer()
                        Text(TimeFormatting.mmss(nextSong.effectiveDurationSeconds))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(LiveTheme.textSecondary)
                    }
                } else {
                    Text("Fin del setlist")
                        .font(.system(size: metrics.nextTitleFontSize, weight: .semibold))
                        .foregroundStyle(LiveTheme.textMuted)
                        .lineLimit(1)
                    Text("No hay más canciones después.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(LiveTheme.textMuted)
                        .lineLimit(1)
                }
            }
            .stageCard(padding: metrics.cardPadding, borderColor: store.nextSong != nil ? LiveTheme.accentCue.opacity(0.35) : LiveTheme.borderSubtle)
            .frame(width: metrics.nextCardWidth, alignment: .leading)
        }
    }

    private var transportBadge: some View {
        let label: String
        let color: Color
        switch store.engineState.transportState {
        case .playing:
            label = "REPRODUCIENDO"
            color = LiveTheme.accentPlay
        case .paused, .pausing:
            label = "EN PAUSA"
            color = LiveTheme.accentPause
        case .stopped, .stopping:
            label = "DETENIDA"
            color = LiveTheme.textMuted
        }

        return Text(label)
            .font(.system(size: 9.5, weight: .black))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.22)))
            .foregroundStyle(color)
    }

    private func metadataChip(_ text: String, accent: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(LiveTheme.elevatedSurface)
            )
            .foregroundStyle(accent)
    }

    // MARK: - Botones grandes de transporte en vivo (R5 / Punto 2)

    private func largeTransportControls(metrics: LiveLayoutMetrics) -> some View {
        let isPlaying = store.engineState.transportState.isActivelyPlaying
        let hasSong = (store.currentSong != nil)
        let isFaded = store.isMusicalFadedOrFading
        let isNextArmed = (store.pendingSongSwitch?.targetItemID == store.nextSetlistItem?.id && store.nextSetlistItem != nil)
        let h = metrics.transportButtonHeight
        let compact = metrics.isCompactTransport

        return HStack(spacing: compact ? 8 : 10) {
            // Botón gigante REPRODUCIR / PAUSAR [Espacio]
            Button {
                Task {
                    await store.togglePlayPause()
                }
            } label: {
                HStack(spacing: compact ? 8 : 10) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: compact ? 18 : 22, weight: .bold))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(isPlaying ? "PAUSAR" : "REPRODUCIR")
                            .font(.system(size: compact ? 15 : 17, weight: .black))
                            .lineLimit(1)
                        Text("Atajo: Espacio")
                            .font(.system(size: compact ? 9.5 : 10.5, weight: .semibold))
                            .opacity(0.8)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: h)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isPlaying ? LiveTheme.accentPause : LiveTheme.accentPlay)
                )
                .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
            .disabled(!hasSong || store.isBusyLoadingSong)
            .opacity(hasSong ? 1.0 : 0.45)

            // Botón grande VOLVER AL INICIO
            Button {
                Task {
                    await store.returnToStart()
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: compact ? 15 : 18, weight: .bold))
                    Text("INICIO")
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .black))
                        .lineLimit(1)
                }
                .frame(width: metrics.transportReturnWidth, height: h)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(LiveTheme.borderStrong, lineWidth: 1)
                )
                .foregroundStyle(LiveTheme.textPrimary)
            }
            .buttonStyle(.plain)
            .disabled(!hasSong)
            .opacity(hasSong ? 1.0 : 0.45)
            .help("Detener suavemente y volver al inicio de la canción")

            // Botón grande FADE [F]
            Button {
                Task {
                    await store.toggleMusicalFade()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isFaded ? "arrow.uturn.up.circle.fill" : "waveform.path.ecg")
                        .font(.system(size: compact ? 16 : 19, weight: .bold))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(isFaded ? "RESTAURAR" : "FADE")
                            .font(.system(size: compact ? 13 : 14.5, weight: .black))
                            .lineLimit(1)
                        Text(isFaded ? "Subir pistas [F]" : "Click sigue [F]")
                            .font(.system(size: compact ? 9 : 10, weight: .semibold))
                            .opacity(0.85)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minWidth: metrics.transportFadeMinWidth, minHeight: h, maxHeight: h)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isFaded ? LiveTheme.accentFade : LiveTheme.accentFade.opacity(0.24))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(LiveTheme.accentFade, lineWidth: 1.5)
                )
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(!hasSong)
            .opacity(hasSong ? 1.0 : 0.45)

            // Botón grande SIGUIENTE CANCIÓN (con segunda pulsación si está sonando)
            Button {
                Task {
                    await store.requestLoadNextSong()
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: compact ? 15 : 18, weight: .bold))
                    Text(isNextArmed ? "CONFIRMAR" : "SIGUIENTE")
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .black))
                        .lineLimit(1)
                }
                .frame(width: metrics.transportNextWidth, height: h)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isNextArmed ? LiveTheme.accentWarning : LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(isNextArmed ? LiveTheme.accentWarning : LiveTheme.borderStrong, lineWidth: 1.2)
                )
                .foregroundStyle(isNextArmed ? .black : LiveTheme.textPrimary)
            }
            .buttonStyle(.plain)
            .disabled(store.nextSetlistItem == nil || store.isBusyLoadingSong)
            .opacity(store.nextSetlistItem != nil ? 1.0 : 0.4)
            .help(isPlaying ? "Pulsa dos veces para cambiar a la siguiente canción mientras suena la actual" : "Cargar la siguiente canción")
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
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LiveTheme.accentCue)

                    Text(phaseDescription(progress))
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textSecondary)

                    ProgressView(
                        value: Double(progress.completedTracks),
                        total: Double(max(1, progress.totalTracks))
                    )
                    .frame(width: 300)

                    Text("Pista \(min(progress.completedTracks + 1, progress.totalTracks)) de \(progress.totalTracks)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(LiveTheme.textMuted)
                }
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(LiveTheme.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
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
                .font(.system(size: 12))
                .foregroundStyle(LiveTheme.textSecondary)

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(overlap.recommendedChanges) { change in
                        let changed = change.currentAssignment != change.recommendedAssignment
                        HStack(spacing: 10) {
                            Text(change.trackName)
                                .font(.system(size: 12, weight: .semibold))
                                .frame(width: 150, alignment: .leading)
                                .lineLimit(1)

                            Text(change.category.displayNameES)
                                .font(.system(size: 11))
                                .foregroundStyle(LiveTheme.categoryColor(for: change.category))
                                .frame(width: 85, alignment: .leading)

                            Text(change.currentAssignment.formattedLabel(for: device))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(changed ? LiveTheme.accentWarning : LiveTheme.textSecondary)
                                .frame(width: 100, alignment: .trailing)

                            Image(systemName: "arrow.right")
                                .font(.system(size: 10))
                                .foregroundStyle(LiveTheme.textMuted)

                            Text(change.recommendedAssignment.formattedLabel(for: device))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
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
