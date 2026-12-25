import AppKit
import SequenceCore
import SwiftUI

/// Panel de configuración y monitoreo del control remoto en red local (R6).
/// Muestra dirección local, código criptográfico con vigencia, equipos vinculados y botones para desvincular y apagar.
public struct RemoteControlSheet: View {
    @Bindable var store: AppSessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var copiedURL: String?

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        let status = store.remoteStatus

        VStack(alignment: .leading, spacing: 16) {
            // Encabezado
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 10) {
                        Text("Control remoto en red local")
                            .font(.title2.bold())
                        Text(status.isRunning ? "ENCENDIDO" : "APAGADO")
                            .font(.system(size: 11, weight: .black))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(
                                    status.isRunning
                                        ? LiveTheme.accentPlay.opacity(0.22)
                                        : LiveTheme.elevatedSurface
                                )
                            )
                            .foregroundStyle(status.isRunning ? LiveTheme.accentPlay : LiveTheme.textSecondary)
                    }
                    Text("Controla reproducción, pausa, inicio, fade, selección de canción y volumen o silencio por pista y maestro desde un iPad o teléfono en el mismo Wi-Fi, sin internet.")
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textSecondary)
                }

                Spacer()

                Button("Cerrar") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }

            // Interruptor principal de encendido / apagado
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.isRunning ? "El servidor remoto está activo en esta Mac" : "El control remoto está apagado")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(LiveTheme.textPrimary)
                    Text(
                        status.isRunning
                            ? "Al apagarlo se cerrará el puerto y se desvincularán de inmediato todos los equipos."
                            : "Permanecerá apagado de forma predeterminada hasta que lo enciendas manualmente."
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(LiveTheme.textSecondary)
                }

                Spacer()

                if status.isRunning {
                    Button {
                        Task {
                            await store.stopRemoteControl()
                        }
                    } label: {
                        Label("Apagar control remoto", systemImage: "power")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LiveTheme.accentDanger)
                    .disabled(store.isStartingOrStoppingRemote)
                } else {
                    Button {
                        Task {
                            await store.startRemoteControl()
                        }
                    } label: {
                        Label("Encender control remoto", systemImage: "wifi")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LiveTheme.accentPlay)
                    .disabled(store.isStartingOrStoppingRemote)
                }
            }
            .stageCard(
                padding: 14,
                borderColor: status.isRunning ? LiveTheme.accentPlay.opacity(0.5) : LiveTheme.borderSubtle
            )

            if let errorMsg = status.lastErrorMessageES, !errorMsg.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(LiveTheme.accentDanger)
                    Text(errorMsg)
                        .font(.system(size: 12))
                        .foregroundStyle(LiveTheme.textPrimary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LiveTheme.accentDanger.opacity(0.16))
                )
            }

            if status.isRunning {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // Dirección y código de vinculación
                        HStack(alignment: .top, spacing: 12) {
                            addressCard(status)
                            pairingCodeCard(status)
                        }

                        // Lista de equipos vinculados
                        pairedDevicesCard(status)

                        // Alcance y garantías de seguridad
                        securityNoticeCard
                    }
                }
            } else {
                securityNoticeCard
                Spacer()
            }
        }
        .padding(20)
        .frame(width: 760, height: 600)
        .background(LiveTheme.canvasBackground)
        .preferredColorScheme(.dark)
    }

    // MARK: - Dirección en red local

    private func addressCard(_ status: RemoteServerStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("DIRECCIÓN EN LA RED LOCAL")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(LiveTheme.textMuted)

            Text("Abre esta dirección en Safari o Chrome desde el iPad o teléfono:")
                .font(.system(size: 12))
                .foregroundStyle(LiveTheme.textSecondary)

            ForEach(status.urls, id: \.self) { url in
                HStack(spacing: 8) {
                    Text(url)
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundStyle(LiveTheme.accentCue)
                        .textSelection(.enabled)
                    Spacer()
                    Button(copiedURL == url ? "Copiada" : "Copiar") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url, forType: .string)
                        copiedURL = url
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
            }

            if !status.hasLANAddress {
                Text("No se detectó una dirección Wi-Fi/Ethernet activa. El audio sigue funcionando normalmente sin red.")
                    .font(.system(size: 11))
                    .foregroundStyle(LiveTheme.accentWarning)
            }
        }
        .stageCard(padding: 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Código de vinculación con vigencia

    private func pairingCodeCard(_ status: RemoteServerStatusSnapshot) -> some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let now = context.date
            let code = status.pairingCode
            let isExpired = code?.isExpired(at: now) ?? true
            let isLocked = code?.isLockedOut ?? false
            let remainingSec = max(0, Int((code?.expiresAt.timeIntervalSince(now) ?? 0).rounded(.up)))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("CÓDIGO DE VINCULACIÓN")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LiveTheme.textMuted)
                    Spacer()
                    Button("Nuevo código") {
                        store.regenerateRemotePairingCode()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let code {
                    Text(code.formattedCode)
                        .font(.system(size: 32, weight: .black, design: .monospaced))
                        .foregroundStyle((isExpired || isLocked) ? LiveTheme.textMuted : LiveTheme.accentPlay)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(LiveTheme.elevatedSurface)
                        )

                    if isLocked {
                        Text("Bloqueado por demasiados intentos fallidos. Pulsa «Nuevo código».")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LiveTheme.accentDanger)
                    } else if isExpired {
                        Text("Código vencido. Pulsa «Nuevo código» para vincular otro equipo.")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LiveTheme.accentWarning)
                    } else {
                        HStack {
                            Text("Vence en \(TimeFormatting.mmss(TimeInterval(remainingSec)))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(LiveTheme.textSecondary)
                            Spacer()
                            Text("Intentos: \(code.remainingAttempts)/\(code.maxAttempts)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(LiveTheme.textMuted)
                        }
                    }
                } else {
                    Text("Sin código activo")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LiveTheme.textMuted)
                }
            }
            .stageCard(padding: 14, borderColor: (isExpired || isLocked) ? LiveTheme.accentWarning.opacity(0.55) : LiveTheme.accentPlay.opacity(0.4))
            .frame(width: 280, alignment: .leading)
        }
    }

    // MARK: - Equipos vinculados

    private func pairedDevicesCard(_ status: RemoteServerStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("EQUIPOS VINCULADOS (\(status.pairedDevices.count))")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(LiveTheme.textMuted)
                Spacer()
                if !status.pairedDevices.isEmpty {
                    Button("Desvincular todos") {
                        Task {
                            await store.revokeAllRemoteDevices()
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(LiveTheme.accentDanger)
                    .controlSize(.small)
                }
            }

            if status.pairedDevices.isEmpty {
                Text("Ningún equipo vinculado todavía. Ningún cliente sin vincular puede ver el estado ni enviar órdenes.")
                    .font(.system(size: 12))
                    .foregroundStyle(LiveTheme.textSecondary)
            } else {
                ForEach(status.pairedDevices) { device in
                    HStack(spacing: 10) {
                        Image(systemName: "iphone.and.arrow.forward")
                            .foregroundStyle(LiveTheme.accentCue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.deviceName)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(LiveTheme.textPrimary)
                            Text(deviceSubtitle(device))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(LiveTheme.textSecondary)
                        }
                        Spacer()
                        Button("Desvincular") {
                            Task {
                                await store.revokeRemoteDevice(sessionID: device.id)
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(LiveTheme.accentDanger)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(LiveTheme.elevatedSurface)
                    )
                }
            }
        }
        .stageCard(padding: 14)
    }

    private var securityNoticeCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SEGURIDAD Y AISLAMIENTO DEL AUDIO")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(LiveTheme.textMuted)
            Text("• El servidor remoto corre en su propia cola de red y nunca comparte hilo con el motor de audio: si un teléfono se desconecta o falla el Wi-Fi, el audio sigue sin interrupciones.")
            Text("• Cada equipo requiere vinculación con código temporal y sesión revocable. Cambiar de canción mientras otra suena pide confirmación individual en ese mismo teléfono.")
            Text("• Desde el remoto solo se permiten reproducir, pausar, volver al inicio, fade, elegir canción y ajustar volumen/silencio por pista y maestro; nunca cambiar GAIN, solo, salidas, tipo, setlists, biblioteca, interfaz ni Modo en vivo.")
        }
        .font(.system(size: 12))
        .foregroundStyle(LiveTheme.textSecondary)
        .stageCard(padding: 14)
    }

    private func deviceSubtitle(_ device: RemotePairedDevice) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        let pairedStr = formatter.string(from: device.pairedAt)
        let lastStr = formatter.string(from: device.lastSeenAt)
        if let ip = device.remoteAddress, !ip.isEmpty {
            return "IP \(ip) • Vinculado \(pairedStr) • Última actividad \(lastStr)"
        }
        return "Vinculado \(pairedStr) • Última actividad \(lastStr)"
    }
}
