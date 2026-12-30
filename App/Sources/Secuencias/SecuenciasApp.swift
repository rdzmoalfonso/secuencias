import AppKit
import SecuenciasAppCore
import SequenceCore
import SwiftUI

/// Punto de entrada nativo de la aplicación macOS Secuencias.
@main
struct SecuenciasLauncher {
    @MainActor
    static func main() {
        let launchConfig = AppLaunchConfiguration.parse()

        // Modo de verificación sin ventana ni sonido (usado en pruebas de arranque automatizadas).
        if launchConfig.verifyLaunchAndExit {
            runHeadlessLaunchVerification(launchConfig)
            return
        }

        SecuenciasMacApp.launchConfiguration = launchConfig
        SecuenciasMacApp.main()
    }

    @MainActor
    private static func runHeadlessLaunchVerification(_ config: AppLaunchConfiguration) {
        var forcedSimulated = config
        forcedSimulated.useSimulatedAudio = true
        let semaphore = DispatchSemaphore(value: 0)
        var exitCode: Int32 = 0

        Task { @MainActor in
            do {
                let store = try AppSessionStore.makeDefault(
                    launchConfiguration: forcedSimulated,
                    sleepController: MockSleepPreventionController(),
                    enableSimulatedRealtimeClock: false
                )
                await store.startSession()
                let snap = store.snapshot
                guard snap.transportState == .stopped else {
                    fputs("ERROR: la sesión no inició detenida.\n", stderr)
                    exitCode = 1
                    store.stopPollingAndShutdown()
                    semaphore.signal()
                    return
                }
                let deviceName = snap.activeDevice?.name ?? "(ninguna)"
                print("Secuencias OK | datos=\(forcedSimulated.dataDirectoryURL.path) | interfaz=\(deviceName) | estado=\(snap.transportState.rawValue) | canciones=\(store.songs.count) | setlists=\(store.setlists.count)")
                store.stopPollingAndShutdown()
            } catch {
                fputs("ERROR al iniciar Secuencias: \(error.localizedDescription)\n", stderr)
                exitCode = 1
            }
            semaphore.signal()
        }

        // Ejecutar el RunLoop principal hasta que termine la verificación en @MainActor.
        while semaphore.wait(timeout: .now() + 0.01) == .timedOut {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        exit(exitCode)
    }
}

/// Delegado de aplicación encargado de proteger Cmd+Q, cierre de ventana y apagado del sistema (Punto 9).
@MainActor
final class SecuenciasAppDelegate: NSObject, NSApplicationDelegate {
    weak var store: AppSessionStore?
    private(set) var isSystemShutdownOrLogout = false
    private var bypassNextTerminationConfirmation = false
    private var isConfirmationSheetActive = false
    private var activeTerminationReplyPending = false
    private weak var activeConfirmationWindow: NSWindow?
    private weak var activeConfirmationAlertWindow: NSWindow?
    private var powerOffObserver: NSObjectProtocol?

    override init() {
        super.init()
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWillPowerOff()
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if bypassNextTerminationConfirmation {
            bypassNextTerminationConfirmation = false
            return .terminateNow
        }

        let isPowerOff = isSystemShutdownOrLogout || Self.isCurrentAppleEventSystemShutdownOrLogout()
        guard let store else {
            return .terminateNow
        }

        let decision = store.exitConfirmationDecision(isSystemShutdownOrLogout: isPowerOff)
        guard decision.requiresConfirmation else {
            return .terminateNow
        }

        // Si ya hay una hoja de confirmación abierta, esperar su resultado sin duplicar diálogos.
        guard !isConfirmationSheetActive else {
            return .terminateCancel
        }

        activeTerminationReplyPending = true
        presentExitConfirmation(decision: decision, window: primaryWindow()) { [weak self] shouldExit in
            guard let self else { return }
            self.completePendingTerminationReply(shouldExit: shouldExit)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let observer = powerOffObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            powerOffObserver = nil
        }
        store?.stopPollingAndShutdown()
    }

    /// Evalúa si el cierre de la ventana principal puede continuar de inmediato o requiere confirmación.
    func shouldAllowWindowClose(_ window: NSWindow) -> Bool {
        if bypassNextTerminationConfirmation || isSystemShutdownOrLogout {
            return true
        }
        guard let store else {
            return true
        }

        let decision = store.exitConfirmationDecision(isSystemShutdownOrLogout: isSystemShutdownOrLogout)
        guard decision.requiresConfirmation else {
            return true
        }

        if !isConfirmationSheetActive {
            presentExitConfirmation(decision: decision, window: window) { [weak self] shouldExit in
                guard let self, shouldExit else { return }
                self.bypassNextTerminationConfirmation = true
                NSApp.terminate(nil)
            }
        }
        return false
    }

    private func handleSystemWillPowerOff() {
        isSystemShutdownOrLogout = true
        // Nunca bloquear el apagado o cierre de sesión si había una confirmación abierta.
        if let parent = activeConfirmationWindow, let sheet = activeConfirmationAlertWindow {
            parent.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        }
        completePendingTerminationReply(shouldExit: true)
    }

    private func completePendingTerminationReply(shouldExit: Bool) {
        guard activeTerminationReplyPending else { return }
        activeTerminationReplyPending = false
        NSApp.reply(toApplicationShouldTerminate: shouldExit)
    }

    private func primaryWindow() -> NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible })
    }

    private func presentExitConfirmation(
        decision: ExitConfirmationDecision,
        window: NSWindow?,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        isConfirmationSheetActive = true

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = decision.title
        alert.informativeText = decision.message

        // Primer botón = «Cancelar» como opción por defecto (tecla Return y Escape cancelan).
        let cancelButton = alert.addButton(withTitle: decision.cancelButtonTitle)
        cancelButton.keyEquivalent = "\r"

        let confirmButton = alert.addButton(withTitle: decision.confirmButtonTitle)
        confirmButton.keyEquivalent = ""
        confirmButton.hasDestructiveAction = true

        if let window {
            activeConfirmationWindow = window
            activeConfirmationAlertWindow = alert.window
            alert.beginSheetModal(for: window) { [weak self] response in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isConfirmationSheetActive = false
                    self.activeConfirmationWindow = nil
                    self.activeConfirmationAlertWindow = nil
                    let shouldExit = (response == .alertSecondButtonReturn) || self.isSystemShutdownOrLogout
                    completion(shouldExit)
                }
            }
        } else {
            let response = alert.runModal()
            isConfirmationSheetActive = false
            let shouldExit = (response == .alertSecondButtonReturn) || isSystemShutdownOrLogout
            completion(shouldExit)
        }
    }

    /// Detecta si el evento Apple Event actual de cierre corresponde a cierre de sesión, reinicio o apagado de macOS.
    private static func isCurrentAppleEventSystemShutdownOrLogout() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return false
        }
        // kAEQuitReason = 'qut?' (0x7175743f)
        let quitReasonKeyword: AEKeyword = 0x7175_743F
        guard let reasonDescriptor = event.paramDescriptor(forKeyword: quitReasonKeyword) else {
            return false
        }
        let reason = reasonDescriptor.enumCodeValue
        let systemQuitReasons: Set<OSType> = [
            0x6C6F_676F, // 'logo' (kAELogOut)
            0x726C_676F, // 'rlgo' (kAEReallyLogOut)
            0x7272_7374, // 'rrst' (kAEShowRestartDialog)
            0x7273_646E  // 'rsdn' (kAEShowShutdownDialog)
        ]
        return systemQuitReasons.contains(reason)
    }
}

/// Delegado envolvente para interceptar únicamente el cierre de la ventana principal sin perder comportamiento de SwiftUI.
@MainActor
private final class WindowCloseGuardDelegate: NSObject, NSWindowDelegate {
    weak var appDelegate: SecuenciasAppDelegate?
    nonisolated(unsafe) weak var previousDelegate: (any NSWindowDelegate)?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let appDelegate, !appDelegate.shouldAllowWindowClose(sender) {
            return false
        }
        if let previousDelegate, previousDelegate.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))) {
            return previousDelegate.windowShouldClose?(sender) ?? true
        }
        return true
    }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) {
            return true
        }
        return previousDelegate?.responds(to: aSelector) ?? false
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let previousDelegate, previousDelegate.responds(to: aSelector) {
            return previousDelegate
        }
        return super.forwardingTarget(for: aSelector)
    }
}

/// Puente ligero para acoplar `WindowCloseGuardDelegate` a la ventana principal de SwiftUI.
private struct WindowCloseGuardBridge: NSViewRepresentable {
    let appDelegate: SecuenciasAppDelegate

    @MainActor
    final class Coordinator {
        let delegateProxy = WindowCloseGuardDelegate()
        weak var attachedWindow: NSWindow?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            attachIfNeeded(from: view, coordinator: context.coordinator)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            attachIfNeeded(from: nsView, coordinator: context.coordinator)
        }
    }

    @MainActor
    private func attachIfNeeded(from view: NSView, coordinator: Coordinator) {
        guard let window = view.window else { return }
        coordinator.delegateProxy.appDelegate = appDelegate
        if coordinator.attachedWindow !== window {
            if window.delegate !== coordinator.delegateProxy {
                coordinator.delegateProxy.previousDelegate = window.delegate
                window.delegate = coordinator.delegateProxy
            }
            coordinator.attachedWindow = window
        }
    }
}

struct SecuenciasMacApp: App {
    @MainActor static var launchConfiguration = AppLaunchConfiguration.parse()

    @NSApplicationDelegateAdaptor(SecuenciasAppDelegate.self) private var appDelegate
    @State private var store: AppSessionStore?
    @State private var startupErrorMessage: String?

    init() {
        let config = Self.launchConfiguration
        do {
            let created = try AppSessionStore.makeDefault(launchConfiguration: config)
            _store = State(initialValue: created)
            _startupErrorMessage = State(initialValue: nil)
        } catch {
            _store = State(initialValue: nil)
            _startupErrorMessage = State(initialValue: error.localizedDescription)
        }
    }

    private var canControlPlayback: Bool {
        guard let store else { return false }
        return store.currentSong != nil && !store.isBusyLoadingSong
    }

    var body: some Scene {
        // Punto 8: Ventana única (sin Cmd+N ni múltiples monitores de teclado).
        Window("Secuencias", id: "main-live-window") {
            Group {
                if let store {
                    MainLiveView(store: store)
                        .background(WindowCloseGuardBridge(appDelegate: appDelegate))
                        .task {
                            appDelegate.store = store
                            await store.startSession()
                        }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.red)
                        Text("No se pudo iniciar Secuencias")
                            .font(.title2.bold())
                        Text(startupErrorMessage ?? "Error desconocido al abrir la biblioteca local.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                    .padding(32)
                    .frame(width: 520, height: 280)
                    .preferredColorScheme(.dark)
                }
            }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: LiveLayoutMetrics.defaultWindowWidth, height: LiveLayoutMetrics.defaultWindowHeight)
        .commands {
            // Eliminar «Nueva ventana» (Cmd+N) para mantener una sola instancia de ventana.
            CommandGroup(replacing: .newItem) {}

            CommandMenu("En vivo") {
                Button("Reproducir / Pausar") {
                    guard let store else { return }
                    Task { await store.togglePlayPause() }
                }
                .disabled(!canControlPlayback)

                Button("Volver al inicio") {
                    guard let store else { return }
                    Task { await store.returnToStart() }
                }
                .disabled(!canControlPlayback)

                Button("Fade de pistas musicales") {
                    guard let store else { return }
                    Task { await store.toggleMusicalFade() }
                }
                .disabled(!canControlPlayback)

                Divider()

                Button("Alternar Modo en vivo") {
                    guard let store else { return }
                    Task { await store.toggleLiveMode() }
                }
                .keyboardShortcut("l", modifiers: [.command])
                .disabled(store == nil)

                Divider()

                Button("Salidas de audio y tono de prueba…") {
                    store?.isRoutingSheetPresented = true
                }
                .keyboardShortcut(",", modifiers: [.command])
                .disabled(store == nil)

                Button("Diagnóstico del motor…") {
                    store?.isDiagnosticsSheetPresented = true
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(store == nil)

                Button("Control remoto en red local…") {
                    store?.isRemoteControlSheetPresented = true
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(store == nil)

                Divider()

                Button("Buscar actualizaciones…") {
                    store?.isUpdaterSheetPresented = true
                }
                .disabled(store == nil)
            }
        }
    }
}
