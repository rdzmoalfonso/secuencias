import AppKit
import SequenceCore
import SwiftUI

/// Panel para comprobar, descargar e instalar actualizaciones de Secuencias desde GitHub Releases.
public struct UpdaterSheet: View {
    @Bindable var store: AppSessionStore
    @Environment(\.dismiss) private var dismiss

    private let updater = UpdaterService()

    @State private var tokenInput: String = UpdaterTokenStore.load() ?? ""
    @State private var hasSavedToken: Bool = UpdaterTokenStore.load() != nil
    @State private var isChecking = false
    @State private var isDownloading = false
    @State private var isInstallScheduled = false
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var availableUpdate: AppUpdateInfo?
    @State private var tokenFeedback: String?

    public init(store: AppSessionStore) {
        self.store = store
    }

    private var isBlockedForInstall: Bool {
        store.isLiveModeActive
            || store.engineState.transportState != .stopped
            || store.isPlaybackActiveOrStarting
            || store.isImporting
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Actualizaciones")
                        .font(.title3.bold())
                        .foregroundStyle(LiveTheme.textPrimary)
                    Text("Versión instalada: \(UpdaterService.currentDisplayLabel)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                Spacer()
                Button("Cerrar") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            Divider()

            // Aviso si hay audio sonando o Modo en vivo activo
            if isBlockedForInstall {
                HStack(spacing: 8) {
                    Image(systemName: "shield.lefthalf.filled")
                        .foregroundStyle(LiveTheme.accentWarning)
                    Text("Puedes buscar actualizaciones ahora, pero para instalar y reiniciar la app primero detén la reproducción y desactiva el Modo en vivo.")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.accentWarning.opacity(0.12))
                )
            }

            // Acción principal de búsqueda
            HStack(spacing: 10) {
                Button {
                    Task { await checkNow() }
                } label: {
                    HStack(spacing: 6) {
                        if isChecking {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text(isChecking ? "Buscando…" : "Buscar actualizaciones")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isChecking || isDownloading)

                if let statusMessage {
                    Text(statusMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(statusIsError ? LiveTheme.accentDanger : LiveTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Tarjeta de nueva versión disponible
            if let update = availableUpdate {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "arrow.down.circle.fill")
                            .foregroundStyle(LiveTheme.accentPlay)
                        Text(update.title)
                            .font(.headline)
                            .foregroundStyle(LiveTheme.textPrimary)
                        Spacer()
                        Text(update.tagName)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(LiveTheme.textSecondary)
                    }

                    if !update.releaseNotes.isEmpty {
                        ScrollView {
                            Text(update.releaseNotes)
                                .font(.system(size: 12))
                                .foregroundStyle(LiveTheme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 130)
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { await installUpdate(update) }
                        } label: {
                            HStack(spacing: 6) {
                                if isDownloading {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "square.and.arrow.down")
                                }
                                Text(isDownloading ? "Descargando…" : "Descargar e instalar")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isDownloading || isInstallScheduled || isBlockedForInstall || update.zipAssetURL == nil)

                        Button("Abrir en GitHub") {
                            NSWorkspace.shared.open(update.pageURL)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(LiveTheme.accentPlay.opacity(0.45), lineWidth: 1)
                )
            }

            Divider()

            // Token opcional para repositorio privado (guardado en el Llavero de macOS)
            DisclosureGroup(hasSavedToken ? "Token de GitHub (guardado en el Llavero)" : "Token de GitHub (solo si el repositorio es privado)") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Solo es necesario mientras \(UpdaterService.repositoryPath) sea privado. Requiere permiso «Contents: Read».")
                        .font(.system(size: 11))
                        .foregroundStyle(LiveTheme.textMuted)
                    HStack(spacing: 8) {
                        SecureField("github_pat_…", text: $tokenInput)
                            .textFieldStyle(.roundedBorder)
                        Button("Guardar") {
                            let saved = UpdaterTokenStore.save(tokenInput)
                            hasSavedToken = UpdaterTokenStore.load() != nil
                            tokenFeedback = saved ? "Token guardado en el Llavero." : "No se pudo guardar el token."
                        }
                        .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if hasSavedToken {
                            Button("Quitar") {
                                UpdaterTokenStore.delete()
                                tokenInput = ""
                                hasSavedToken = false
                                tokenFeedback = "Token eliminado del Llavero."
                            }
                        }
                    }
                    if let tokenFeedback {
                        Text(tokenFeedback)
                            .font(.system(size: 11))
                            .foregroundStyle(LiveTheme.textSecondary)
                    }
                }
                .padding(.top, 8)
            }
            .font(.system(size: 12))
            .foregroundStyle(LiveTheme.textSecondary)
        }
        .padding(20)
        .frame(width: 540)
        .background(LiveTheme.panelBackground)
        .preferredColorScheme(.dark)
    }

    private func currentToken() -> String? {
        let typed = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            return typed
        }
        return UpdaterTokenStore.load()
    }

    private func checkNow() async {
        isChecking = true
        statusIsError = false
        statusMessage = nil
        availableUpdate = nil

        let outcome = await updater.checkForUpdates(token: currentToken())
        isChecking = false

        switch outcome {
        case .upToDate(let label):
            statusMessage = "Tienes la versión más reciente (\(label))."
            statusIsError = false
        case .updateAvailable(let info):
            availableUpdate = info
            statusMessage = "Hay una nueva versión disponible."
            statusIsError = false
        case .failed(let message):
            statusMessage = message
            statusIsError = true
        }
    }

    private func installUpdate(_ update: AppUpdateInfo) async {
        guard !isBlockedForInstall else {
            statusMessage = "Detén la reproducción y desactiva el Modo en vivo antes de actualizar."
            statusIsError = true
            return
        }

        isDownloading = true
        statusIsError = false
        statusMessage = "Descargando y verificando firma…"

        let result = await updater.downloadAndPrepareUpdate(update: update, token: currentToken())
        isDownloading = false

        switch result {
        case .success(let prepared):
            // La descarga tarda: volver a comprobar que no se haya empezado a tocar mientras tanto.
            guard !isBlockedForInstall else {
                try? FileManager.default.removeItem(at: prepared.tempRoot)
                statusMessage = "Se canceló la instalación porque hay una canción en uso o el Modo en vivo está activo."
                statusIsError = true
                return
            }
            let scheduled = UpdaterService.scheduleReplaceAndRelaunch(
                newAppURL: prepared.appURL,
                tempRoot: prepared.tempRoot
            )
            if scheduled {
                isInstallScheduled = true
                statusMessage = "Instalando actualización y reiniciando Secuencias…"
                await closeSheetAndTerminate()
            } else {
                try? FileManager.default.removeItem(at: prepared.tempRoot)
                statusMessage = "No se puede reemplazar la app desde donde está. Muévela a Aplicaciones y vuelve a intentarlo."
                statusIsError = true
            }
        case .failure(let error):
            statusMessage = error.message
            statusIsError = true
        }
    }

    /// macOS no cierra una app que tiene una hoja abierta: solo emite el sonido de error.
    /// Primero se cierra esta ventana y, cuando ya no está, se termina la app.
    private func closeSheetAndTerminate() async {
        store.isUpdaterSheetPresented = false
        for _ in 0..<50 where NSApp.windows.contains(where: { $0.attachedSheet != nil }) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        NSApp.terminate(nil)
    }
}
