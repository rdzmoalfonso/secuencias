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
                || store.editingMetadataSong != nil
                || store.pendingSetlistDeletion != nil
                || store.pendingSongDeletion != nil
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
public struct MainLiveView: View {
    public enum SidebarTab: String, CaseIterable, Identifiable {
        case setlist
        case library

        public var id: String { rawValue }
    }

    @Bindable var store: AppSessionStore
    @State private var sidebarTab: SidebarTab = .setlist

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            LiveTheme.canvasBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topStatusBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(LiveTheme.panelBackground)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(store.isLiveModeActive ? LiveTheme.accentLive.opacity(0.65) : LiveTheme.borderSubtle)
                            .frame(height: store.isLiveModeActive ? 2 : 1)
                    }

                // Banda de alertas operativas críticas y avisos (R3 / R4)
                if !store.alerts.isEmpty {
                    alertsStrip
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                }

                // Aviso de segunda pulsación al intentar cambiar de canción en reproducción (R5)
                if let pending = store.pendingSongSwitch {
                    pendingSongSwitchBanner(pending)
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                }

                // Contenido principal: columna izquierda (Setlist/Biblioteca) + escenario principal en vivo
                HStack(alignment: .top, spacing: 14) {
                    leftSidebar
                        .frame(width: 318)

                    ScrollView {
                        VStack(spacing: 12) {
                            nowAndNextHeader
                            WaveformTimelineView(store: store)
                            largeTransportControls
                            LiveMixerView(store: store)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(14)
            }

            // Superposición de progreso de importación (fuera del hilo principal)
            if store.isImporting {
                importProgressOverlay
            }
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 1120, minHeight: 720)
        .sheet(isPresented: $store.isRoutingSheetPresented) {
            AudioRoutingSheet(store: store)
        }
        .sheet(isPresented: $store.isDiagnosticsSheetPresented) {
            DiagnosticsSheet(store: store)
        }
        .sheet(isPresented: $store.isRemoteControlSheetPresented) {
            RemoteControlSheet(store: store)
        }
        .sheet(item: $store.editingMetadataSong) { song in
            SongMetadataEditorSheet(store: store, song: song)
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

    // MARK: - Barra superior

    private var topStatusBar: some View {
        HStack(spacing: 12) {
            // Identidad propia
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [LiveTheme.accentCue, LiveTheme.accentPlay],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 30, height: 30)
                    Image(systemName: "waveform")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black)
                }

                VStack(alignment: .leading, spacing: 0) {
                    Text("Secuencias")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(LiveTheme.textPrimary)
                    if store.launchConfiguration.useSimulatedAudio {
                        Text("MODO SIMULADO • SIN SONIDO")
                            .font(.system(size: 9, weight: .black))
                            .foregroundStyle(LiveTheme.accentCue)
                    }
                }
            }

            Spacer()

            // Pastilla de estado de interfaz de audio
            Button {
                store.isRoutingSheetPresented = true
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(deviceStatusDotColor)
                        .frame(width: 9, height: 9)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(store.snapshot.activeDevice?.name ?? "Seleccionar interfaz de audio")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(LiveTheme.textPrimary)
                            .lineLimit(1)
                        Text(deviceStatusSubtitle)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(LiveTheme.textSecondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(deviceStatusDotColor.opacity(0.45), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Abrir configuración de salidas de audio y tono de prueba")

            // Pastilla de control remoto en red local (R6)
            Button {
                store.isRemoteControlSheetPresented = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: store.remoteStatus.isRunning ? "wifi" : "wifi.slash")
                        .foregroundStyle(store.remoteStatus.isRunning ? LiveTheme.accentCue : LiveTheme.textMuted)
                    Text(remoteStatusPillLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(store.remoteStatus.isRunning ? LiveTheme.textPrimary : LiveTheme.textSecondary)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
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
                HStack(spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .foregroundStyle(store.diagnostics.underrunCount == 0 && store.diagnostics.diskReadErrorCount == 0 ? LiveTheme.accentPlay : LiveTheme.accentDanger)
                    Text("Underruns: \(store.diagnostics.underrunCount)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(store.diagnostics.underrunCount == 0 ? LiveTheme.textPrimary : LiveTheme.accentDanger)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(store.diagnostics.underrunCount == 0 ? LiveTheme.borderSubtle : LiveTheme.accentDanger, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Abrir panel de diagnóstico del motor de audio")

            // Interruptor prominente de MODO EN VIVO (R3 / R5)
            Button {
                Task {
                    await store.toggleLiveMode()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: store.isLiveModeActive ? "lock.shield.fill" : "lock.open")
                        .font(.system(size: 14, weight: .bold))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(store.isLiveModeActive ? "MODO EN VIVO" : "MODO EDICIÓN")
                            .font(.system(size: 12, weight: .black))
                        Text(store.isLiveModeActive ? "Edición bloqueada • Sin reposo" : "Pulsa para bloquear edición")
                            .font(.system(size: 9, weight: .medium))
                            .opacity(0.85)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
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
        if case .disconnected = store.snapshot.deviceConnectionState {
            return LiveTheme.accentDanger
        }
        if store.snapshot.activeDevice == nil {
            return LiveTheme.accentWarning
        }
        if store.snapshot.routingValidation?.isValid == false {
            return LiveTheme.accentDanger
        }
        if abs(store.diagnostics.sampleRate - LibraryAudioFormat.sampleRate) > 1.0 {
            return LiveTheme.accentDanger
        }
        if case .reconnectedAwaitingOperator = store.snapshot.deviceConnectionState {
            return LiveTheme.accentWarning
        }
        if store.snapshot.requiresRoutingReview {
            return LiveTheme.accentWarning
        }
        return LiveTheme.accentPlay
    }

    private var deviceStatusSubtitle: String {
        switch store.snapshot.deviceConnectionState {
        case .unselected:
            return "Sin interfaz • No usa bocinas de Mac"
        case .disconnected(_, let name, _):
            return "Desconectada: \(name)"
        case .reconnectedAwaitingOperator(let dev):
            return "Reconectada • \(dev.outputChannelCount) sal. • Detenida"
        case .connected(let dev):
            let rate = TimeFormatting.sampleRate(dev.nominalSampleRate)
            return "\(dev.outputChannelCount) salidas • \(rate)"
        }
    }

    // MARK: - Banda de alertas operativas

    private var alertsStrip: some View {
        VStack(spacing: 6) {
            ForEach(store.alerts) { alert in
                let accent: Color = {
                    switch alert.severity {
                    case .critical: return LiveTheme.accentDanger
                    case .warning: return LiveTheme.accentWarning
                    case .info: return LiveTheme.accentCue
                    }
                }()

                HStack(spacing: 10) {
                    Image(systemName: alert.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(accent)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(alert.title)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(LiveTheme.textPrimary)
                        Text(alert.message)
                            .font(.system(size: 12))
                            .foregroundStyle(LiveTheme.textSecondary)
                            .lineLimit(3)
                    }

                    Spacer()

                    if alert.kind == .deviceUnselected || alert.kind == .routingInvalid || alert.kind == .routingReview || alert.kind == .deviceDisconnected || alert.kind == .sampleRateError {
                        Button("Abrir salidas") {
                            store.isRoutingSheetPresented = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if alert.kind == .routingReview && store.snapshot.routingValidation?.isValid == true {
                        Button("Confirmar ruta") {
                            Task {
                                await store.acknowledgeRoutingReview()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(LiveTheme.accentPlay)
                        .controlSize(.small)
                    }

                    if alert.kind == .diskReadError {
                        Button("Diagnóstico") {
                            store.isDiagnosticsSheetPresented = true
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
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(LiveTheme.textSecondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(accent.opacity(0.16))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(accent.opacity(0.6), lineWidth: 1)
                )
            }
        }
    }

    private func pendingSongSwitchBanner(_ pending: PendingSongSwitch) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.tap.fill")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.black)

            VStack(alignment: .leading, spacing: 2) {
                Text("Confirma el cambio de canción con una segunda pulsación")
                    .font(.system(size: 13, weight: .black))
                    .foregroundStyle(.black)
                Text("Pulsa otra vez sobre «\(pending.songTitle)» (o el botón «Confirmar cambio») para detener la canción actual y cargar la nueva.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.black.opacity(0.85))
            }

            Spacer()

            Button("Cancelar") {
                store.cancelPendingSongSwitch()
            }
            .buttonStyle(.bordered)
            .tint(.black)

            Button("Confirmar cambio") {
                Task {
                    await store.requestSelectSetlistItem(pending.targetItemID)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.black)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LiveTheme.accentWarning)
        )
    }

    // MARK: - Columna izquierda (Setlist y Biblioteca)

    private var leftSidebar: some View {
        VStack(spacing: 10) {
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
        .stageCard(padding: 12)
        .frame(maxHeight: .infinity)
    }

    // MARK: - Tarjeta Canción Actual y Siguiente (R5)

    private var nowAndNextHeader: some View {
        HStack(spacing: 12) {
            // Canción actual
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("CANCIÓN ACTUAL")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)

                    transportBadge

                    Spacer()

                    if let song = store.currentSong, !store.isEditingLocked {
                        Button {
                            store.editingMetadataSong = song
                        } label: {
                            Label("Editar", systemImage: "pencil")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Text(store.currentSong?.title ?? "Ninguna canción seleccionada")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(LiveTheme.textPrimary)
                    .lineLimit(1)

                HStack(spacing: 10) {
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
                        Text("Importa una carpeta en Biblioteca y agrégala al setlist para comenzar.")
                            .font(.system(size: 12))
                            .foregroundStyle(LiveTheme.textMuted)
                    }
                }
            }
            .stageCard(
                padding: 14,
                borderColor: store.snapshot.transportState.isActivelyPlaying
                    ? LiveTheme.accentPlay.opacity(0.75)
                    : LiveTheme.borderSubtle
            )
            .frame(maxWidth: .infinity, alignment: .leading)

            // Canción siguiente
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("SIGUIENTE")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Spacer()
                    if store.nextSong != nil {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(store.snapshot.isNextSongPreloaded ? LiveTheme.accentPlay : LiveTheme.accentWarning)
                                .frame(width: 7, height: 7)
                            Text(store.snapshot.isNextSongPreloaded ? "Precargada" : "Precargando…")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(store.snapshot.isNextSongPreloaded ? LiveTheme.accentPlay : LiveTheme.accentWarning)
                        }
                    }
                }

                if let nextSong = store.nextSong {
                    Text(nextSong.title)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(LiveTheme.textPrimary)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        if let key = nextSong.musicalKey {
                            Text("Tono \(key.rawValue)")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(LiveTheme.accentCue)
                        }
                        if let bpm = nextSong.tempoBPM {
                            Text("\(Int(bpm.rounded())) BPM")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(LiveTheme.textSecondary)
                        }
                        Spacer()
                        Text(TimeFormatting.mmss(nextSong.effectiveDurationSeconds))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(LiveTheme.textSecondary)
                    }
                } else {
                    Text("Fin del setlist")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Text("No hay más canciones después de la actual.")
                        .font(.system(size: 11))
                        .foregroundStyle(LiveTheme.textMuted)
                }
            }
            .stageCard(padding: 14, borderColor: store.nextSong != nil ? LiveTheme.accentCue.opacity(0.35) : LiveTheme.borderSubtle)
            .frame(width: 280, alignment: .leading)
        }
    }

    private var transportBadge: some View {
        let label: String
        let color: Color
        switch store.snapshot.transportState {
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
            .font(.system(size: 10, weight: .black))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.22)))
            .foregroundStyle(color)
    }

    private func metadataChip(_ text: String, accent: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(LiveTheme.elevatedSurface)
            )
            .foregroundStyle(accent)
    }

    // MARK: - Botones grandes de transporte en vivo (R5)

    private var largeTransportControls: some View {
        let isPlaying = store.snapshot.transportState.isActivelyPlaying
        let hasSong = (store.currentSong != nil)
        let isFaded = store.isMusicalFadedOrFading
        let isNextArmed = (store.pendingSongSwitch?.targetItemID == store.nextSetlistItem?.id && store.nextSetlistItem != nil)

        return HStack(spacing: 12) {
            // Botón gigante REPRODUCIR / PAUSAR [Espacio]
            Button {
                Task {
                    await store.togglePlayPause()
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 24, weight: .bold))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(isPlaying ? "PAUSAR" : "REPRODUCIR")
                            .font(.system(size: 18, weight: .black))
                        Text("Atajo: Espacio")
                            .font(.system(size: 11, weight: .semibold))
                            .opacity(0.8)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 64)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                VStack(spacing: 4) {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 20, weight: .bold))
                    Text("INICIO")
                        .font(.system(size: 12, weight: .black))
                }
                .frame(width: 124, height: 64)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                HStack(spacing: 10) {
                    Image(systemName: isFaded ? "arrow.uturn.up.circle.fill" : "waveform.path.ecg")
                        .font(.system(size: 20, weight: .bold))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(isFaded ? "RESTAURAR" : "FADE")
                            .font(.system(size: 15, weight: .black))
                        Text(isFaded ? "Subir pistas [F]" : "Baja pistas • Click sigue [F]")
                            .font(.system(size: 10, weight: .semibold))
                            .opacity(0.85)
                    }
                }
                .padding(.horizontal, 16)
                .frame(minWidth: 210, minHeight: 64, maxHeight: 64)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(isFaded ? LiveTheme.accentFade : LiveTheme.accentFade.opacity(0.24))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                VStack(spacing: 4) {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 20, weight: .bold))
                    Text(isNextArmed ? "CONFIRMAR" : "SIGUIENTE")
                        .font(.system(size: 12, weight: .black))
                }
                .frame(width: 132, height: 64)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(isNextArmed ? LiveTheme.accentWarning : LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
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
