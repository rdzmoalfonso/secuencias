import Foundation
import SequenceCore

/// Resultado evaluable de la política de confirmación al cerrar la ventana o salir de la app (Punto 9).
public struct ExitConfirmationDecision: Equatable, Sendable {
    public let requiresConfirmation: Bool
    public let title: String
    public let message: String
    public let cancelButtonTitle: String
    public let confirmButtonTitle: String
    public let defaultIsCancel: Bool

    public init(
        requiresConfirmation: Bool,
        title: String,
        message: String,
        cancelButtonTitle: String = "Cancelar",
        confirmButtonTitle: String = "Salir",
        defaultIsCancel: Bool = true
    ) {
        self.requiresConfirmation = requiresConfirmation
        self.title = title
        self.message = message
        self.cancelButtonTitle = cancelButtonTitle
        self.confirmButtonTitle = confirmButtonTitle
        self.defaultIsCancel = defaultIsCancel
    }
}

/// Política pura y comprobable que decide cuándo cerrar la ventana o salir de la app
/// debe solicitar confirmación explícita en español.
public enum ExitConfirmationPolicy {
    /// Evalúa si salir o cerrar la ventana debe pedir confirmación.
    /// - Si el sistema está apagando, reiniciando o cerrando sesión (`isSystemShutdownOrLogout == true`),
    ///   nunca se bloquea el apagado.
    /// - Si hay reproducción activa (incluyendo transición a pausa o detención) o el Modo en vivo
    ///   está activo, se solicita confirmación en español con «Cancelar» como opción por defecto.
    public static func evaluate(
        transportState: AudioTransportState,
        isLiveModeActive: Bool,
        isSystemShutdownOrLogout: Bool = false
    ) -> ExitConfirmationDecision {
        if isSystemShutdownOrLogout {
            return ExitConfirmationDecision(
                requiresConfirmation: false,
                title: "",
                message: "",
                cancelButtonTitle: "Cancelar",
                confirmButtonTitle: "Salir",
                defaultIsCancel: true
            )
        }

        let isPlaying = transportState.isActivelyPlaying
        if isPlaying && isLiveModeActive {
            return ExitConfirmationDecision(
                requiresConfirmation: true,
                title: "¿Salir de Secuencias durante el culto?",
                message: "Hay música reproduciéndose y el Modo en vivo está activo. Si sales ahora se cortará el audio inmediatamente.",
                cancelButtonTitle: "Cancelar",
                confirmButtonTitle: "Detener y salir",
                defaultIsCancel: true
            )
        }

        if isPlaying {
            return ExitConfirmationDecision(
                requiresConfirmation: true,
                title: "¿Salir mientras suena una canción?",
                message: "Hay una canción reproduciéndose en este momento. Si cierras Secuencias se cortará el audio inmediatamente.",
                cancelButtonTitle: "Cancelar",
                confirmButtonTitle: "Detener y salir",
                defaultIsCancel: true
            )
        }

        if isLiveModeActive {
            return ExitConfirmationDecision(
                requiresConfirmation: true,
                title: "¿Salir con Modo en vivo activo?",
                message: "El Modo en vivo está activo. Confirma si deseas cerrar Secuencias.",
                cancelButtonTitle: "Cancelar",
                confirmButtonTitle: "Salir",
                defaultIsCancel: true
            )
        }

        return ExitConfirmationDecision(
            requiresConfirmation: false,
            title: "",
            message: "",
            cancelButtonTitle: "Cancelar",
            confirmButtonTitle: "Salir",
            defaultIsCancel: true
        )
    }
}
